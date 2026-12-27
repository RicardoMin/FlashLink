// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import CoreMedia
import CoreVideo
import Darwin
@testable import FlashLinkApplePlayer
import Foundation
import XCTest

private final class LockedValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ initial: Value) {
        self.value = initial
    }

    @discardableResult
    func withLock<R>(_ body: (inout Value) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

final class AppleStreamPlayerLifecycleTests: XCTestCase {
    // MARK: - Deterministic test doubles

    private final class FakeClock: MonotonicClock, @unchecked Sendable {
        private let lock = NSLock()
        private var currentNs: UInt64 = 1_000_000_000

        func nowNanoseconds() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return currentNs
        }

        func advance(ms: UInt64) {
            lock.lock()
            currentNs &+= ms * 1_000_000
            lock.unlock()
        }
    }

    private final class MockStreamingBackend: VideoSettingBackend, @unchecked Sendable {
        let lock = NSLock()
        var startHandler: (@Sendable (UInt64, AppleStreamLaunchParameters, StreamingCoreCallbacks) -> Int32)?
        var interruptCalls = 0
        var stopCalls = 0
        var detachedTokens: [UInt64] = []
        var lastToken: UInt64 = 0
        var lastCallbacks: StreamingCoreCallbacks?
        var onInterrupt: (@Sendable () -> Void)?
        var onSetting: (@Sendable (UInt64, AppleVideoSetting, UInt32, UInt32) -> Bool)?
        var onRTT: (@Sendable (UInt64) -> Int?)?

        func controlRTT(token: UInt64) -> Int? {
            let handler = lock.withLock { onRTT }
            return handler?(token)
        }

        func sendVideoSetting(token: UInt64, kind: AppleVideoSetting, id: UInt32, value: UInt32) -> Bool {
            let handler = lock.withLock { onSetting }
            return handler?(token, kind, id, value) ?? false
        }

        func startConnection(
            token: UInt64,
            params: AppleStreamLaunchParameters,
            callbacks: StreamingCoreCallbacks
        ) -> Int32 {
            lock.lock()
            lastToken = token
            lastCallbacks = callbacks
            let handler = startHandler
            lock.unlock()

            if let handler {
                return handler(token, params, callbacks)
            }
            _ = callbacks.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
            callbacks.onConnectionStarted(token)
            return 0
        }

        func interruptConnection() {
            lock.lock()
            interruptCalls += 1
            let cb = onInterrupt
            lock.unlock()
            cb?()
        }

        func stopConnection() {
            lock.lock()
            stopCalls += 1
            lock.unlock()
        }

        func detachCallbacks(token: UInt64) {
            lock.lock()
            detachedTokens.append(token)
            lock.unlock()
        }

        private var refreshes = 0
        var refreshCount: Int { lock.withLock { refreshes } }
        func requestIdrFrame() { lock.withLock { refreshes += 1 } }
        func stageName(for stage: Int32) -> String { "stage_\(stage)" }
    }

    private final class MockDecoder: AppleVideoDecoding, @unchecked Sendable {
        let lock = NSLock()
        var callbacks: VideoDecoderCallbacks?
        var shutdownCalls = 0
        var submitHandler: (@Sendable (EncodedVideoUnit, VideoDecoderCallbacks?) -> DecodeSubmissionResult)?

        func configure(
            sessionToken: UInt64,
            codec: AppleVideoCodec,
            initialWidth: Int,
            initialHeight: Int,
            callbacks: VideoDecoderCallbacks
        ) -> Bool {
            lock.lock()
            self.callbacks = callbacks
            lock.unlock()
            return true
        }

        func submit(_ unit: EncodedVideoUnit) -> DecodeSubmissionResult {
            lock.lock()
            let cb = callbacks
            let handler = submitHandler
            lock.unlock()
            if let handler {
                return handler(unit, cb)
            }
            return .ok
        }

        func shutdown() {
            lock.lock()
            shutdownCalls += 1
            lock.unlock()
        }
    }

    private final class MockPresenter: AppleVideoPresenting, @unchecked Sendable {
        let lock = NSLock()
        var flushCalls = 0
        var autoPresent = true
        var pendingPresentCallback: (@Sendable () -> Void)?

        func beginSession(token: UInt64) {
            lock.lock()
            flushCalls += 1
            pendingPresentCallback = nil
            lock.unlock()
        }

        func enqueue(
            _ frame: DecodedVideoFrame,
            onEnqueued: @escaping @Sendable (Int, Int) -> Void,
            onPresented: @escaping @Sendable (Int, Int) -> Void
        ) -> Bool {
            onEnqueued(frame.width, frame.height)
            lock.lock()
            let immediate = autoPresent
            if !immediate {
                pendingPresentCallback = { onPresented(frame.width, frame.height) }
            }
            lock.unlock()

            if immediate {
                onPresented(frame.width, frame.height)
            }
            return true
        }

        func triggerPendingPresent() {
            lock.lock()
            let cb = pendingPresentCallback
            pendingPresentCallback = nil
            lock.unlock()
            cb?()
        }

        func resetForFormatChange(sessionToken: UInt64, generation: UInt64) {}

        func flushAndClear(sessionToken: UInt64?) {
            lock.lock()
            flushCalls += 1
            pendingPresentCallback = nil
            lock.unlock()
        }
    }

    private func makeParams(attemptId: UInt64) -> AppleStreamLaunchParameters {
        AppleStreamLaunchParameters(
            attemptId: attemptId,
            address: "192.168.1.42",
            remoteInputAesKey: Data(repeating: 0x22, count: 16),
            remoteInputAesIv: AppleStreamLaunchParameters.makeAesIv(rikeyId: UInt32(attemptId))
        )
    }

    private static func makeDecodedFrame(sessionToken: UInt64 = 1, width: Int = 1920, height: Int = 1080) -> DecodedVideoFrame {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        return DecodedVideoFrame(
            pixelBuffer: pb!,
            presentationTimeStamp: CMTime(value: 0, timescale: 1000),
            width: width,
            height: height,
            sessionToken: sessionToken,
            formatGeneration: 1,
            isKeyFrame: true,
            hardwareAccelerated: true
        )
    }

    // MARK: - Lifecycle tests

    func testSamplingRequiresPresentationAndDiscardsAnRTTFromACancelledEpoch() async throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let clock = FakeClock()
        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: MockPresenter(),
                                       clock: clock, sessionGate: ProcessStreamingSessionGate())
        defer { player.stopAndWait() }
        let connected = expectation(description: "Connected, awaiting first presentation")
        player.setEventHandler { if case .connectionStarted = $0 { connected.fulfill() } }
        try player.start(with: makeParams(attemptId: 303))
        await fulfillment(of: [connected], timeout: 2)
        let token = backend.lock.withLock { backend.lastToken }
        let callbacks = try XCTUnwrap(backend.lock.withLock { backend.lastCallbacks })
        let video = try XCTUnwrap(decoder.lock.withLock { decoder.callbacks })
        let reads = LockedValue(0)
        backend.lock.withLock {
            backend.onRTT = { [weak player] current in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(current, token)
                let count = reads.withLock { count in count += 1; return count }
                if count == 3 { player?.cancelVideoSettings() }
                return 36
            }
        }
        let early = await player.sampleVideo()
        XCTAssertNil(early)
        XCTAssertEqual(reads.withLock { $0 }, 0)
        let frame = Self.makeDecodedFrame(sessionToken: token)
        video.onFrameDecoded(frame)
        let baseline = await player.sampleVideo()
        XCTAssertNil(baseline)
        callbacks.onConnectionQuality?(token, true)
        callbacks.onConnectionQuality?(token &+ 1, false)
        for number: Int32 in [100, 102] {
            let unit = EncodedVideoUnit(frameNumber: number, isKeyFrame: true,
                                        presentationTimeMs: 0, annexBData: Data(count: 1_000))
            _ = callbacks.onSubmitDecodeUnit(token, unit)
            _ = callbacks.onSubmitDecodeUnit(token &+ 1, unit)
            video.onFrameDecoded(frame)
        }
        clock.advance(ms: 1_000)
        let sample = await player.sampleVideo()
        let window = try XCTUnwrap(sample)
        XCTAssertEqual(window.rttMs, 36)
        XCTAssertEqual(window.receivedFPS, 2)
        XCTAssertEqual(window.renderedFPS, 2)
        XCTAssertEqual(window.missing, 1)
        XCTAssertEqual(window.videoKbps, 16)
        XCTAssertTrue(window.poor)
        clock.advance(ms: 1_000)
        let retired = await player.sampleVideo()
        XCTAssertNil(retired)
        player.handleDidEnterBackground()
        let suspended = await player.sampleVideo()
        XCTAssertNil(suspended)
        XCTAssertEqual(reads.withLock { $0 }, 3)
    }

    func testVideoFeedbackUsesPresentedSizeAndAcceptsOnlyTheCurrentBridgeReply() throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        presenter.autoPresent = false
        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: presenter,
                                       sessionGate: ProcessStreamingSessionGate())
        defer { player.stopAndWait() }
        let connected = expectation(description: "connected")
        let first = expectation(description: "presented")
        player.setEventHandler {
            switch $0 {
            case .connectionStarted: connected.fulfill()
            case .firstFramePresented: first.fulfill()
            default: break
            }
        }
        let received = LockedValue<[AppleVideoFeedback]>([])
        let feedback = DispatchSemaphore(value: 0)
        player.setVideoFeedbackHandler { value in
            received.withLock { $0.append(value) }
            feedback.signal()
        }
        func expect(_ value: AppleVideoFeedback) {
            XCTAssertEqual(feedback.wait(timeout: .now() + 2), .success)
            let actual: AppleVideoFeedback? = received.withLock { $0.isEmpty ? nil : $0.removeFirst() }
            XCTAssertEqual(actual, value)
        }

        try player.start(with: makeParams(attemptId: 301))
        wait(for: [connected], timeout: 2)
        let token = backend.lock.withLock { backend.lastToken }
        let callbacks = try XCTUnwrap(backend.lock.withLock { backend.lastCallbacks })
        let video = try XCTUnwrap(decoder.lock.withLock { decoder.callbacks })
        let bridge = ClientCoreStreamingBackend()
        bridge.registerCallbacksForTesting(token: token, callbacks: callbacks)
        defer { bridge.detachCallbacks(token: token) }
        let initial = AppleVideoSize(width: 1920, height: 1080)
        let target = AppleVideoSize(width: 1280, height: 720)
        let packed = try XCTUnwrap(target.packed)
        let sentBeforeReply = expectation(description: "resolution sent, hold acknowledgement")
        backend.lock.withLock {
            backend.onSetting = { actualToken, kind, id, value in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(actualToken, token)
                if id == 5 { return false }
                if id == 6 { sentBeforeReply.fulfill(); return true }
                let result = value != 0 ? value : packed
                // Invalid success, wrong sequence, then the real reply and a duplicate.
                fl_core_test_dispatch_video_setting_result(kind.rawValue, id, 0, 0)
                for reply in [id + 10, id, id] {
                    fl_core_test_dispatch_video_setting_result(kind.rawValue, reply, 0, result)
                }
                return true
            }
        }

        let frame = Self.makeDecodedFrame(sessionToken: token)
        video.onFrameDecoded(frame)
        XCTAssertFalse(player.sendVideoSetting(.bitrate, id: 1, value: 0))
        presenter.triggerPendingPresent()
        wait(for: [first], timeout: 2)
        expect(.presented(initial))
        // Neither decoding, a format notification, nor another frame at the
        // previous size can confirm the new dimensions.
        video.onFrameDecoded(frame)
        presenter.triggerPendingPresent()
        video.onFormatChanged(token, 2, target.width, target.height)
        XCTAssertFalse(player.sendVideoSetting(.frameRate, id: 0, value: 60))
        XCTAssertFalse(player.sendVideoSetting(.resolution, id: 1, value: packed + 1))
        XCTAssertTrue(player.sendVideoSetting(.bitrate, id: 1, value: 15_000))
        expect(.result(.bitrate, id: 1, status: 0, value: 15_000))
        XCTAssertFalse(player.sendVideoSetting(.cursor, id: 7, value: 3))
        XCTAssertTrue(player.sendVideoSetting(.cursor, id: 7, value: 2))
        expect(.result(.cursor, id: 7, status: 0, value: 2))
        XCTAssertTrue(player.sendVideoSetting(.resolution, id: 2, value: packed))
        expect(.result(.resolution, id: 2, status: 0, value: packed))
        let resized = Self.makeDecodedFrame(sessionToken: token, width: target.width, height: target.height)
        video.onFrameDecoded(resized)
        XCTAssertTrue(player.sendVideoSetting(.frameRate, id: 3, value: 30))
        expect(.result(.frameRate, id: 3, status: 0, value: 30))
        presenter.triggerPendingPresent()
        expect(.presented(target))

        XCTAssertTrue(player.sendVideoSetting(.resolution, id: 4, value: 0))
        expect(.result(.resolution, id: 4, status: 0, value: packed))
        video.onFrameDecoded(resized)
        presenter.triggerPendingPresent()
        expect(.presented(target))
        XCTAssertTrue(player.sendVideoSetting(.bitrate, id: 5, value: 20_000))
        expect(.result(.bitrate, id: 5, status: 3, value: 0))

        // A frame can also reach the presenter before its encoder reply.
        let original = try XCTUnwrap(initial.packed)
        XCTAssertTrue(player.sendVideoSetting(.resolution, id: 6, value: original))
        wait(for: [sentBeforeReply], timeout: 2)
        video.onFrameDecoded(frame)
        presenter.triggerPendingPresent()
        expect(.presented(initial))
        fl_core_test_dispatch_video_setting_result(AppleVideoSetting.resolution.rawValue, 6, 0, original)
        expect(.result(.resolution, id: 6, status: 0, value: original))
        bridge.detachCallbacks(token: token)
        XCTAssertFalse(bridge.sendVideoSetting(token: token, kind: .resolution, id: 7, value: 0))
        XCTAssertTrue(bridge.callbackBridgeStatus.isVerifiedZero)
    }

    func testQueuedKeyframeRequestsRecheckPresentationAndFocusAfterStartReturns() throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: MockPresenter(),
                                       sessionGate: ProcessStreamingSessionGate())
        let firstFrame = DispatchSemaphore(value: 0)
        let finishStart = DispatchSemaphore(value: 0)
        let drained = DispatchSemaphore(value: 0)
        backend.startHandler = { token, params, cb in
            _ = cb.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
            cb.onConnectionStarted(token)
            let video = decoder.lock.withLock { decoder.callbacks }
            video?.onFrameDecoded(Self.makeDecodedFrame(sessionToken: token))
            firstFrame.signal()
            XCTAssertEqual(finishStart.wait(timeout: .now() + 4), .success)
            return 0
        }
        // A live settings read is a fence on the same serial queue as IDR.
        player.setVideoFeedbackHandler { _ in }
        backend.onSetting = { _, _, _, _ in drained.signal(); return false }
        try player.start(with: makeParams(attemptId: 303))
        defer { player.stopAndWait() }
        XCTAssertEqual(firstFrame.wait(timeout: .now() + 2), .success)
        XCTAssertFalse(player.requestVideoRefresh(attempt: 302, presented: 1))
        XCTAssertTrue(player.requestVideoRefresh(attempt: 303, presented: 1))
        player.cancelVideoSettings()
        XCTAssertTrue(player.requestVideoRefresh(attempt: 303, presented: 1))
        let token = backend.lock.withLock { backend.lastToken }
        let video = decoder.lock.withLock { decoder.callbacks }
        video?.onFrameDecoded(Self.makeDecodedFrame(sessionToken: token))
        XCTAssertFalse(player.requestVideoRefresh(attempt: 303, presented: 1))
        XCTAssertTrue(player.requestVideoRefresh(attempt: 303, presented: 2))
        XCTAssertTrue(player.sendVideoSetting(.bitrate, id: 1, value: 0))
        XCTAssertEqual(backend.refreshCount, 0)
        finishStart.signal()
        XCTAssertEqual(drained.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(backend.refreshCount, 1)
    }

    func testLiveVideoRequestsSerializeWithStartAndStopAndDropQueuedWork() throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: MockPresenter(),
                                       sessionGate: ProcessStreamingSessionGate())
        let finishStart = DispatchSemaphore(value: 0)
        let entered = DispatchSemaphore(value: 0)
        let finishSend = DispatchSemaphore(value: 0)
        let presented = expectation(description: "presented before start returned")
        let sent = LockedValue<[UInt32]>([])
        player.setVideoFeedbackHandler { feedback in
            if case .presented = feedback { presented.fulfill() }
            else { XCTFail("Late feedback during teardown") }
        }
        backend.startHandler = { token, params, cb in
            _ = cb.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
            cb.onConnectionStarted(token)
            let video = decoder.lock.withLock { decoder.callbacks }
            video?.onFrameDecoded(Self.makeDecodedFrame(sessionToken: token))
            XCTAssertEqual(finishStart.wait(timeout: .now() + 4), .success)
            return 0
        }
        backend.onSetting = { _, _, id, _ in
            sent.withLock { $0.append(id) }
            entered.signal()
            XCTAssertEqual(finishSend.wait(timeout: .now() + 4), .success)
            return false
        }
        try player.start(with: makeParams(attemptId: 302))
        wait(for: [presented], timeout: 2)
        XCTAssertTrue(player.sendVideoSetting(.frameRate, id: 9, value: 30))
        player.cancelVideoSettings()
        XCTAssertTrue(player.sendVideoSetting(.bitrate, id: 10, value: 0))
        XCTAssertTrue(sent.withLock { $0.isEmpty })
        finishStart.signal()
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        XCTAssertTrue(player.sendVideoSetting(.resolution, id: 11, value: 0))
        player.stop()
        XCTAssertFalse(player.sendVideoSetting(.frameRate, id: 12, value: 0))
        XCTAssertEqual(backend.lock.withLock { backend.stopCalls }, 0)
        finishSend.signal()
        player.waitUntilStopped()
        XCTAssertEqual(backend.lock.withLock { backend.stopCalls }, 1)
        XCTAssertEqual(sent.withLock { $0 }, [10])
    }

    func testTracksDistinctMilestonesAndReportsFirstFrameOnlyOnPresentation() throws {
        let clock = FakeClock()
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        presenter.autoPresent = false
        let gate = ProcessStreamingSessionGate()

        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: presenter, clock: clock, sessionGate: gate)

        let events = LockedValue<[PlayerEvent]>([])
        let connectedExp = expectation(description: "connected")
        let decodedExp = expectation(description: "first frame decoded")
        let enqueuedExp = expectation(description: "first frame enqueued")
        let presentedExp = expectation(description: "first frame presented")

        player.setEventHandler { event in
            events.withLock { $0.append(event) }
            switch event {
            case .connectionStarted: connectedExp.fulfill()
            case .firstFrameDecoded: decodedExp.fulfill()
            case .firstFrameEnqueued: enqueuedExp.fulfill()
            case .firstFramePresented: presentedExp.fulfill()
            default: break
            }
        }

        backend.startHandler = { token, params, cb in
            _ = cb.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
            clock.advance(ms: 25)
            cb.onConnectionStarted(token)
            return 0
        }

        try player.start(with: makeParams(attemptId: 101))
        wait(for: [connectedExp], timeout: 2.0)
        XCTAssertEqual(player.lifecycleState, .waitingFirstFrame(attemptId: 101))

        // Enforce single active session while attempt 101 is running.
        XCTAssertThrowsError(try player.start(with: makeParams(attemptId: 102))) { err in
            XCTAssertEqual(err as? AppleStreamValidationError, .sessionAlreadyActive(activeAttemptId: 101))
        }

        decoder.submitHandler = { _, cb in
            clock.advance(ms: 40)
            cb?.onFrameDecoded(Self.makeDecodedFrame())
            return .ok
        }

        backend.lock.lock()
        let cb = backend.lastCallbacks
        let token = backend.lastToken
        backend.lock.unlock()

        _ = cb?.onSubmitDecodeUnit(token, EncodedVideoUnit(frameNumber: 1, isKeyFrame: true, presentationTimeMs: 0, annexBData: Data([0x00])))
        wait(for: [decodedExp, enqueuedExp], timeout: 2.0)

        // First frame decoded & enqueued, NOT yet presented -> still waitingFirstFrame!
        XCTAssertEqual(player.lifecycleState, .waitingFirstFrame(attemptId: 101))
        XCTAssertNotNil(player.currentTimeline?.firstFrameDecodedAtNs)
        XCTAssertNotNil(player.currentTimeline?.firstFrameEnqueuedAtNs)
        XCTAssertNil(player.currentTimeline?.firstFramePresentedAtNs)

        // Now presenter confirms on-screen commit.
        clock.advance(ms: 15)
        presenter.triggerPendingPresent()
        wait(for: [presentedExp], timeout: 2.0)

        XCTAssertEqual(player.lifecycleState, .playing(attemptId: 101))
        let snapshot = try XCTUnwrap(player.currentTimeline)
        XCTAssertEqual(snapshot.connectionElapsedMs ?? -1, 25.0, accuracy: 0.001)
        XCTAssertEqual(snapshot.firstFrameDecodeElapsedMs ?? -1, 65.0, accuracy: 0.001)
        XCTAssertEqual(snapshot.firstFrameEnqueueElapsedMs ?? -1, 65.0, accuracy: 0.001)
        XCTAssertEqual(snapshot.firstFramePresentElapsedMs ?? -1, 80.0, accuracy: 0.001)

        player.stopAndWait()
        XCTAssertEqual(player.lifecycleState, .idle)

        let recorded = events.withLock { $0 }
        XCTAssertTrue(recorded.allSatisfy { $0.attemptId == 101 })
    }

    /// Regression test for P0-4: dropping the last strong reference to `AppleStreamPlayer` while
    /// connected must complete teardown promptly without deadlocking, call `stopConnection` once,
    /// and release the session gate so another player can connect immediately.
    func testDeallocatingActivePlayerCompletesTeardownAndReleasesSessionGate() throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        let gate = ProcessStreamingSessionGate()

        let deinitCompleted = DispatchSemaphore(value: 0)
        let connected = DispatchSemaphore(value: 0)
        let params501 = makeParams(attemptId: 501)

        DispatchQueue.global().async {
            var player: AppleStreamPlayer? = AppleStreamPlayer(
                backend: backend,
                decoder: decoder,
                presenter: presenter,
                sessionGate: gate
            )
            player?.setEventHandler { event in
                if case .connectionStarted = event {
                    connected.signal()
                }
            }
            try? player?.start(with: params501)
            _ = connected.wait(timeout: .now() + 2)
            // Release the sole strong reference directly without calling stop().
            player = nil
            deinitCompleted.signal()
        }

        XCTAssertEqual(
            deinitCompleted.wait(timeout: .now() + 2),
            .success,
            "Player deinit deadlocked waiting on teardown"
        )

        XCTAssertEqual(backend.stopCalls, 1)
        XCTAssertNil(gate.currentAttemptId)

        // A brand-new player sharing the same session gate must be able to start immediately.
        let nextPlayer = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: presenter, sessionGate: gate)
        XCTAssertNoThrow(try nextPlayer.start(with: makeParams(attemptId: 502)))
        nextPlayer.stopAndWait()
        XCTAssertEqual(backend.stopCalls, 2)
    }

    func testCancelDuringStartupUsesInterruptAndWaitsBeforeNextSession() throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        let gate = ProcessStreamingSessionGate()
        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: presenter, sessionGate: gate)

        let enteredStart = DispatchSemaphore(value: 0)
        let releaseStart = DispatchSemaphore(value: 0)

        backend.startHandler = { _, _, _ in
            enteredStart.signal()
            releaseStart.wait()
            return -1 // interrupted startup returns non-zero
        }
        backend.onInterrupt = {}

        try player.start(with: makeParams(attemptId: 1))
        XCTAssertEqual(enteredStart.wait(timeout: .now() + 2), .success)

        player.stop()
        let loss = PlayerFailure(category: .wanTransportLost, message: "late WAN poll")
        XCTAssertFalse(player.interruptPlayback(attempt: 1, failure: loss))
        XCTAssertEqual(backend.interruptCalls, 1)
        XCTAssertEqual(backend.stopCalls, 0)
        XCTAssertFalse(player.isAcceptingInput)

        XCTAssertThrowsError(try player.start(with: makeParams(attemptId: 2))) { err in
            XCTAssertEqual(err as? AppleStreamValidationError, .sessionAlreadyActive(activeAttemptId: 1))
        }

        releaseStart.signal()
        player.waitUntilStopped()

        XCTAssertEqual(backend.stopCalls, 0, "Failed/interrupted LiStartConnection must not call LiStopConnection")
        XCTAssertEqual(player.lifecycleState, .idle)

        backend.startHandler = { token, params, cb in
            _ = cb.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
            cb.onConnectionStarted(token)
            return 0
        }
        XCTAssertNoThrow(try player.start(with: makeParams(attemptId: 2)))
        player.stopAndWait()
    }

    func testSerializedStopCallsLiStopOnceAndDoesNotDependOnRemoteCallback() throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        let gate = ProcessStreamingSessionGate()
        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: presenter, sessionGate: gate)

        let connectedExp = expectation(description: "connected")
        let stoppedExp = expectation(description: "stopped")
        let stopReason = LockedValue<PlayerStopReason?>(nil)

        player.setEventHandler { event in
            if case .connectionStarted = event { connectedExp.fulfill() }
            if case let .stopped(_, reason, _, _) = event {
                stopReason.withLock { $0 = reason }
                stoppedExp.fulfill()
            }
        }

        try player.start(with: makeParams(attemptId: 7))
        wait(for: [connectedExp], timeout: 2.0)
        XCTAssertTrue(player.isAcceptingInput)

        let group = DispatchGroup()
        for _ in 0..<5 {
            group.enter()
            DispatchQueue.global().async {
                player.stop()
                group.leave()
            }
        }
        group.wait()
        player.waitUntilStopped()
        wait(for: [stoppedExp], timeout: 2.0)

        XCTAssertFalse(player.isAcceptingInput)
        XCTAssertEqual(backend.stopCalls, 1)
        XCTAssertGreaterThanOrEqual(decoder.shutdownCalls, 1)
        XCTAssertGreaterThanOrEqual(presenter.flushCalls, 1)
        XCTAssertEqual(player.lifecycleState, .idle)
        XCTAssertEqual(stopReason.withLock { $0 }, .userClosed)
    }

    func testLateCallbacksFromAttemptADoNotAffectAttemptB() throws {
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        let gate = ProcessStreamingSessionGate()
        let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: presenter, sessionGate: gate)

        let connectedA = expectation(description: "connected A")
        let connectedB = expectation(description: "connected B")
        let stoppedA = expectation(description: "stopped A delivered")
        let stoppedB = expectation(description: "stopped B delivered")
        let tracking = LockedValue<(enabled: Bool, events: [PlayerEvent])>((false, []))

        player.setEventHandler { event in
            tracking.withLock { state in
                if state.enabled {
                    state.events.append(event)
                }
            }

            if case let .connectionStarted(attempt, _, _) = event {
                if attempt == 10 { connectedA.fulfill() }
                if attempt == 20 { connectedB.fulfill() }
            } else if case let .stopped(attempt, _, _, _) = event {
                if attempt == 10 { stoppedA.fulfill() }
                if attempt == 20 { stoppedB.fulfill() }
            }
        }

        try player.start(with: makeParams(attemptId: 10))
        wait(for: [connectedA], timeout: 2.0)

        backend.lock.lock()
        let staleTokenA = backend.lastToken
        let staleCallbacksA = try XCTUnwrap(backend.lastCallbacks)
        backend.lock.unlock()

        player.stopAndWait()

        // stopAndWait waits for teardown, not delivery on the asynchronous event queue.
        wait(for: [stoppedA], timeout: 2.0)
        tracking.withLock { $0.enabled = true }

        try player.start(with: makeParams(attemptId: 20))
        wait(for: [connectedB], timeout: 2.0)

        staleCallbacksA.onConnectionTerminated(staleTokenA, FL_ML_ERROR_NO_VIDEO_TRAFFIC, false)
        _ = staleCallbacksA.onSubmitDecodeUnit(staleTokenA, EncodedVideoUnit(frameNumber: 99, isKeyFrame: true, presentationTimeMs: 999, annexBData: Data([0x01])))

        XCTAssertEqual(player.lifecycleState, .waitingFirstFrame(attemptId: 20))

        player.stopAndWait()

        wait(for: [stoppedB], timeout: 2.0)
        let capturedB = tracking.withLock { $0.events }
        XCTAssertTrue(capturedB.allSatisfy { $0.attemptId == 20 }, "Stale attempt A leaked into B events: \(capturedB)")
    }

    func testDistinguishesNoVideoTrafficFromLocalDecodeFailureAndControlLoss() throws {
        // 1. No video traffic (-100)
        do {
            let backend = MockStreamingBackend()
            let player = AppleStreamPlayer(backend: backend, decoder: MockDecoder(), presenter: MockPresenter(), sessionGate: ProcessStreamingSessionGate())
            let connected = expectation(description: "connected")
            let failed = expectation(description: "no video traffic")
            let failureBox = LockedValue<PlayerFailure?>(nil)

            player.setEventHandler { event in
                if case .connectionStarted = event { connected.fulfill() }
                if case let .failed(_, f, _) = event {
                    failureBox.withLock { $0 = f }
                    failed.fulfill()
                }
            }

            try player.start(with: makeParams(attemptId: 30))
            wait(for: [connected], timeout: 2.0)

            backend.lock.lock()
            let tok = backend.lastToken
            let cb = backend.lastCallbacks
            backend.lock.unlock()

            cb?.onConnectionTerminated(tok, FL_ML_ERROR_NO_VIDEO_TRAFFIC, false)
            wait(for: [failed], timeout: 2.0)
            player.waitUntilStopped()

            let recorded = try XCTUnwrap(failureBox.withLock { $0 })
            XCTAssertEqual(recorded.category, .noVideoTraffic(errorCode: FL_ML_ERROR_NO_VIDEO_TRAFFIC))
            XCTAssertFalse(recorded.category.isLocalDecodeFailure)
            XCTAssertTrue(recorded.category.isNetworkOrVideoDeliveryFailure)
        }

        // 2. Local first-frame decode failure
        do {
            let backend = MockStreamingBackend()
            let decoder = MockDecoder()
            let player = AppleStreamPlayer(backend: backend, decoder: decoder, presenter: MockPresenter(), sessionGate: ProcessStreamingSessionGate())
            let connected = expectation(description: "connected")
            let failed = expectation(description: "local decode failed")
            let failureBox = LockedValue<PlayerFailure?>(nil)

            player.setEventHandler { event in
                if case .connectionStarted = event { connected.fulfill() }
                if case let .failed(_, f, _) = event {
                    failureBox.withLock { $0 = f }
                    failed.fulfill()
                }
            }

            decoder.submitHandler = { _, cb in
                cb?.onDecodeFailure(true, -12909, "mock VT failure")
                return .needIDR
            }

            try player.start(with: makeParams(attemptId: 31))
            wait(for: [connected], timeout: 2.0)

            backend.lock.lock()
            let tok = backend.lastToken
            let cb = backend.lastCallbacks
            backend.lock.unlock()

            _ = cb?.onSubmitDecodeUnit(tok, EncodedVideoUnit(frameNumber: 1, isKeyFrame: true, presentationTimeMs: 0, annexBData: Data([0x00, 0x00, 0x00, 0x01, 0x67])))
            wait(for: [failed], timeout: 2.0)
            player.waitUntilStopped()

            let recorded = try XCTUnwrap(failureBox.withLock { $0 })
            XCTAssertEqual(recorded.category, .firstFrameDecodeFailed(osStatus: -12909))
            XCTAssertTrue(recorded.category.isLocalDecodeFailure)
            XCTAssertFalse(recorded.category.isNetworkOrVideoDeliveryFailure)
        }

        // 3. Control stream lost during playback
        do {
            let failure = ConnectionFailureClassifier.classifyTermination(
                errorCode: ECONNRESET,
                controlStreamLost: true,
                receivedAnyVideoUnit: true,
                firstFramePresented: true
            )
            XCTAssertEqual(failure.category, .streamInterrupted(errorCode: ECONNRESET, controlStreamLost: true))
            XCTAssertTrue(failure.category.isNetworkOrVideoDeliveryFailure)
        }

        // 4. Connection stage transport error vs non-transport refusal
        do {
            let netFail = ConnectionFailureClassifier.classifyStageFailure(
                stage: FL_STAGE_RTSP_HANDSHAKE,
                stageName: "RTSP handshake",
                errorCode: ECONNREFUSED
            )
            XCTAssertEqual(netFail.category, .connectionFailed(stage: "RTSP handshake", errorCode: ECONNREFUSED, isTransportError: true))

            let authFail = ConnectionFailureClassifier.classifyStageFailure(
                stage: FL_STAGE_RTSP_HANDSHAKE,
                stageName: "RTSP handshake",
                errorCode: 401
            )
            XCTAssertEqual(authFail.category, .connectionFailed(stage: "RTSP handshake", errorCode: 401, isTransportError: false))
        }
    }
}
