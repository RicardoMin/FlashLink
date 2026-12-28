// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
import CoreMedia
import CoreVideo
import AVFoundation
@testable import FlashLinkApplePlayer
import Foundation
import QuartzCore
import VideoToolbox
import XCTest

private final class TestLockedBox<Value>: @unchecked Sendable {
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

final class VideoToolboxPipelineTests: XCTestCase {
    func testVideoClockKeepsFrameCadenceAcrossMultipleRTPAndMillisecondWraps() {
        var clock = VideoPresentationClock()
        let origin = UInt64(UInt32.max) - 360
        // Two days of 90 kHz timestamps, including a frame on each side
        // of the first wrap. Integer milliseconds lose <1 ms per wrap.
        for ms in [0, 8, 16] + Array(stride(from: 1_000, through: 172_800_000, by: 1_000)) {
            let rtp = UInt32(truncatingIfNeeded: origin + UInt64(ms) * 90)
            let pts = clock.next(rtp / 90)
            guard pts.timescale == 1_000, abs(pts.value - Int64(ms)) <= 5 else {
                return XCTFail("RTP time drifted at \(ms) ms: \(pts)")
            }
        }
        clock = VideoPresentationClock()
        XCTAssertEqual(clock.next(.max - 7).value, 0)
        XCTAssertEqual(clock.next(1).value, 9)
        XCTAssertEqual(clock.next(9).value, 17)
    }

    func testClockReanchorsAfterHostRestartOrSyntheticTimestampAtRTPZero() {
        var clock = VideoPresentationClock()
        let times: [UInt32] = [47_721_850, 11_800_000, 8, 16, 16, 8, 24]
        XCTAssertEqual(times.map { clock.next($0).value }, [0, 1, 2, 10, 11, 12, 28])
    }

    // Headless CI has no WindowServer-backed view. Simulate only the output readiness
    // signal; enqueue, Core Animation completion and generation checks remain real.
    private func simulatedVisiblePresenter() -> AVSampleBufferDisplayLayerPresenter {
        AVSampleBufferDisplayLayerPresenter(displayLayer: AVSampleBufferDisplayLayer(), canPresent: { _ in true })
    }

    func testDetachedLayerTreeDoesNotReportPresentation() throws {
        let presenter = AVSampleBufferDisplayLayerPresenter()
        let root = CALayer()
        root.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        presenter.displayLayer.frame = root.bounds
        root.addSublayer(presenter.displayLayer)
        presenter.beginSession(token: 1)
        let frame = try makeTestDecodedFrame(sessionToken: 1, generation: 1)
        let presented = expectation(description: "detached layer must not report a visible frame")
        presented.isInverted = true
        XCTAssertTrue(presenter.enqueue(frame, onEnqueued: { _, _ in },
                                       onPresented: { _, _ in presented.fulfill() }))
        withExtendedLifetime(root) { wait(for: [presented], timeout: 0.15) }
    }

    func testRealHEVCMainHardwareDecodeAt120FPSTimestampsAfterResizeAndResume() throws {
        try XCTSkipUnless(VideoToolboxDecoder.supportsHardwareHEVC, "Requires hardware HEVC on a physical client")
        let initial = encodeAnnexB(width: 640, height: 360, count: 12, basePtsMs: 0, codec: .hevc, fps: 120)
        let resized = encodeAnnexB(width: 1280, height: 720, count: 4, basePtsMs: 100, codec: .hevc, fps: 120)
        try XCTSkipIf(initial.isEmpty && resized.isEmpty, "A local HEVC encoder is required to create test input")
        XCTAssertEqual(initial.count, 12)
        XCTAssertEqual(resized.count, 4)
        let first = try XCTUnwrap(initial.first)
        XCTAssertTrue(AnnexBParser.parse(annexB: first.annexBData, codec: .hevc).hasParameterSets)

        let decoder = VideoToolboxDecoder()
        defer { decoder.shutdown() }
        let frames = TestLockedBox<[DecodedVideoFrame]>([])
        let available = DispatchSemaphore(value: 0)
        XCTAssertTrue(decoder.configure(
            sessionToken: 42, codec: .hevc, initialWidth: 640, initialHeight: 360,
            callbacks: VideoDecoderCallbacks(
                onFrameDecoded: { frame in
                    frames.withLock { $0.append(frame) }
                    available.signal()
                },
                onFormatChanged: { _, _, _, _ in },
                onDecodeFailure: { _, status, message in XCTFail("\(status) \(message)") },
                onFrameDropped: { XCTFail("Unexpected VT drop") }
            )
        ))
        enum DecodeError: Error { case outputTimeout }
        func decode(_ units: [EncodedVideoUnit]) throws -> DecodedVideoFrame {
            for var unit in units {
                unit.arrival = AppleFrameArrival(
                    receiveMs: 51, enqueueMs: 53, callbackMs: 54,
                    callbackNs: DispatchTime.now().uptimeNanoseconds, hostTenthsMs: 23
                )
                XCTAssertEqual(decoder.submit(unit), .ok)
            }
            for _ in units {
                guard available.wait(timeout: .now() + 5) == .success else {
                    throw DecodeError.outputTimeout
                }
            }
            return try XCTUnwrap(frames.withLock { $0.last })
        }
        let a = try decode(initial)
        XCTAssertEqual(a.width, 640)
        XCTAssertEqual(a.presentationTimeStamp, CMTime(value: 92, timescale: 1000))
        let b = try decode(resized)
        XCTAssertGreaterThan(b.formatGeneration, a.formatGeneration)
        XCTAssertEqual(b.width, 1280)
        decoder.suspendForBackground()
        XCTAssertFalse(decoder.hasActiveSession)
        decoder.resumeFromBackground()
        let c = try decode([first])
        XCTAssertGreaterThan(c.formatGeneration, b.formatGeneration)
        XCTAssertEqual(c.width, 640)
        var repair = first
        repair.rebuildDecoder = true
        let repaired = try decode([repair])
        XCTAssertGreaterThan(repaired.formatGeneration, c.formatGeneration)
        XCTAssertEqual(try decode([first]).formatGeneration, repaired.formatGeneration)
        for frame in frames.withLock({ $0 }) {
            XCTAssertEqual(frame.sessionToken, 42)
            let timing = try XCTUnwrap(frame.frameTiming)
            XCTAssertEqual(timing.arrival.hostMs, 2.3)
            XCTAssertEqual(timing.arrival.assemblyMs, 2)
            XCTAssertLessThanOrEqual(timing.arrival.callbackNs, timing.submitNs)
            XCTAssertEqual(timing.outputNs - timing.submitNs, frame.decodeNanoseconds)
            XCTAssertEqual(CVPixelBufferGetPixelFormatType(frame.pixelBuffer), kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            if #available(iOS 17.0, macOS 10.9, *) { XCTAssertEqual(frame.hardwareAccelerated, true) }
            else { XCTAssertNil(frame.hardwareAccelerated) }
        }
    }

    func testDecodesRealH264StreamPresentsOnMountedLayerAndHandlesResolutionChange() throws {
        let frames360p = encodeAnnexB(width: 640, height: 360, count: 3, basePtsMs: 0)
        let frames720p = encodeAnnexB(width: 1280, height: 720, count: 3, basePtsMs: 64)
        XCTAssertEqual(frames360p.count, 3)
        XCTAssertEqual(frames720p.count, 3)

        let decoder = VideoToolboxDecoder()
        let presenter = simulatedVisiblePresenter()

        // Mount displayLayer onto a host layer with non-zero bounds to simulate an attached view.
        let hostLayer = CALayer()
        hostLayer.bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        presenter.displayLayer.frame = hostLayer.bounds
        hostLayer.addSublayer(presenter.displayLayer)

        let sessionToken: UInt64 = 1
        presenter.beginSession(token: sessionToken)

        struct PipelineState {
            var decodedSizes: [(Int, Int, UInt64)] = []
            var enqueuedSizes: [(Int, Int)] = []
            var presentedSizes: [(Int, Int)] = []
            var formatChanges: [(UInt64, Int, Int)] = []
            var failures: [(Bool, OSStatus, String)] = []
            var fulfilled360 = false
            var fulfilled720 = false
        }

        let state = TestLockedBox(PipelineState())
        let gotFirst360 = expectation(description: "first 360p frame presented")
        let gotFirst720 = expectation(description: "first 720p frame presented")

        let configured = decoder.configure(
            sessionToken: sessionToken,
            codec: .h264,
            initialWidth: 640,
            initialHeight: 360,
            callbacks: VideoDecoderCallbacks(
                onFrameDecoded: { frame in
                    state.withLock { $0.decodedSizes.append((frame.width, frame.height, frame.formatGeneration)) }

                    _ = presenter.enqueue(
                        frame,
                        onEnqueued: { width, height in
                            state.withLock { $0.enqueuedSizes.append((width, height)) }
                        },
                        onPresented: { width, height in
                            let (hit360, hit720): (Bool, Bool) = state.withLock { s in
                                s.presentedSizes.append((width, height))
                                let first360 = !s.fulfilled360 && width == 640 && height == 360
                                if first360 { s.fulfilled360 = true }
                                let first720 = !s.fulfilled720 && width == 1280 && height == 720
                                if first720 { s.fulfilled720 = true }
                                return (first360, first720)
                            }
                            if hit360 { gotFirst360.fulfill() }
                            if hit720 { gotFirst720.fulfill() }
                        }
                    )
                },
                onFormatChanged: { tok, generation, width, height in
                    presenter.resetForFormatChange(sessionToken: tok, generation: generation)
                    state.withLock { $0.formatChanges.append((generation, width, height)) }
                },
                onDecodeFailure: { isFirst, status, message in
                    state.withLock { $0.failures.append((isFirst, status, message)) }
                },
                onFrameDropped: {}
            )
        )
        XCTAssertTrue(configured)

        // Submitting a P-frame before any SPS/PPS must request an IDR without triggering local decode failure.
        let earlyPFrame = frames360p[1]
        XCTAssertEqual(decoder.submit(earlyPFrame), .needIDR)

        for unit in frames360p {
            XCTAssertEqual(decoder.submit(unit), .ok)
        }
        wait(for: [gotFirst360], timeout: 5.0)

        for unit in frames720p {
            XCTAssertEqual(decoder.submit(unit), .ok)
        }
        wait(for: [gotFirst720], timeout: 5.0)

        decoder.shutdown()
        presenter.flushAndClear(sessionToken: sessionToken)

        let snapshot = state.withLock { $0 }
        XCTAssertTrue(snapshot.failures.isEmpty, "unexpected decode failures: \(snapshot.failures)")
        XCTAssertGreaterThanOrEqual(snapshot.formatChanges.count, 2)
        XCTAssertEqual(snapshot.formatChanges.first?.1, 640)
        XCTAssertEqual(snapshot.formatChanges.first?.2, 360)
        XCTAssertEqual(snapshot.formatChanges.last?.1, 1280)
        XCTAssertEqual(snapshot.formatChanges.last?.2, 720)
        XCTAssertTrue(snapshot.enqueuedSizes.contains(where: { $0.0 == 640 && $0.1 == 360 }))
        XCTAssertTrue(snapshot.presentedSizes.contains(where: { $0.0 == 640 && $0.1 == 360 }))
        XCTAssertTrue(snapshot.presentedSizes.contains(where: { $0.0 == 1280 && $0.1 == 720 }))
        XCTAssertGreaterThan(snapshot.formatChanges.last?.0 ?? 0, snapshot.formatChanges.first?.0 ?? 0)
    }

    /// Regression test for P0-3: repeated early connection failures (before video setup) must NOT
    /// drift the presenter's format generation ahead of the decoder and cause a black screen on retry.
    func testRepeatedEarlyFailuresBeforeVideoSetupDoNotCauseBlackScreenOnThirdAttempt() throws {
        let frames = encodeAnnexB(width: 640, height: 360, count: 6, basePtsMs: 0)
        XCTAssertEqual(frames.count, 6)

        final class SequenceBackend: StreamingCoreBackend, @unchecked Sendable {
            let lock = NSLock()
            var callCount = 0
            let frames: [EncodedVideoUnit]
            init(frames: [EncodedVideoUnit]) { self.frames = frames }

            func startConnection(
                token: UInt64,
                params: AppleStreamLaunchParameters,
                callbacks: StreamingCoreCallbacks
            ) -> Int32 {
                lock.lock()
                callCount += 1
                let current = callCount
                lock.unlock()

                if current <= 2 {
                    // Fail BEFORE video setup (e.g. RTSP handshake failed).
                    callbacks.onStageFailed(token, 4, "RTSP handshake", 61)
                    return -1
                }

                let setupRes = callbacks.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
                guard setupRes == 0 else { return -1 }
                callbacks.onVideoStart(token)
                callbacks.onConnectionStarted(token)

                DispatchQueue.global(qos: .userInitiated).async { [frames] in
                    for unit in frames {
                        _ = callbacks.onSubmitDecodeUnit(token, unit)
                        usleep(5_000)
                    }
                }
                return 0
            }

            func interruptConnection() {}
            func stopConnection() {}
            func detachCallbacks(token: UInt64) {}
            func requestIdrFrame() {}
            func stageName(for stage: Int32) -> String { "stage_\(stage)" }
        }

        let presenter = simulatedVisiblePresenter()
        let hostLayer = CALayer()
        hostLayer.bounds = CGRect(x: 0, y: 0, width: 640, height: 360)
        presenter.displayLayer.frame = hostLayer.bounds
        hostLayer.addSublayer(presenter.displayLayer)

        let backend = SequenceBackend(frames: frames)
        let player = AppleStreamPlayer(
            backend: backend,
            decoder: VideoToolboxDecoder(),
            presenter: presenter,
            sessionGate: ProcessStreamingSessionGate()
        )

        func makeParams(_ id: UInt64) -> AppleStreamLaunchParameters {
            AppleStreamLaunchParameters(
                attemptId: id,
                address: "127.0.0.1",
                width: 640,
                height: 360,
                fps: 60,
                bitrateKbps: 5_000,
                codec: .h264,
                remoteInputAesKey: Data(repeating: 0x33, count: 16),
                remoteInputAesIv: AppleStreamLaunchParameters.makeAesIv(rikeyId: UInt32(id))
            )
        }

        // Attempts 1 and 2 fail before video setup.
        try player.start(with: makeParams(1))
        player.waitUntilStopped()
        try player.start(with: makeParams(2))
        player.waitUntilStopped()

        // Attempt 3 succeeds and streams 6 fixed-resolution H.264 frames.
        let presentedExp = expectation(description: "attempt 3 first frame presented")
        let fulfilled = TestLockedBox(false)
        player.setEventHandler { event in
            if case .firstFramePresented = event {
                let shouldFulfill = fulfilled.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldFulfill { presentedExp.fulfill() }
            }
        }

        try player.start(with: makeParams(3))
        wait(for: [presentedExp], timeout: 5.0)

        // Allow all 6 async VT frames to finish decoding and enqueuing.
        let deadline = Date().addingTimeInterval(2.0)
        while Date() < deadline {
            if let snap = player.currentTimeline, snap.decodedFrames >= 6 && snap.enqueuedFrames >= 6 {
                break
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }

        let snap = try XCTUnwrap(player.currentTimeline)
        XCTAssertEqual(snap.decodedFrames, 6)
        XCTAssertEqual(snap.enqueuedFrames, 6)
        XCTAssertEqual(snap.droppedFrames, 0)
        XCTAssertGreaterThanOrEqual(snap.presentedFrames, 1)
        XCTAssertEqual(player.lifecycleState, .playing(attemptId: 3))

        player.stopAndWait()
    }

    /// Regression test for P1-1: an unmounted display layer (superlayer == nil) may report
    /// `onEnqueued`, but MUST NOT report `onPresented`.
    func testUnmountedDisplayLayerDoesNotReportPresentation() throws {
        let presenter = AVSampleBufferDisplayLayerPresenter()
        // Intentionally do NOT attach presenter.displayLayer to any superlayer.
        XCTAssertNil(presenter.displayLayer.superlayer)
        presenter.beginSession(token: 1)

        let frame = try makeTestDecodedFrame(sessionToken: 1, generation: 1)
        let enqueued = TestLockedBox(false)
        let presented = TestLockedBox(false)

        let accepted = presenter.enqueue(
            frame,
            onEnqueued: { _, _ in enqueued.withLock { $0 = true } },
            onPresented: { _, _ in presented.withLock { $0 = true } }
        )
        XCTAssertTrue(accepted)
        XCTAssertTrue(enqueued.withLock { $0 })

        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(presented.withLock { $0 }, "Unmounted display layer must not report on-screen presentation")
    }

    /// Regression test for P1-1: flushing immediately after enqueue on a mounted layer must
    /// cancel pending presentation confirmation so it never falsely reports playback.
    func testFlushImmediatelyAfterEnqueueSuppressesPresentationCallback() throws {
        let presenter = simulatedVisiblePresenter()
        let hostLayer = CALayer()
        hostLayer.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        presenter.displayLayer.frame = hostLayer.bounds
        hostLayer.addSublayer(presenter.displayLayer)
        presenter.beginSession(token: 1)

        let frame = try makeTestDecodedFrame(sessionToken: 1, generation: 1)
        let enqueued = TestLockedBox(false)
        let presented = TestLockedBox(false)

        let accepted = presenter.enqueue(
            frame,
            onEnqueued: { _, _ in enqueued.withLock { $0 = true } },
            onPresented: { _, _ in presented.withLock { $0 = true } }
        )
        presenter.flushAndClear(sessionToken: 1)

        XCTAssertTrue(accepted)
        XCTAssertTrue(enqueued.withLock { $0 })

        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(presented.withLock { $0 }, "Frame flushed immediately after enqueue must not report presentation")
    }

    @MainActor
    func testHighRatePresentationConfirmsOnlyLatestFramePerTickAndDropsFlushedFrames() async throws {
        let presenter = simulatedVisiblePresenter()
        let root = CALayer()
        root.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        presenter.displayLayer.frame = root.bounds
        root.addSublayer(presenter.displayLayer)
        defer { root.sublayers = nil }
        presenter.beginSession(token: 1)
        presenter.setDisplayLinkActive(true)
        let enqueued = TestLockedBox<[Int]>([])
        let presented = TestLockedBox<[Int]>([])
        let latest = expectation(description: "newest frame committed")
        let immediate = expectation(description: "ordinary presentation restored")
        func submit(_ index: Int) throws {
            let frame = try makeTestDecodedFrame(sessionToken: 1, generation: 1)
            XCTAssertTrue(presenter.enqueue(frame, onEnqueued: { _, _ in
                enqueued.withLock { $0.append(index) }
            }, onPresented: { _, _ in
                presented.withLock { $0.append(index) }
                switch index {
                case 2: latest.fulfill()
                case 4: immediate.fulfill()
                default: XCTFail("Unexpected presentation of frame \(index)")
                }
            }))
        }
        func drainMainQueue() async {
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }
        try submit(1)
        try submit(2)
        await drainMainQueue()
        XCTAssertEqual(enqueued.withLock { $0 }, [1, 2])
        XCTAssertEqual(presented.withLock { $0 }, [])
        presenter.displayTick()
        presenter.displayTick()
        await fulfillment(of: [latest], timeout: 2)
        try submit(3)
        await drainMainQueue()
        presenter.flushAndClear(sessionToken: 1)
        presenter.setDisplayLinkActive(false)
        try submit(4)
        await fulfillment(of: [immediate], timeout: 2)
        XCTAssertEqual(presented.withLock { $0 }, [2, 4])
    }

    @MainActor
    func testStalledMainQueueConfirmsOnlyNewestWithoutWaitingForAnotherTick() async throws {
        let presenter = simulatedVisiblePresenter()
        let root = CALayer()
        root.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        presenter.displayLayer.frame = root.bounds
        root.addSublayer(presenter.displayLayer)
        defer { root.sublayers = nil }
        presenter.beginSession(token: 1)
        let latest = expectation(description: "latest unpaced submission")
        let count = TestLockedBox(0)
        for index in 1...24 {
            let frame = try makeTestDecodedFrame(sessionToken: 1, generation: 1, pts: Int64(index))
            XCTAssertTrue(presenter.enqueue(frame, onEnqueued: { _, _ in
                count.withLock { $0 += 1 }
            }, onPresented: { _, _ in
                XCTAssertEqual(index, 24)
                if index == 24 { latest.fulfill() }
            }))
        }
        XCTAssertEqual(count.withLock { $0 }, 24)
        let late = try makeTestDecodedFrame(sessionToken: 1, generation: 1, pts: 20)
        XCTAssertFalse(presenter.enqueue(late, onEnqueued: { _, _ in XCTFail() }, onPresented: { _, _ in XCTFail() }))
        await fulfillment(of: [latest], timeout: 2)
        presenter.resetForFormatChange(sessionToken: 1, generation: 2)
        let reset = try makeTestDecodedFrame(sessionToken: 1, generation: 2, pts: 0)
        XCTAssertTrue(presenter.enqueue(reset, onEnqueued: { _, _ in }, onPresented: { _, _ in XCTFail() }))
        presenter.suspendForBackground(sessionToken: 1)
    }

    @MainActor
    func testReentrantEnqueueAndStaleResizeCannotReplaceNewerConfirmation() async throws {
        let presenter = simulatedVisiblePresenter()
        let root = CALayer()
        root.bounds = CGRect(x: 0, y: 0, width: 320, height: 180)
        presenter.displayLayer.frame = root.bounds
        root.addSublayer(presenter.displayLayer)
        defer { root.sublayers = nil }
        let noSession = try makeTestDecodedFrame(sessionToken: 0, generation: 1)
        XCTAssertFalse(presenter.enqueue(noSession, onEnqueued: { _, _ in XCTFail() }, onPresented: { _, _ in XCTFail() }))
        presenter.beginSession(token: 1)
        presenter.setDisplayLinkActive(true)
        let first = try makeTestDecodedFrame(sessionToken: 1, generation: 1, pts: 1)
        let newest = try makeTestDecodedFrame(sessionToken: 1, generation: 1, pts: 3)
        let stale = try makeTestDecodedFrame(sessionToken: 1, generation: 1, pts: 2, width: 640)
        let confirmed = expectation(description: "reentrant latest frame")
        XCTAssertTrue(presenter.enqueue(first, onEnqueued: { _, _ in
            XCTAssertTrue(presenter.enqueue(newest, onEnqueued: { _, _ in }, onPresented: { _, _ in
                confirmed.fulfill()
            }))
        }, onPresented: { _, _ in XCTFail("The older callback must not replace the newer one") }))
        XCTAssertFalse(presenter.enqueue(stale, onEnqueued: { _, _ in XCTFail() }, onPresented: { _, _ in XCTFail() }))
        presenter.displayTick()
        await fulfillment(of: [confirmed], timeout: 2)
    }

    func testSlowSecondaryScreenKeepsOnlyLatestAndNeedsNewConsentAfterSuspend() throws {
        let presenter = simulatedVisiblePresenter()
        let started = DispatchSemaphore(value: 0)
        let busyScreen = NSLock()
        let latest = DispatchSemaphore(value: 0)
        let events = TestLockedBox<[Int64]>([])
        let output = ExternalVideoOutput(draw: { frame in
            let value = frame.presentationTimeStamp.value
            events.withLock { $0.append(value) }
            if value == 1 {
                started.signal()
                // Model a renderer busy with its first image. Use an owned
                // lock so the worker can donate priority to the producer.
                if busyScreen.lock(before: Date(timeIntervalSinceNow: 3)) {
                    busyScreen.unlock()
                } else {
                    XCTFail("A busy second screen blocked the primary presenter")
                }
            }
            if value == 16 { latest.signal() }
        }, blank: { events.withLock { $0.append(-1) } })
        func send(_ pts: Int64, token: UInt64 = 1) throws {
            let frame = try makeTestDecodedFrame(sessionToken: token, generation: 1, pts: pts)
            XCTAssertTrue(presenter.enqueue(frame, onEnqueued: { _, _ in }, onPresented: { _, _ in }))
        }
        XCTAssertFalse(presenter.setExternalOutput(output))
        presenter.beginSession(token: 1)
        try send(0)
        XCTAssertTrue(presenter.setExternalOutput(output))
        try busyScreen.withLock {
            try send(1)
            XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
            for index in 2...16 { try send(Int64(index)) }
        }
        XCTAssertEqual(latest.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(events.withLock { $0 }, [1, 16])
        presenter.suspendForBackground(sessionToken: 1)
        XCTAssertFalse(presenter.setExternalOutput(output))
        presenter.resumeFromBackground(sessionToken: 1)
        try send(17)
        presenter.beginSession(token: 2)
        try send(18, token: 2)
        XCTAssertEqual(events.withLock { $0 }, [1, 16, -1])
        XCTAssertTrue(presenter.setExternalOutput(output))
        presenter.beginSession(token: 3)
        try send(19, token: 3)
        presenter.flushAndClear()
        XCTAssertEqual(events.withLock { $0 }, [1, 16, -1, -1])
    }

    func testStaleGenerationAndStaleSessionFramesAreRejectedByPresenter() throws {
        let presenter = AVSampleBufferDisplayLayerPresenter()
        presenter.beginSession(token: 2)
        presenter.resetForFormatChange(sessionToken: 2, generation: 5)

        // Older format generation in the same session -> rejected.
        let staleGenFrame = try makeTestDecodedFrame(sessionToken: 2, generation: 4)
        let presented = TestLockedBox(false)
        XCTAssertFalse(presenter.enqueue(
            staleGenFrame,
            onEnqueued: { _, _ in presented.withLock { $0 = true } },
            onPresented: { _, _ in presented.withLock { $0 = true } }
        ))
        XCTAssertFalse(presented.withLock { $0 })

        // Frame from an older session token even with higher generation -> rejected.
        let staleSessionFrame = try makeTestDecodedFrame(sessionToken: 1, generation: 99)
        XCTAssertFalse(presenter.enqueue(
            staleSessionFrame,
            onEnqueued: { _, _ in presented.withLock { $0 = true } },
            onPresented: { _, _ in presented.withLock { $0 = true } }
        ))
        XCTAssertFalse(presented.withLock { $0 })
    }

    func testCorruptParameterSetsReportFirstFrameLocalDecodeFailure() {
        let decoder = VideoToolboxDecoder()
        let failedExpectation = expectation(description: "first frame local decode failure")
        let resultBox = TestLockedBox<(recordedIsFirst: Bool, fulfilled: Bool)>((false, false))

        XCTAssertTrue(decoder.configure(
            sessionToken: 1,
            codec: .h264,
            initialWidth: 640,
            initialHeight: 360,
            callbacks: VideoDecoderCallbacks(
                onFrameDecoded: { _ in },
                onFormatChanged: { _, _, _, _ in },
                onDecodeFailure: { isFirst, _, _ in
                    let shouldFulfill = resultBox.withLock { state -> Bool in
                        guard !state.fulfilled else { return false }
                        state.recordedIsFirst = isFirst
                        state.fulfilled = true
                        return true
                    }
                    if shouldFulfill {
                        failedExpectation.fulfill()
                    }
                },
                onFrameDropped: {}
            )
        ))

        // Corrupt SPS (type 7) + PPS (type 8) + IDR (type 5) that fail format description creation.
        var badAnnexB = Data()
        badAnnexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x67]) // truncated SPS
        badAnnexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x68]) // truncated PPS
        badAnnexB.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x65, 0x00])

        let result = decoder.submit(EncodedVideoUnit(frameNumber: 1, isKeyFrame: true, presentationTimeMs: 0, annexBData: badAnnexB))
        XCTAssertEqual(result, .needIDR)
        wait(for: [failedExpectation], timeout: 2.0)

        XCTAssertTrue(resultBox.withLock { $0.recordedIsFirst })
        decoder.shutdown()
    }

    func testAspectFitVideoRectCalculation() {
        let pillar = AVSampleBufferDisplayLayerPresenter.aspectFitVideoRect(
            videoWidth: 1920,
            videoHeight: 1080,
            containerSize: CGSize(width: 2000, height: 900)
        )
        XCTAssertEqual(pillar.height, 900, accuracy: 0.01)
        XCTAssertEqual(pillar.width, 1600, accuracy: 0.01)
        XCTAssertEqual(pillar.origin.x, 200, accuracy: 0.01)
        XCTAssertEqual(pillar.origin.y, 0, accuracy: 0.01)

        let letter = AVSampleBufferDisplayLayerPresenter.aspectFitVideoRect(
            videoWidth: 1920,
            videoHeight: 1080,
            containerSize: CGSize(width: 1600, height: 1200)
        )
        XCTAssertEqual(letter.width, 1600, accuracy: 0.01)
        XCTAssertEqual(letter.height, 900, accuracy: 0.01)
        XCTAssertEqual(letter.origin.x, 0, accuracy: 0.01)
        XCTAssertEqual(letter.origin.y, 150, accuracy: 0.01)
    }

    // MARK: - Helpers

    private func makeTestDecodedFrame(sessionToken: UInt64, generation: UInt64, pts: Int64 = 16,
                                      width: Int = 320) throws -> DecodedVideoFrame {
        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            180,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pb
        )
        XCTAssertEqual(status, kCVReturnSuccess)
        let pixelBuffer = try XCTUnwrap(pb)
        return DecodedVideoFrame(
            pixelBuffer: pixelBuffer,
            presentationTimeStamp: CMTime(value: pts, timescale: 1000),
            width: width,
            height: 180,
            sessionToken: sessionToken,
            formatGeneration: generation,
            isKeyFrame: true,
            hardwareAccelerated: true
        )
    }

    private func encodeAnnexB(width: Int, height: Int, count: Int, basePtsMs: UInt32,
                              codec: AppleVideoCodec = .h264, fps: Int32 = 60) -> [EncodedVideoUnit] {
        final class Box {
            let lock = NSLock()
            var units: [EncodedVideoUnit] = []
            var frameNumber: Int32 = 1
            var basePtsMs: UInt32 = 0
        }

        let box = Box()
        box.basePtsMs = basePtsMs

        let callback: VTCompressionOutputCallback = { refCon, _, status, _, sampleBuffer in
            guard status == noErr, let refCon, let sampleBuffer else { return }
            let box = Unmanaged<Box>.fromOpaque(refCon).takeUnretainedValue()
            let startCode: [UInt8] = [0x00, 0x00, 0x00, 0x01]
            var isKeyFrame = true
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]],
               let first = attachments.first,
               let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
                isKeyFrame = !notSync
            }

            var annexB = Data()
            if isKeyFrame, let fmt = CMSampleBufferGetFormatDescription(sampleBuffer) {
                let getSet = CMFormatDescriptionGetMediaSubType(fmt) == kCMVideoCodecType_HEVC
                    ? CMVideoFormatDescriptionGetHEVCParameterSetAtIndex
                    : CMVideoFormatDescriptionGetH264ParameterSetAtIndex
                var paramCount = 0
                guard getSet(fmt, 0, nil, nil, &paramCount, nil) == noErr else { return }
                for idx in 0..<paramCount {
                    var ptr: UnsafePointer<UInt8>?
                    var size = 0
                    let st = getSet(fmt, idx, &ptr, &size, nil, nil)
                    if st == noErr, let ptr, size > 0 {
                        annexB.append(contentsOf: startCode)
                        annexB.append(ptr, count: size)
                    }
                }
            }

            guard let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
            var totalLen = 0
            var ptr: UnsafeMutablePointer<Int8>?
            guard CMBlockBufferGetDataPointer(
                dataBuffer,
                atOffset: 0,
                lengthAtOffsetOut: nil,
                totalLengthOut: &totalLen,
                dataPointerOut: &ptr
            ) == kCMBlockBufferNoErr, let ptr else { return }

            var offset = 0
            while offset + 4 <= totalLen {
                var lenBE: UInt32 = 0
                memcpy(&lenBE, ptr.advanced(by: offset), 4)
                let len = Int(UInt32(bigEndian: lenBE))
                offset += 4
                guard len > 0, offset + len <= totalLen else { break }
                annexB.append(contentsOf: startCode)
                annexB.append(UnsafeRawPointer(ptr.advanced(by: offset)).assumingMemoryBound(to: UInt8.self), count: len)
                offset += len
            }

            box.lock.lock()
            defer { box.lock.unlock() }
            box.units.append(EncodedVideoUnit(
                frameNumber: box.frameNumber,
                isKeyFrame: isKeyFrame,
                presentationTimeMs: box.basePtsMs &+ UInt32(CMTimeConvertScale(
                    CMSampleBufferGetPresentationTimeStamp(sampleBuffer), timescale: 1000, method: .default
                ).value),
                annexBData: annexB
            ))
            box.frameNumber += 1
        }

        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            width: Int32(width),
            height: Int32(height),
            codecType: codec == .hevc ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264,
            encoderSpecification: nil,
            imageBufferAttributes: nil,
            compressedDataAllocator: nil,
            outputCallback: callback,
            refcon: Unmanaged.passUnretained(box).toOpaque(),
            compressionSessionOut: &session
        )
        guard status == noErr, let comp = session else { return [] }

        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        let profile = codec == .hevc ? kVTProfileLevel_HEVC_Main_AutoLevel : kVTProfileLevel_H264_Baseline_AutoLevel
        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_ProfileLevel, value: profile)
        VTSessionSetProperty(comp, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: fps))
        VTCompressionSessionPrepareToEncodeFrames(comp)

        for i in 0..<count {
            var pb: CVPixelBuffer?
            guard CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                nil,
                &pb
            ) == kCVReturnSuccess, let pixelBuffer = pb else { continue }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let y = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) {
                memset(y, Int32(50 + i * 30), CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) * height)
            }
            if let uv = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) {
                memset(uv, 128, CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) * (height / 2))
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

            var props: [CFString: Any]? = nil
            if i == 0 {
                props = [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue!]
            }
            VTCompressionSessionEncodeFrame(
                comp,
                imageBuffer: pixelBuffer,
                presentationTimeStamp: CMTime(value: Int64(i), timescale: fps),
                duration: .invalid,
                frameProperties: props as CFDictionary?,
                sourceFrameRefcon: nil,
                infoFlagsOut: nil
            )
        }

        VTCompressionSessionCompleteFrames(comp, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(comp)
        return box.lock.withLock { box.units }
    }
}
