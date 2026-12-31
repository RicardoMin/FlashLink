// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import Combine
import CoreMedia
import CoreVideo
import Darwin
@testable import FlashLinkApplePlayer
import Foundation
import XCTest

private final class LockedBox<Value>: @unchecked Sendable {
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

final class AppleClientCoreSessionTests: XCTestCase {
    // MARK: - Deterministic test doubles

    private final class FakeClock: MonotonicClock, @unchecked Sendable {
        private let lock = NSLock()
        private var currentNs: UInt64

        init(startMs: UInt64 = 0) {
            self.currentNs = startMs * 1_000_000
        }

        func nowNanoseconds() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return currentNs
        }

        var nowMs: Int64 {
            Int64(nowNanoseconds() / 1_000_000)
        }

        func set(ms: UInt64) {
            lock.lock()
            currentNs = ms * 1_000_000
            lock.unlock()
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
        var lastToken: UInt64 = 0
        var lastCallbacks: StreamingCoreCallbacks?
        var stopCalls = 0

        func sendVideoSetting(token: UInt64, kind: AppleVideoSetting, id: UInt32, value: UInt32) -> Bool {
            let callback = lock.withLock { lastCallbacks?.onVideoSettingResult }
            let initial: UInt32
            switch kind {
            case .resolution: initial = (1920 << 16) | 1080
            case .bitrate: initial = 15000
            case .frameRate: initial = 60
            case .cursor: initial = 1
            }
            callback?(token, kind, id, 0, value == 0 ? initial : value)
            return callback != nil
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

        func interruptConnection() {}
        func stopConnection() {
            lock.lock()
            stopCalls += 1
            lock.unlock()
        }
        func detachCallbacks(token: UInt64) {}
        private var idrCount = 0
        var keyframes: Int { lock.withLock { idrCount } }
        func requestIdrFrame() { lock.withLock { idrCount += 1 } }
        func stageName(for stage: Int32) -> String { "stage_\(stage)" }
    }

    private final class MockDecoder: AppleVideoDecoding, @unchecked Sendable {
        let lock = NSLock()
        var callbacks: VideoDecoderCallbacks?
        private var repairs: [Int32] = []
        var repairFrames: [Int32] { lock.withLock { repairs } }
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
            if unit.rebuildDecoder { repairs.append(unit.frameNumber) }
            let cb = callbacks
            let handler = submitHandler
            lock.unlock()
            return handler?(unit, cb) ?? .ok
        }

        func shutdown() {}
    }

    private final class MockPresenter: AppleVideoPresenting, @unchecked Sendable {
        let lock = NSLock()
        var autoPresent = true
        var pendingPresent: (@Sendable () -> Void)?

        func beginSession(token: UInt64) {
            lock.lock()
            pendingPresent = nil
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
                pendingPresent = { onPresented(frame.width, frame.height) }
            }
            lock.unlock()
            if immediate {
                onPresented(frame.width, frame.height)
            }
            return true
        }

        func triggerPresent() {
            lock.lock()
            let cb = pendingPresent
            pendingPresent = nil
            lock.unlock()
            cb?()
        }

        func resetForFormatChange(sessionToken: UInt64, generation: UInt64) {}
        func flushAndClear(sessionToken: UInt64?) {
            lock.lock()
            pendingPresent = nil
            lock.unlock()
        }
    }

    private static func makeDecodedFrame(sessionToken: UInt64 = 1) -> DecodedVideoFrame {
        var pb: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &pb)
        return DecodedVideoFrame(
            pixelBuffer: pb!,
            presentationTimeStamp: CMTime(value: 0, timescale: 1000),
            width: 1920,
            height: 1080,
            sessionToken: sessionToken,
            formatGeneration: 1,
            isKeyFrame: true,
            hardwareAccelerated: true
        )
    }

    private func makeParams(attemptId: UInt64, address: String = "192.168.1.42") -> AppleStreamLaunchParameters {
        AppleStreamLaunchParameters(
            attemptId: attemptId,
            address: address,
            remoteInputAesKey: Data(repeating: 0x33, count: 16),
            remoteInputAesIv: AppleStreamLaunchParameters.makeAesIv(rikeyId: UInt32(truncatingIfNeeded: attemptId))
        )
    }

    // MARK: - Unified Rust client core tests

    func testCapabilitiesUseCanonicalRustFieldsAndConservativeFallbacks() throws {
        func parse(_ line: String) -> AppleDeviceCapabilities? {
            AppleRustClientCore.parseCapabilities(Data(line.utf8))
        }
        let pc = try XCTUnwrap(parse("CAPABILITIES/1 windows host,client available none\n"))
        XCTAssertEqual(pc.platform, "windows")
        XCTAssertEqual(pc.roles, ["host", "client"])
        XCTAssertEqual(pc.privacy, .available)
        let waiting = try XCTUnwrap(parse("CAPABILITIES/1 windows host unavailable heartbeat_required\r\n"))
        XCTAssertEqual(waiting.privacy, .unavailable)
        XCTAssertEqual(waiting.reason, "heartbeat_required")
        XCTAssertEqual(parse("CAPABILITIES/1 macos host unsupported unsupported\n")?.privacy, .unsupported)
        XCTAssertEqual(parse("CAPABILITIES/1 windows host")?.privacy, .unknown)
        XCTAssertEqual(parse("CAPABILITIES/1 windows client available none\n")?.privacy, .unknown)
        let future = try XCTUnwrap(parse("CAPABILITIES/1 other host,observer maybe later\n"))
        XCTAssertEqual(future.platform, "unknown")
        XCTAssertEqual(future.roles, ["host"])
        XCTAssertEqual(future.privacy, .unknown)
        XCTAssertNil(parse("NO\n"))
        XCTAssertNil(parse("CAPABILITIES/1 windows host available none\nextra\n"))
        XCTAssertNil(AppleRustClientCore.parseCapabilities(Data(repeating: 97, count: 257)))
        XCTAssertNil(AppleRustClientCore.parseCapabilities(Data([0xff])))
    }

    func testRustClientCoreABIVersionsAndSharedHelpers() throws {
        XCTAssertEqual(AppleRustClientCore.abiVersion, 1)
        XCTAssertEqual(AppleRustClientCore.sessionABIVersion, 1)
        XCTAssertTrue(fl_core_abi_self_check())

        let der = Data("flashlink-apple-certificate-der".utf8)
        let fingerprint = try XCTUnwrap(AppleRustClientCore.certificateFingerprint(der: der))
        XCTAssertEqual(fingerprint.count, 64)
        XCTAssertTrue(AppleRustClientCore.verifyCertificate(expectedHostId: fingerprint, der: der))
        XCTAssertFalse(AppleRustClientCore.verifyCertificate(expectedHostId: fingerprint, der: Data("tampered".utf8)))

        let confirmation = try XCTUnwrap(AppleRustClientCore.confirmationCode(hostId: fingerprint, pin: "7391"))
        XCTAssertTrue(confirmation.hasSuffix(" 7391"))
        XCTAssertEqual(confirmation.count, 19)
        XCTAssertNil(AppleRustClientCore.confirmationCode(hostId: fingerprint, pin: "123"))

        let packet = Data("FLASHLINK_HOST/1 nonce99 47989 \(fingerprint) Studio Windows\n".utf8)
        let host = try XCTUnwrap(
            AppleRustClientCore.parseDiscovery(packet: packet, nonce: "nonce99", sourceIPv4Address: "192.168.10.25")
        )
        XCTAssertEqual(host.id, fingerprint)
        XCTAssertEqual(host.name, "Studio Windows")
        XCTAssertEqual(host.address, "192.168.10.25")
        XCTAssertEqual(host.port, 47989)
        XCTAssertEqual(host.endpoint, "192.168.10.25:47989")

        XCTAssertNil(
            AppleRustClientCore.parseDiscovery(
                packet: packet,
                nonce: "wrong-nonce",
                sourceIPv4Address: "192.168.10.25"
            )
        )
        XCTAssertNil(
            AppleRustClientCore.parseDiscovery(
                packet: packet,
                nonce: "nonce99",
                sourceIPv4Address: "192.168.10.25",
                expectedHostId: String(repeating: "0", count: 64)
            )
        )

        XCTAssertEqual(AppleRustClientCore.peerStatus(sameDevice: true, paired: true), .ok)
        XCTAssertEqual(AppleRustClientCore.peerStatus(sameDevice: true, paired: false), .revoked)
        XCTAssertEqual(AppleRustClientCore.peerStatus(sameDevice: false, paired: true), .identityError)
        XCTAssertEqual(AppleRustClientCore.verifyPeer(expectedUUID: "host-a", actualUUID: "host-a", paired: true), .ok)
        XCTAssertEqual(AppleRustClientCore.verifyPeer(expectedUUID: "host-a", actualUUID: "host-b", paired: true), .identityError)
        XCTAssertEqual(AppleRustClientCore.verifyPeer(expectedUUID: "host-a", actualUUID: "host-a", paired: false), .revoked)

        let apps = [
            AppleHostApp(id: 7, name: "Big Picture"),
            AppleHostApp(id: 99, name: "Desktop"),
        ]
        XCTAssertEqual(AppleRustClientCore.selectDesktop(runningAppId: 0, apps: apps), .launch(appId: 99))
        XCTAssertEqual(AppleRustClientCore.selectDesktop(runningAppId: 99, apps: apps), .resume(appId: 99))
        XCTAssertEqual(AppleRustClientCore.selectDesktop(runningAppId: 7, apps: apps), .busy)
        XCTAssertEqual(AppleRustClientCore.selectDesktop(runningAppId: 0, apps: [AppleHostApp(id: 7, name: "Game")]), .missing)

        XCTAssertEqual(AppleRustClientCore.normalizePairCode(" ab23-cd45 "), "AB23CD45")
        XCTAssertEqual(AppleRustClientCore.formatPairCode("ab23 cd45"), "AB23-CD45")
        XCTAssertNil(AppleRustClientCore.normalizePairCode("0000-1111"))

        XCTAssertEqual(
            AppleRustClientCore.bridgeProbeDecision(savedUUID: nil, actualUUID: "u1", paired: true),
            .restore
        )
        XCTAssertEqual(
            AppleRustClientCore.bridgeProbeDecision(savedUUID: nil, actualUUID: "u1", paired: false),
            .authorize
        )
        XCTAssertEqual(
            AppleRustClientCore.bridgeProbeDecision(savedUUID: "u1", actualUUID: "u2", paired: true),
            .identityError
        )
        XCTAssertEqual(
            AppleRustClientCore.bridgeProbeDecision(savedUUID: "u1", actualUUID: "u1", paired: false),
            .revoked
        )
        XCTAssertEqual(
            AppleRustClientCore.bridgeProbeDecision(savedUUID: nil, actualUUID: nil, paired: false, failureKind: .identity),
            .identityError
        )

        XCTAssertEqual(AppleRustClientCore.registrationRetryDelayMs(justPaired: true, httpStatus: 404, elapsedMs: 500), 400)
        XCTAssertEqual(AppleRustClientCore.registrationRetryDelayMs(justPaired: true, httpStatus: 404, elapsedMs: 2_500), 1_500)
        XCTAssertNil(AppleRustClientCore.registrationRetryDelayMs(justPaired: true, httpStatus: 404, elapsedMs: 30_000))
        XCTAssertNil(AppleRustClientCore.registrationRetryDelayMs(justPaired: false, httpStatus: 404, elapsedMs: 500))

        XCTAssertLessThan(
            AppleRustClientCore.addressPriority(onLink: true, recent: true, manual: false, privateIPv4: true),
            AppleRustClientCore.addressPriority(onLink: false, recent: true, manual: false, privateIPv4: false)
        )
        XCTAssertLessThan(
            AppleRustClientCore.addressPriority(onLink: false, recent: true, manual: false, privateIPv4: false),
            AppleRustClientCore.addressPriority(onLink: false, recent: true, manual: false, privateIPv4: true)
        )
        XCTAssertTrue(AppleRustClientCore.tryAddresses(bridgeOnly: false, relayOnly: false))
        XCTAssertFalse(AppleRustClientCore.tryAddresses(bridgeOnly: true, relayOnly: false))
        XCTAssertFalse(AppleRustClientCore.tryAddresses(bridgeOnly: false, relayOnly: true))
        XCTAssertEqual(AppleRustClientCore.retryDelayMs(step: 0, remainingMs: 15_000, immediate: false), 750)
        XCTAssertEqual(AppleRustClientCore.retryDelayMs(step: 0, remainingMs: 15_000, immediate: true), 0)
        XCTAssertNil(AppleRustClientCore.retryDelayMs(step: 0, remainingMs: 750, immediate: false))
    }

    func testSingleSeatAndOneTimeWanPairCodeLifecycle() throws {
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)

        // Malformed pair code must not claim the seat.
        XCTAssertThrowsError(try AppleClientSession.beginPairCode(rawCode: "INVALID0")) { error in
            XCTAssertEqual(error as? AppleClientBeginError, .invalidPairCode)
        }
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)

        // 1. Pre-commit failure forces entering a new code and blocks manual retry.
        do {
            let session = try AppleClientSession.beginPairCode(rawCode: "ab23-cd45")
            defer { session.releaseSeat() }
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .launching)

            // Process-wide single seat rejects concurrent second session.
            XCTAssertThrowsError(try AppleClientSession(host: "192.168.1.50")) { error in
                XCTAssertEqual(error as? AppleClientBeginError, .busy)
            }

            guard case let .prepared(a1) = session.prepare(previousAttempt: 0, mode: .connect, nowMs: 10) else {
                return XCTFail("expected initial prepare")
            }
            XCTAssertEqual(session.redeemPairCode(attempt: a1), "AB23CD45")
            XCTAssertNil(session.redeemPairCode(attempt: a1), "one-time pair code must be redeemed at most once")
            XCTAssertTrue(session.authorizing(attempt: a1))
            XCTAssertEqual(
                session.preparationFailed(attempt: a1, nowMs: 100, kind: .pairingTimeout),
                .stop
            )

            let snap = try XCTUnwrap(session.snapshot(attempt: a1))
            XCTAssertEqual(snap.phase, .finished)
            XCTAssertEqual(snap.failure, .pairingTimeout)
            XCTAssertTrue(snap.needsPairCode)
            XCTAssertFalse(snap.canRetry)
            XCTAssertEqual(session.prepare(previousAttempt: a1, mode: .retry, nowMs: 110), .ignored)
        }

        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)

        // 2. Post-commit persists paired host ID/name and unlocks normal retry.
        do {
            let session = try AppleClientSession.beginPairCode(rawCode: "ef67-gh89")
            defer { session.releaseSeat() }

            guard case let .prepared(b1) = session.prepare(previousAttempt: 0, mode: .connect, nowMs: 200) else {
                return XCTFail("expected prepare")
            }
            XCTAssertEqual(session.redeemPairCode(attempt: b1), "EF67GH89")
            XCTAssertTrue(session.authorizing(attempt: b1))

            let hostId = String(repeating: "f", count: 64)
            XCTAssertTrue(session.commitPairing(attempt: b1, hostId: hostId, hostName: "Living Room PC"))
            XCTAssertEqual(session.committedHostId(), hostId)
            XCTAssertEqual(session.committedHostName(), "Living Room PC")

            XCTAssertEqual(session.preparationFailed(attempt: b1, nowMs: 250, kind: .transport), .stop)
            let snap = try XCTUnwrap(session.snapshot(attempt: b1))
            XCTAssertFalse(snap.needsPairCode)
            XCTAssertTrue(snap.canRetry)

            guard case let .prepared(b2) = session.prepare(previousAttempt: b1, mode: .retry, nowMs: 260) else {
                return XCTFail("expected manual retry after pairing commit")
            }
            XCTAssertGreaterThan(b2, b1)
            XCTAssertEqual(session.cancel(attempt: b2, nowMs: 270), .stop)
        }

        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    // MARK: - Pre-authorized LAN playback

    private final class LANFixture {
        let clock = FakeClock(startMs: 100)
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        let gate = ProcessStreamingSessionGate()
        lazy var player = AppleStreamPlayer(
            backend: backend, decoder: decoder, presenter: presenter,
            audioRenderer: AVAudioEngineAudioRenderer(enableHardwareOutput: false),
            clock: clock, sessionGate: gate
        )

        init() {
            presenter.autoPresent = false
        }

        func launch(codecs: Int = 3) throws -> AppleLANLaunch {
            try AppleLANLaunch(json: """
                {"address":"192.168.1.8","rtsp_url":"rtspenc://192.168.1.8:48010","server_codec_mode_support":\(codecs),
                 "aes_key_hex":"0123456789abcdef0123456789abcdef","aes_iv_u32":1}
                """)
        }

        func wanLaunch(local: Int, relay: Bool = false, backup: Bool = false, codecs: Int = 3) throws -> AppleLANLaunch {
            try AppleLANLaunch(data: Data("""
                {"address":"127.0.0.1","rtsp_url":"rtspenc://127.0.0.1:48010",
                 "relay":\(relay),"relay_available":\(backup),"server_codec_mode_support":\(codecs),
                 "wan":true,"local_base":\(local),"remote_base":47989,"port_offset":\(local - 47989),
                 "aes_key_hex":"0123456789abcdef0123456789abcdef","aes_iv_u32":1}
                """.utf8), wan: true)
        }

        func connection() throws -> (UInt64, StreamingCoreCallbacks) {
            backend.lock.lock()
            let token = backend.lastToken
            let callbacks = backend.lastCallbacks
            backend.lock.unlock()
            return (token, try XCTUnwrap(callbacks))
        }

        func submit(_ number: Int32) throws {
            let (token, callbacks) = try connection()
            decoder.submitHandler = { _, cb in
                cb?.onFrameDecoded(AppleClientCoreSessionTests.makeDecodedFrame(sessionToken: token))
                return .ok
            }
            _ = callbacks.onSubmitDecodeUnit(token, EncodedVideoUnit(
                frameNumber: number, isKeyFrame: true, presentationTimeMs: 0, annexBData: Data([0])
            ))
        }
    }

    func testLANAdapterAdmitsOnceAndDoesNotRecoverWithUsedLaunch() throws {
        let f = LANFixture()
        let launch = try f.launch()
        let session = try AppleClientSession(host: launch.address)
        defer { session.releaseSeat() }
        guard case let .prepared(attempt) = session.prepare(mode: .connect, nowMs: f.clock.nowMs) else {
            return XCTFail("expected LAN preparation")
        }
        let adapter = ApplePlayerSessionAdapter(player: f.player, clock: f.clock)
        let connected = expectation(description: "LAN admitted")
        let committed = expectation(description: "LAN displayed")
        let finished = expectation(description: "one-shot LAN attempt finished")
        adapter.setUpdateHandler { update in
            switch update {
            case let .playerConnected(_, snapshot):
                XCTAssertEqual(snapshot?.link, AppleSessionLink(path: .lan, carrier: .native))
                XCTAssertEqual(snapshot?.phase, .waitingForFrame)
                connected.fulfill()
            case let .routeCommitted(_, snapshot):
                XCTAssertEqual(snapshot?.phase, .playing)
                committed.fulfill()
            case let .attemptFinished(_, action, _, snapshot):
                XCTAssertEqual(action, .stop)
                XCTAssertEqual(snapshot?.phase, .finished)
                XCTAssertEqual(snapshot?.failure, .network)
                finished.fulfill()
            default: break
            }
        }
        try adapter.startPlayback(session: session, attempt: attempt, route: .once, selectedPath: "lan") {
            launch.parameters(attemptId: $0)
        }
        wait(for: [connected], timeout: 2)
        try f.submit(1)
        XCTAssertEqual(session.snapshot(attempt: attempt)?.phase, .waitingForFrame)
        f.presenter.triggerPresent()
        wait(for: [committed], timeout: 2)
        let (token, callbacks) = try f.connection()
        callbacks.onConnectionTerminated(token, ECONNRESET, true)
        wait(for: [finished], timeout: 2)
        XCTAssertNil(adapter.boundAttempt)
    }

    @MainActor
    private func awaitPhase(_ phase: AppleLANPlayback.Phase, on playback: AppleLANPlayback) async {
        let reached = expectation(description: "LAN phase \(phase)")
        let listener = playback.$phase.first(where: { $0 == phase }).sink { _ in reached.fulfill() }
        defer { listener.cancel() }
        await fulfillment(of: [reached], timeout: 2)
        XCTAssertEqual(playback.phase, phase)
    }

    @MainActor
    func testInvalidLANPreparationReleasesSeatBeforeAnExplicitRetry() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock)
        // The IP is valid for the Rust seat. The invalid fingerprint must abort
        // preparation before either a Keychain lookup or a network request.
        let target = AppleDiscoveredHost(id: "", name: "PC", address: "192.168.1.8", port: 47989)
        for pairing in [true, false] {
            do {
                try await playback.connect(to: target, pairing: pairing) {
                    XCTFail("Invalid credentials cannot commit a new address")
                }
                XCTFail("Invalid discovery identity should fail")
            } catch {
                XCTAssertFalse(error is AppleClientBeginError)
            }
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
            XCTAssertEqual(playback.phase, .idle)
            XCTAssertNil(playback.confirmationCode)
            XCTAssertFalse(playback.pairingSaved)
            XCTAssertNil(f.gate.currentAttemptId)
        }
        let retry = try AppleClientSession(host: target.address)
        XCTAssertTrue(retry.releaseSeat())
    }

    @MainActor
    func testRecoveryReevaluatesServerCodecsAndScreenWithoutReusingLastOffer() async throws {
        let f = LANFixture()
        var count = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, hardwareHEVC: true) { _, _, _, _, _ in
            count += 1
            return try f.launch(codecs: count == 1 ? 0x301 : 3)
        }
        playback.displayCapabilities = .init(maximumFPS: 120)
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        await awaitPhase(.waitingForFrame, on: playback)
        let first = try XCTUnwrap(f.player.currentTimeline)
        XCTAssertEqual(first.preferredCodec, .hevc)
        XCTAssertEqual(first.negotiatedCodec, .hevc)
        XCTAssertEqual(first.clientRefreshRateX100, 12_000)
        try await interruptLAN(playback, fixture: f)
        playback.displayCapabilities = .init(maximumFPS: 120, lowPower: true)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await awaitPhase(.waitingForFrame, on: playback)
        let retry = try XCTUnwrap(f.player.currentTimeline)
        XCTAssertNotEqual(first.attemptId, retry.attemptId)
        XCTAssertEqual(retry.preferredCodec, .h264)
        XCTAssertEqual(retry.negotiatedCodec, .h264)
        XCTAssertNil(retry.usingHardwareDecoder)
        XCTAssertEqual(retry.clientRefreshRateX100, 6_000)
        XCTAssertEqual(count, 2)
        playback.stop()
        await awaitPhase(.idle, on: playback)
    }

    @MainActor
    func testNegotiatedH264IsAuthoritativeWhenRTSPDeclinesHEVC() async throws {
        let f = LANFixture()
        f.backend.startHandler = { token, params, callbacks in
            XCTAssertEqual(params.supportedVideoFormats, 0x101)
            XCTAssertEqual(callbacks.onVideoSetup(token, 1, params.width, params.height, params.fps), 0)
            callbacks.onConnectionStarted(token)
            return 0
        }
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, hardwareHEVC: true) { _, _, _, _, _ in
            try f.launch(codecs: 0x101)
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(f.player.currentTimeline?.negotiatedCodec, .h264)
        XCTAssertTrue(playback.diagnosticReport.contains("preferred=hevc negotiated=h264 hw=unknown"))
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(playback.lastTimeline?.negotiatedCodec, .h264)
    }

    @MainActor
    func testHEVCFailureNeedsExplicitRetryAndH264OverrideSurvivesRecoveryOnly() async throws {
        let f = LANFixture()
        var attempts = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, hardwareHEVC: true) { target, _, _, pairing, _ in
            attempts += 1
            XCTAssertFalse(pairing)
            XCTAssertEqual(target.codec, .automatic)
            XCTAssertFalse(target.forceRelay)
            return try f.wanLaunch(local: 47000 + attempts, codecs: 0x101)
        }
        try await playback.connect(to: recoveryHost, pairing: false, wan: true)
        defer { playback.stop() }
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(f.player.currentTimeline?.negotiatedCodec, .hevc)
        let callbacks = try XCTUnwrap(f.decoder.lock.withLock { f.decoder.callbacks })
        callbacks.onDecodeFailure(true, -12913, "unavailable")
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        let retry = try XCTUnwrap(playback.h264Retry)
        XCTAssertEqual(retry.host, recoveryHost)
        XCTAssertTrue(retry.wan)

        try await playback.connect(to: retry.host, pairing: false, wan: retry.wan, h264ForThisConnection: true)
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertNil(playback.h264Retry)
        XCTAssertEqual(f.player.currentTimeline?.preferredCodec, .h264)
        try await interruptLAN(playback, fixture: f)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(f.player.currentTimeline?.negotiatedCodec, .h264)
        try f.submit(3)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertEqual(playback.desktopControls.video.preferred.codec, .automatic)
        playback.stop()
        await awaitPhase(.idle, on: playback)
        try await playback.connect(to: retry.host, pairing: false, wan: retry.wan)
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(f.player.currentTimeline?.negotiatedCodec, .hevc)
        XCTAssertEqual(attempts, 4)
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertNil(playback.h264Retry)
    }

    @MainActor
    func testUnadvertisedDecoderIsRejectedAsLocalFailureWithoutRoutingRetry() async throws {
        let f = LANFixture()
        f.backend.startHandler = { token, params, callbacks in
            XCTAssertEqual(params.supportedVideoFormats, 1)
            XCTAssertEqual(callbacks.onVideoSetup(token, 0x100, params.width, params.height, params.fps), -1)
            callbacks.onStageFailed(token, 7, "video", -1)
            return -1
        }
        var requests = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, hardwareHEVC: true) { target, _, _, _, _ in
            requests += 1
            XCTAssertEqual(target.codec, .h264)
            return try f.wanLaunch(local: 47000, backup: true, codecs: 0x101)
        }
        try await playback.connect(to: recoveryHost, pairing: false, wan: true, codec: .h264)
        defer { playback.stop() }
        await awaitPhase(.idle, on: playback)
        XCTAssertTrue(playback.lastFailure?.isLocalDecodeFailure == true)
        XCTAssertEqual(requests, 1)
        XCTAssertNil(playback.lastTimeline?.negotiatedCodec)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANPlaybackWaitsForPresentationOnStartAndResumeThenReleasesBothSeats() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock)
        let launch = try f.launch()
        var presentations = 0
        try playback.start(launch) { presentations += 1 }
        defer { playback.stop() }
        XCTAssertEqual(playback.phase, .connecting)
        XCTAssertThrowsError(try playback.start(launch)) {
            XCTAssertEqual($0 as? AppleClientBeginError, .busy)
        }
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .player)
        XCTAssertNotNil(f.player.currentTimeline?.connectionEstablishedAtNs)
        f.clock.advance(ms: 20)
        try f.submit(1)
        XCTAssertNotNil(f.player.currentTimeline?.firstFrameEnqueuedAtNs)
        XCTAssertNil(f.player.currentTimeline?.firstFramePresentedAtNs)
        XCTAssertEqual(playback.phase, .waitingForFrame)
        XCTAssertEqual(presentations, 0)
        f.clock.advance(ms: 10)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertEqual(presentations, 1)

        playback.enterBackground()
        XCTAssertEqual(playback.phase, .suspended)
        XCTAssertFalse(f.player.inputController.isInputEnabled)
        playback.enterForeground()
        f.clock.advance(ms: 200)
        try f.submit(2)
        XCTAssertEqual(f.player.currentTimeline?.presentedFrames, 1)
        XCTAssertEqual(playback.phase, .resuming)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertEqual(presentations, 1)
        playback.stop()
        playback.stop()
        XCTAssertEqual(playback.phase, .stopping)
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(playback.lastTimeline?.firstFramePresentElapsedMs, 30)
        XCTAssertEqual(playback.lastTimeline?.presentedFrames, 2)
        XCTAssertNil(playback.lastFailure)
        XCTAssertEqual(playback.lastRelease?.isCleanlyReleased, true)
        XCTAssertEqual(playback.lastRelease?.completedSessionsCount, 1)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        XCTAssertNil(f.gate.currentAttemptId)
    }

    @MainActor
    func testLANPlaybackReleasesRejectedStartAndIgnoresEarlierTermination() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock)
        XCTAssertNil(f.gate.tryAcquire(attemptId: 91))
        XCTAssertThrowsError(try playback.start(f.launch())) {
            XCTAssertEqual($0 as? AppleStreamValidationError, .sessionAlreadyActive(activeAttemptId: 91))
        }
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        XCTAssertEqual(playback.phase, .idle)
        f.gate.release(attemptId: 91)
        try playback.start(f.launch()) {
            XCTFail("A stopped session must not commit the next session's address")
        }
        defer { playback.stop() }
        await awaitPhase(.waitingForFrame, on: playback)
        let (oldToken, oldCallbacks) = try f.connection()
        let mapper = f.player.inputController.coordinateMapper
        mapper.updateContainerSize(CGSize(width: 960, height: 540))
        let center = CGPoint(x: 480, y: 270)
        XCTAssertTrue(mapper.applyPinch(from: center, to: center, scaleFactor: 2).isZoomed)
        playback.stop()
        await awaitPhase(.idle, on: playback)

        try playback.start(f.launch())
        XCTAssertFalse(mapper.currentLayout.zoomTransform.isZoomed)
        await awaitPhase(.waitingForFrame, on: playback)
        let (newToken, _) = try f.connection()
        XCTAssertNotEqual(oldToken, newToken)
        oldCallbacks.onConnectionTerminated(oldToken, ECONNRESET, true)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertNil(playback.lastFailure)
        XCTAssertEqual(playback.lastRelease?.completedSessionsCount, 2)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }


    // Run the same connect -> adapter -> Rust lifecycle as the app. Only the
    // network/keychain handshake and media devices are replaced by test doubles.
    private var recoveryHost: AppleDiscoveredHost {
        AppleDiscoveredHost(id: String(repeating: "a", count: 64), name: "PC", address: "192.168.1.8", port: 47989)
    }

    @MainActor
    private func interruptLAN(_ playback: AppleLANPlayback, fixture f: LANFixture) async throws {
        await awaitPhase(.waitingForFrame, on: playback)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        let (token, callbacks) = try f.connection()
        callbacks.onConnectionTerminated(token, ECONNRESET, true)
        await awaitPhase(.recovering, on: playback)
        XCTAssertFalse(f.player.inputController.isInputEnabled)
        XCTAssertNil(f.gate.currentAttemptId)
        XCTAssertEqual(playback.recovery?.stage, .waiting)
    }

    @MainActor
    private func awaitRetry(_ attempt: Int, on playback: AppleLANPlayback) async {
        let pending = expectation(description: "Scheduled next attempt")
        let listener = playback.$recovery.first(where: {
            $0?.attempt == attempt && $0?.stage == .waiting
        }).sink { _ in pending.fulfill() }
        defer { listener.cancel() }
        await fulfillment(of: [pending], timeout: 2)
    }

    @MainActor
    private func awaitDesktopControls(_ controls: AppleLANDesktopControls) async {
        let ready = expectation(description: "Host confirmed heartbeat and privacy")
        let listener = controls.$privacy.combineLatest(controls.$hasHeartbeat)
            .first(where: { $0.0 == .on && $0.1 })
            .sink { _ in ready.fulfill() }
        defer { listener.cancel() }
        await fulfillment(of: [ready], timeout: 2)
    }

    @MainActor
    func testLANVideoSettingsAreBoundToAPresentedActiveDesktop() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in try f.launch() }
        let video = playback.desktopControls.video
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        await awaitPhase(.waitingForFrame, on: playback)
        video.setPanelVisible(true)
        XCTAssertFalse(video.checking)
        let first = expectation(description: "Actual frame reaches quality controls")
        let frame = video.$presented.first(where: { $0 != nil }).sink { _ in first.fulfill() }
        defer { frame.cancel() }
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        await fulfillment(of: [first], timeout: 2)
        let loaded = expectation(description: "Probed all three controls")
        let current = video.$values.first(where: { $0.count == 3 }).sink { _ in loaded.fulfill() }
        defer { current.cancel() }
        video.setPanelVisible(true)
        await fulfillment(of: [loaded], timeout: 2)
        XCTAssertEqual(video.resolution, AppleVideoSize(width: 1920, height: 1080))
        XCTAssertTrue(video.canSet(.resolution))
        let changed = expectation(description: "Confirmed frame rate")
        let updated = video.$values.first(where: { $0[.frameRate] == 30 }).sink { _ in changed.fulfill() }
        defer { updated.cancel() }
        video.setFrameRate(30)
        await fulfillment(of: [changed], timeout: 2)
        XCTAssertEqual(video.values[.frameRate], 30)
        playback.enterInactive()
        XCTAssertNil(video.presented)
        XCTAssertTrue(video.values.isEmpty)
        playback.enterForeground()
        XCTAssertFalse(video.canSet(.frameRate))
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertFalse(video.isBusy)
        let report = try XCTUnwrap(playback.lastReport)
        XCTAssertTrue(report.contains("· lan · recoveries=0"))
        XCTAssertTrue(report.contains("first_frame_ms="))
        XCTAssertTrue(report.contains("presented=1"))
        for sensitive in [recoveryHost.address, recoveryHost.name, recoveryHost.id, "aes_key"] {
            XCTAssertFalse(report.contains(sensitive))
        }
    }

    @MainActor
    func testLANControlsStartOnPresentationAndRequeryAfterInactivityAndRecovery() async throws {
        let f = LANFixture()
        var launches: [LANControlTarget] = []
        var queries: [LANControlTarget] = []
        var heartbeats: [LANControlTarget] = []
        let controls = AppleLANDesktopControls { action, target in
            switch action {
            case .heartbeat:
                heartbeats.append(target)
                return .heartbeat
            case .query:
                queries.append(target)
                return .on
            default:
                XCTFail("Covering or losing the desktop must not send \(action)")
                return .legacy
            }
        }
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, controls: controls) {
            target, request, attempt, _, _ in
            launches.append(LANControlTarget(host: target.host, request: request, attempt: attempt))
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        await awaitPhase(.waitingForFrame, on: playback)
        try f.submit(1)
        XCTAssertTrue(heartbeats.isEmpty)
        XCTAssertTrue(queries.isEmpty)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        await awaitDesktopControls(controls)
        let first = try XCTUnwrap(launches.first)
        XCTAssertEqual(heartbeats.last, first)
        XCTAssertEqual(queries.last, first)

        playback.enterInactive()
        XCTAssertFalse(controls.hasHeartbeat)
        XCTAssertEqual(controls.privacy, .checking)
        XCTAssertNotNil(controls.warning)
        let queryCount = queries.count
        playback.enterForeground()
        await awaitDesktopControls(controls)
        XCTAssertGreaterThan(queries.count, queryCount)
        XCTAssertEqual(queries.last, first)
        XCTAssertNil(controls.warning)

        let (token, callbacks) = try f.connection()
        callbacks.onConnectionTerminated(token, ECONNRESET, true)
        await awaitPhase(.recovering, on: playback)
        XCTAssertFalse(controls.hasHeartbeat)
        XCTAssertEqual(controls.privacy, .checking)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await awaitPhase(.waitingForFrame, on: playback)
        let retry = try XCTUnwrap(launches.last)
        XCTAssertEqual(retry.request, first.request)
        XCTAssertNotEqual(retry.attempt, first.attempt)
        try f.submit(2)
        XCTAssertEqual(heartbeats.last, first)
        XCTAssertEqual(queries.last, first)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        await awaitDesktopControls(controls)
        XCTAssertEqual(heartbeats.last, retry)
        XCTAssertEqual(queries.last, retry)
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertFalse(controls.needsExitConfirmation)
    }

    @MainActor
    func testLANLeaveDesktopWaitsForHostBeforeTeardownAndReportsMissingConfirmation() async throws {
        let f = LANFixture()
        var sent: XCTestExpectation?
        var pending: CheckedContinuation<LANControlReply, Never>?
        let controls = AppleLANDesktopControls { action, _ in
            switch action {
            case .heartbeat: return .heartbeat
            case .query: return .on
            case .leaveLock:
                return await withCheckedContinuation {
                    pending = $0
                    sent?.fulfill()
                }
            default:
                XCTFail("Unexpected desktop command \(action)")
                return .legacy
            }
        }
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, controls: controls) {
            _, _, _, _, _ in try f.launch()
        }
        defer {
            playback.stop()
            pending?.resume(returning: .legacy)
        }
        for reply in [LANControlReply.unavailable("拒绝退出设置"), .leaving] {
            try await playback.connect(to: recoveryHost, pairing: false)
            await awaitPhase(.waitingForFrame, on: playback)
            try f.submit(1)
            f.presenter.triggerPresent()
            await awaitPhase(.playing, on: playback)
            await awaitDesktopControls(controls)
            XCTAssertNil(playback.controlExitWarning)
            let requested = expectation(description: "Lock requested while the session is still active")
            sent = requested
            playback.leaveDesktop(lock: true)
            await fulfillment(of: [requested], timeout: 2)
            XCTAssertTrue(controls.isLeaving)
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .player)
            XCTAssertNotNil(f.gate.currentAttemptId)
            pending?.resume(returning: reply)
            pending = nil
            await awaitPhase(.idle, on: playback)
            XCTAssertEqual(playback.controlExitWarning == nil, reply == .leaving)
            XCTAssertEqual(playback.lastRelease?.isCleanlyReleased, true)
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
            XCTAssertNil(f.gate.currentAttemptId)
        }
    }

    @MainActor
    func testWANWatcherPausesDialsOfflineThenDrainsAndWaitsForFreshPresentation() async throws {
        let f = LANFixture()
        var status = AppleWANPlaybackState.ready
        var launches: [Int64] = []
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, pathState: { _, generation in
            XCTAssertEqual(generation, launches.last)
            return status
        }) { target, _, generation, _, _ in
            XCTAssertNil(f.gate.currentAttemptId)
            XCTAssertFalse(target.forceRelay)
            launches.append(generation)
            return try f.wanLaunch(local: 47000 + launches.count)
        }
        try await playback.connect(to: recoveryHost, pairing: false, wan: true)
        await awaitPhase(.waitingForFrame, on: playback)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        let old = try XCTUnwrap(f.player.currentTimeline?.attemptId)
        let (token, callbacks) = try f.connection()
        playback.setNetworkUnavailable(true)
        playback.checkPlaybackHealth()
        XCTAssertTrue(playback.desktopReady)
        status = .unknown
        playback.checkPlaybackHealth()
        XCTAssertTrue(playback.desktopReady)
        status = .lost
        playback.checkPlaybackHealth()
        XCTAssertFalse(f.player.inputController.isInputEnabled)
        await awaitPhase(.recovering, on: playback)
        XCTAssertEqual(playback.recovery?.stage, .waitingForNetwork)
        XCTAssertEqual(playback.lastFailure, .wanTransportLost)
        XCTAssertNil(f.gate.currentAttemptId)
        f.clock.advance(ms: 10_500)
        playback.updateRecovery()
        XCTAssertEqual(launches.count, 1)
        XCTAssertEqual(playback.recovery?.remainingSeconds, 55)
        status = .ready
        playback.setNetworkUnavailable(false)
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(Set(launches).count, 2)
        XCTAssertFalse(playback.desktopReady)
        XCTAssertFalse(f.player.requestVideoRefresh(attempt: old, presented: 0))
        XCTAssertFalse(f.player.interruptPlayback(attempt: old, failure:
            PlayerFailure(category: .wanTransportLost, message: "late")))
        callbacks.onConnectionTerminated(token, ECONNRESET, true)
        try f.submit(2)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertEqual(playback.recoveredConnections, 1)
        XCTAssertTrue(playback.diagnosticReport.contains("last_recovery_ms=10500"))
        status = .ended
        playback.checkPlaybackHealth()
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(playback.lastFailure, .wanChannelEnded)
        XCTAssertEqual(launches.count, 2)
        XCTAssertTrue(playback.lastRelease?.isCleanlyReleased == true)
    }

    @MainActor
    func testWANOfflineCountdownKeepsOriginalDeadlineAndBackoff() async throws {
        for exit in [true, false] {
            let f = LANFixture()
            var attempts = 0
            let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
                attempts += 1
                return try f.wanLaunch(local: 47001)
            }
            try await playback.connect(to: recoveryHost, pairing: false, wan: true)
            try await interruptLAN(playback, fixture: f)
            playback.setNetworkUnavailable(true)
            playback.setNetworkUnavailable(false)
            XCTAssertEqual(playback.recovery?.stage, .waiting)
            XCTAssertEqual(playback.phase, .recovering)
            playback.setNetworkUnavailable(true)
            f.clock.advance(ms: 64_999)
            playback.updateRecovery()
            XCTAssertEqual(playback.recovery?.remainingSeconds, 1)
            if exit { playback.stop() }
            f.clock.advance(ms: 1)
            playback.setNetworkUnavailable(false)
            await awaitPhase(.idle, on: playback)
            XCTAssertEqual(attempts, 1)
            XCTAssertEqual(playback.recoveryError == nil, exit)
            XCTAssertNil(f.gate.currentAttemptId)
        }
    }

    @MainActor
    func testWANWatcherSkipsInactiveSceneAndNeverRetriesClosedChannelBeforeFrame() async throws {
        let f = LANFixture()
        var status = AppleWANPlaybackState.ready
        var launches = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, pathState: { _, _ in status }) {
            _, _, _, _, _ in
            launches += 1
            return try f.wanLaunch(local: 47000, backup: true)
        }
        try await playback.connect(to: recoveryHost, pairing: false, wan: true)
        await awaitPhase(.waitingForFrame, on: playback)
        playback.enterInactive()
        status = .ended
        playback.checkPlaybackHealth()
        XCTAssertEqual(playback.phase, .waitingForFrame)
        playback.enterForeground()
        playback.checkPlaybackHealth()
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(launches, 1)
        XCTAssertEqual(playback.lastFailure, .wanChannelEnded)
    }

    @MainActor
    func testWANSustainedLossSwitchesOnlyWhenBackupIsStillAdmitted() async throws {
        let f = LANFixture()
        let controls = AppleLANDesktopControls { action, _ in
            action == .heartbeat ? .heartbeat : .off
        }
        controls.video.now = { Int(f.clock.nowMs) }
        var status = AppleWANPlaybackState.directWithRelay
        var routes: [Bool] = []
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, controls: controls,
                                        pathState: { _, _ in status }) { target, _, _, _, _ in
            XCTAssertNil(f.gate.currentAttemptId)
            routes.append(target.forceRelay)
            return try f.wanLaunch(local: 47000 + routes.count, relay: target.forceRelay, backup: !target.forceRelay)
        }
        try await playback.connect(to: recoveryHost, pairing: false, wan: true)
        await awaitPhase(.waitingForFrame, on: playback)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        let ready = expectation(description: "Trusted control channel")
        let listener = controls.$privacy.combineLatest(controls.$hasHeartbeat)
            .first(where: { $0.0 == .off && $0.1 }).sink { _ in ready.fulfill() }
        await fulfillment(of: [ready], timeout: 2)
        listener.cancel()
        func lose(_ count: Int) {
            for _ in 0..<count {
                f.clock.advance(ms: 1_000)
                controls.video.observe(.trace(missing: 12, poor: true))
            }
        }
        lose(21)
        XCTAssertTrue(playback.desktopReady)
        status = .ready
        lose(1)
        XCTAssertTrue(playback.desktopReady)
        status = .directWithRelay
        lose(1)
        XCTAssertFalse(playback.desktopReady)
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(playback.lastFailure, .directPathDegraded)
        XCTAssertEqual(routes, [false, true])
        XCTAssertTrue(playback.isRelay)
        try f.submit(2)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        lose(30)
        XCTAssertTrue(playback.desktopReady)
        XCTAssertTrue(playback.diagnosticReport.contains("degraded_handoffs=1"))
        XCTAssertEqual(playback.recoveredConnections, 1)
        playback.stop()
        await awaitPhase(.idle, on: playback)
    }

    @MainActor
    func testLongVideoStallRebuildsOnceOnFreshKeyframeAndCancelsWhenDisplayCatchesUp() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock)
        try playback.start(f.launch())
        await awaitPhase(.waitingForFrame, on: playback)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        playback.checkPlaybackHealth()
        for n in 2...17 {
            f.clock.advance(ms: 500)
            try f.submit(Int32(n))
            playback.checkPlaybackHealth()
        }
        for _ in 0..<200 where f.backend.keyframes < 3 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(f.backend.keyframes, 3)
        XCTAssertTrue(playback.diagnosticReport.contains("rebuild_requests=1"))
        let (token, callbacks) = try f.connection()
        _ = callbacks.onSubmitDecodeUnit(token, EncodedVideoUnit(
            frameNumber: 18, isKeyFrame: false, presentationTimeMs: 100, annexBData: Data([0])
        ))
        try f.submit(19)
        try f.submit(20)
        XCTAssertEqual(f.decoder.repairFrames, [19])
        f.presenter.triggerPresent()
        let current = try XCTUnwrap(f.player.currentTimeline)
        XCTAssertTrue(f.player.requestVideoRefresh(attempt: current.attemptId,
                                                  presented: current.presentedFrames, rebuild: true))
        for _ in 0..<200 where f.backend.keyframes < 4 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(f.backend.keyframes, 4)
        _ = callbacks.onSubmitDecodeUnit(token, EncodedVideoUnit(
            frameNumber: 21, isKeyFrame: false, presentationTimeMs: 200, annexBData: Data([0])
        ))
        f.presenter.triggerPresent()
        try f.submit(22)
        XCTAssertEqual(f.decoder.repairFrames, [19])
        XCTAssertTrue(playback.desktopReady)
        XCTAssertEqual(playback.recoveredConnections, 0)
        playback.stop()
        await awaitPhase(.idle, on: playback)
    }

    @MainActor
    func testLANKeyframeRepairIsBoundedAndStalePresentationsCannotFinishResume() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock)
        try playback.start(f.launch())
        await awaitPhase(.waitingForFrame, on: playback)
        playback.checkPlaybackHealth()
        for ms in [2_000, 3_000, 8_000] {
            f.clock.advance(ms: UInt64(ms))
            playback.checkPlaybackHealth()
        }
        for _ in 0..<200 where f.backend.keyframes < 2 { try await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertEqual(f.backend.keyframes, 2)
        XCTAssertFalse(playback.refreshVideo())
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertTrue(playback.refreshVideo())
        XCTAssertFalse(playback.refreshVideo())
        try f.submit(2)
        let late = try XCTUnwrap(f.presenter.lock.withLock { f.presenter.pendingPresent })
        playback.enterBackground()
        XCTAssertFalse(playback.refreshVideo())
        playback.enterForeground()
        late()
        XCTAssertEqual(f.player.currentTimeline?.presentedFrames, 1)
        XCTAssertFalse(playback.desktopReady)
        try f.submit(3)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertTrue(playback.diagnosticReport.contains("keyframe_requests=3"))
        playback.stop()
        await awaitPhase(.idle, on: playback)
    }

    func testOldPlaybackDiagnosticsOmitUnknownCodecAndCadence() throws {
        let legacy = Data("""
            {"started":1,"route":"lan","recoveries":0,"presented":125,"dropped":0,"refreshes":0,"audioErrors":0}
            """.utf8)
        let playback = try JSONDecoder().decode(AppleConnectionDiagnostics.Playback.self, from: legacy)
        XCTAssertEqual(playback.text, "last_playback path=lan recoveries=0 presented=125 dropped=0 keyframe_requests=0 audio_errors=0")
    }

    @MainActor
    func testSmartTapReleasesLANBeforeWANAndRecordsOnlySafeMilestones() async throws {
        let f = LANFixture()
        let suite = "flashlink.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var requests: [Int64] = []
        var frames = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, diagnosticsDefaults: defaults) {
            target, request, _, pairing, _ in
            XCTAssertFalse(pairing)
            XCTAssertEqual(target.host, self.recoveryHost)
            requests.append(request)
            if !target.wan {
                XCTAssertTrue(target.smart)
                f.clock.advance(ms: 800)
                throw LANFailure.lanUnreachable
            }
            XCTAssertFalse(target.smart)
            XCTAssertFalse(target.forceRelay)
            f.clock.advance(ms: 250)
            return try f.wanLaunch(local: 47000)
        }
        try await playback.connect(to: recoveryHost, pairing: false, smart: true) { frames += 1 }
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests).count, 2)
        await awaitPhase(.waitingForFrame, on: playback)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertTrue(playback.isWAN)
        XCTAssertEqual(frames, 0, "A loopback handoff cannot update the saved address")
        playback.displayCapabilities = .init(maximumFPS: 120)
        playback.displayTiming = AppleDisplayTiming(streamFPS: 120, preferredFPS: 120, callbackFPS: 80)
        playback.desktopControls.video.observe(AppleVideoWindow(
            durationMs: 1_250, received: 150, rendered: 100, missing: 0, videoKbps: 20_000,
            rttMs: 11, poor: false, decodeMs: 225, decoded: 150,
            latency: AppleVideoLatency(samples: 96, hostSamples: 82, assemblyMs: 2, queueMs: 0.5,
                                       decodeMs: 1.5, displayMs: 5, hostMs: 3, estimatedVideoMs: 17.5, clientP95Ms: 12.25)
        ))
        XCTAssertTrue(playback.diagnosticReport.contains("max_hz=120 limit=none preferred_hz=120 callbacks_fps=80"))
        XCTAssertTrue(playback.diagnosticReport.contains("avg_decode_ms=1.50"))
        XCTAssertTrue(playback.diagnosticReport.contains("client_ms=9.00 client_p95_ms=12.25 estimated_video_ms=17.50"))
        playback.stop()
        await awaitPhase(.idle, on: playback)
        let first = try XCTUnwrap(AppleConnectionDiagnostics.latest(for: recoveryHost.id, defaults: defaults))
        XCTAssertEqual(first.firstFrameMs, 1050)
        XCTAssertTrue(first.usedFallback)
        XCTAssertEqual(first.route, "跨网直连")
        XCTAssertTrue(first.text.contains("last_playback path=ice_direct"))
        XCTAssertTrue(first.text.contains("negotiated=h264 hw=yes launch_fps=60 preferred_hz=120 callbacks_fps=80"))
        XCTAssertTrue(first.text.contains("received_fps=120 presented_fps=80 avg_decode_ms=1.50"))
        XCTAssertTrue(first.text.contains("latency samples=96 host_samples=82 host_ms=3.00"))
        XCTAssertEqual(first.lastVideoLatency?.clientMs, 9)
        XCTAssertEqual(first.lastVideoLatency?.clientP95Ms, 12.25)
        XCTAssertEqual(first.lastPlaybackStarted, first.started)
        XCTAssertFalse(first.text.contains("previous_stream"))
        for sensitive in ["127.0.0.1", recoveryHost.address, recoveryHost.id, recoveryHost.name, "aes_", "0123456789"] {
            XCTAssertFalse(first.text.contains(sensitive))
        }
        let rejected = AppleLANPlayback(player: f.player, clock: f.clock, diagnosticsDefaults: defaults) {
            _, _, _, _, _ in throw LANFailure.revoked
        }
        do {
            try await rejected.connect(to: recoveryHost, pairing: false, smart: true)
            XCTFail("revoked")
        } catch { XCTAssertEqual(error as? LANFailure, .revoked) }
        let failed = try XCTUnwrap(AppleConnectionDiagnostics.latest(for: recoveryHost.id, defaults: defaults))
        XCTAssertEqual(failed.steps.last?.event, .revoked)
        XCTAssertNil(failed.firstFrameMs)
        XCTAssertTrue(failed.text.contains("previous_stream"))
        XCTAssertEqual(failed.lastPlaybackStarted, first.lastPlaybackStarted)
        XCTAssertEqual(failed.lastVideoLatency, first.lastVideoLatency)
        XCTAssertFalse(failed.usedFallback)
        playback.clearDiagnostics(for: recoveryHost.id)
        XCTAssertNil(playback.lastReport)
        XCTAssertNil(AppleConnectionDiagnostics.latest(for: recoveryHost.id, defaults: defaults))
    }

    @MainActor
    func testSmartTapNeverReplaysAnAmbiguousLaunchOrAnExplicitRoute() async throws {
        let f = LANFixture()
        for failure in [LANFailure.network, .identity, .authorization, .busy, .desktop, .audioUnavailable,
                        .audioInUse, .protocolError, .revoked, .lanUnreachable] {
            var count = 0
            let playback = AppleLANPlayback(player: f.player, clock: f.clock) { target, _, _, _, _ in
                count += 1
                XCTAssertFalse(target.wan)
                throw failure
            }
            do {
                try await playback.connect(to: recoveryHost, pairing: false, smart: failure != .lanUnreachable)
                XCTFail("Unexpected success")
            } catch { XCTAssertEqual(error as? LANFailure, failure) }
            XCTAssertEqual(count, 1)
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        }
        let remote = AppleDiscoveredHost(id: recoveryHost.id, name: "Desk", address: "", port: 47989)
        var count = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { target, _, _, _, _ in
            count += 1
            XCTAssertTrue(target.wan)
            XCTAssertFalse(target.smart)
            throw LANFailure.wanOffline
        }
        do { try await playback.connect(to: remote, pairing: false, smart: true) }
        catch { XCTAssertEqual(error as? LANFailure, .wanOffline) }
        do { try await playback.connect(to: recoveryHost, pairing: true, smart: true) }
        catch { XCTAssertEqual(error as? LANFailure, .invalid) }
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testSmartConnectionAcceptsOneMovedHintOnlyAfterTheVerifiedLANFrame() async throws {
        let f = LANFixture()
        let current = recoveryHost
        let old = AppleDiscoveredHost(id: current.id, name: current.name, address: "192.168.1.7", port: 47989)
        let candidate = AppleDiscoveredHost(id: current.id, name: "Unverified", address: current.address, port: 47989)
        var hosts: [AppleDiscoveredHost] = []
        var saved: AppleDiscoveredHost?
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, locate: { _ in candidate }) {
            target, _, _, _, _ in
            XCTAssertFalse(target.wan)
            XCTAssertTrue(target.smart)
            hosts.append(target.host)
            if hosts.count == 1 { throw LANFailure.lanUnreachable }
            return try f.launch()
        }
        try await playback.connect(to: old, pairing: false, smart: true) { saved = playback.verifiedLANHost }
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(hosts, [old, current])
        XCTAssertNil(saved)
        XCTAssertNil(playback.verifiedLANHost)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertEqual(saved, current)
        XCTAssertTrue(playback.diagnosticReport.contains("lanAddressRetry"))
        XCTAssertFalse(playback.diagnosticReport.contains(current.address))
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertNil(playback.verifiedLANHost)
    }

    @MainActor
    func testSmartDiscoverySkipsForeignHintsAndStopsIfTheMovedHostRejectsAuthorization() async throws {
        let f = LANFixture()
        let original = recoveryHost
        for matched in [false, true] {
            var visited: [String] = []
            let playback = AppleLANPlayback(player: f.player, clock: f.clock, locate: { _ in
                AppleDiscoveredHost(id: matched ? original.id : String(repeating: "c", count: 64),
                                    name: "Unexpected", address: "10.0.0.5", port: 47989)
            }) { target, _, _, _, _ in
                visited.append(target.wan ? "wan" : target.host.address)
                if target.wan { throw LANFailure.wanOffline }
                if target.host.address == original.address { throw LANFailure.lanUnreachable }
                throw LANFailure.revoked
            }
            do {
                try await playback.connect(to: original, pairing: false, smart: true)
                XCTFail("No route should have launched")
            } catch { XCTAssertEqual(error as? LANFailure, matched ? .revoked : .wanOffline) }
            XCTAssertEqual(visited, [original.address, matched ? "10.0.0.5" : "wan"])
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        }
    }

    @MainActor
    func testBackgroundDuringSmartDiscoveryCannotStartALateConnection() async throws {
        let f = LANFixture()
        let searching = expectation(description: "looking for moved computer")
        var attempts = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, locate: { host in
            searching.fulfill()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return host
        }) { _, _, _, _, _ in
            attempts += 1
            throw LANFailure.lanUnreachable
        }
        let operation = Task { try await playback.connect(to: recoveryHost, pairing: false, smart: true) }
        await fulfillment(of: [searching], timeout: 1)
        do {
            try await playback.connect(to: recoveryHost, pairing: false)
            XCTFail("Discovery still owns the user request")
        } catch { XCTAssertEqual(error as? AppleClientBeginError, .busy) }
        playback.enterBackground()
        playback.enterForeground()
        do { try await operation.value; XCTFail("Unexpected launch") }
        catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(attempts, 1)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testCancelledSmartProbeCannotOpenAnotherRoom() async throws {
        let f = LANFixture()
        let entered = expectation(description: "probing")
        var count = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
            count += 1
            entered.fulfill()
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            throw LANFailure.lanUnreachable
        }
        let task = Task { try await playback.connect(to: recoveryHost, pairing: false, smart: true) }
        await fulfillment(of: [entered], timeout: 1)
        playback.stop()
        do { try await task.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        XCTAssertEqual(count, 1)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testOnlyAnUnknownLANHostCanOfferALegacyAudioRetry() async throws {
        let f = LANFixture()
        let suite = "flashlink.audio." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var failure = LANFailure.audioUnavailable
        var requests = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, diagnosticsDefaults: defaults) {
            _, _, _, _, _ in
            requests += 1
            throw failure
        }
        func connect(wan: Bool = false, smart: Bool = false, legacy: Bool = false) async -> LANFailure? {
            do {
                try await playback.connect(to: recoveryHost, pairing: false, wan: wan,
                                           smart: smart, audio: .init(), compatibilityAudio: legacy)
                XCTFail("No media was prepared")
                return nil
            } catch { return error as? LANFailure }
        }
        let remote = await connect(wan: true)
        XCTAssertEqual(remote, .audioUnconfirmed)
        let unknown = await connect(smart: true)
        XCTAssertEqual(unknown, .audioUnavailable)
        let moved = await connect(smart: true, legacy: true)
        XCTAssertEqual(moved, .audioUnconfirmed)
        XCTAssertEqual(requests, 2)
        failure = .audioUnconfirmed
        _ = await connect()
        playback.clearDiagnostics(for: recoveryHost.id)
        XCTAssertTrue(AppleManagedAudio.known(recoveryHost.id, defaults: defaults))
        failure = .audioUnavailable
        let known = await connect()
        XCTAssertEqual(known, .audioUnconfirmed)
        let refused = await connect(legacy: true)
        XCTAssertEqual(refused, .audioUnconfirmed)
        XCTAssertEqual(requests, 4)
        AppleManagedAudio.forget(recoveryHost.id, defaults: defaults)
        XCTAssertFalse(AppleManagedAudio.known(recoveryHost.id, defaults: defaults))
    }

    @MainActor
    func testRejectedAudioChangeIsNotConfirmedByALaterHeartbeatForTheOldRoute() {
        let f = LANFixture()
        let audio = AppleStreamAudio()
        var changes: [AppleAudioPreference] = []
        audio.configure(.init(), capability: 2, player: f.player) { changes.append($0) }
        audio.resume()
        audio.apply(.init(route: .host))
        audio.received(.audioInUse, for: audio.live)
        XCTAssertNil(audio.pending)
        XCTAssertFalse(f.player.isAudioMuted)
        audio.received(.heartbeat, for: audio.live)
        XCTAssertNotNil(audio.notice)
        XCTAssertTrue(changes.isEmpty)
        audio.apply(.init(route: .host))
        audio.received(.heartbeat, for: audio.live)
        XCTAssertNil(audio.notice)
        XCTAssertEqual(changes, [.init(route: .host)])
        XCTAssertTrue(f.player.isAudioMuted)
        audio.suspend()
        audio.configure(.init(route: .host), capability: 2, player: f.player) { _ in }
        audio.end()
        XCTAssertFalse(f.player.isAudioMuted)
    }

    @MainActor
    func testManagedAudioReportsDesktopAccessWithoutAcknowledgingRejectedChanges() async {
        let f = LANFixture()
        var reply = LANControlReply.live(.ok, desktopRestricted: false)
        var changes: [AppleAudioPreference] = []
        let controls = AppleLANDesktopControls { action, _ in
            switch action {
            case .audio(.live, _): return reply
            case .query: return .off
            default: XCTFail("Unexpected control action"); return .legacy
            }
        }
        defer { controls.end() }
        controls.audio.configure(.init(), capability: 2, player: f.player) { changes.append($0) }
        controls.activate(.init(host: recoveryHost, request: 7, attempt: 2))
        for _ in 0..<1000 {
            if controls.hasHeartbeat { break }
            await Task.yield()
        }
        XCTAssertTrue(controls.hasHeartbeat)
        XCTAssertFalse(controls.desktopRestricted)
        let choice = AppleAudioPreference(route: .host)

        @MainActor func apply(_ next: LANControlReply) async {
            reply = next
            controls.audio.apply(choice)
            for _ in 0..<1000 {
                if controls.audio.pending == nil { break }
                await Task.yield()
            }
            XCTAssertNil(controls.audio.pending)
        }
        await apply(.live(.inUse, desktopRestricted: true))
        XCTAssertTrue(controls.desktopRestricted)
        XCTAssertTrue(controls.hasHeartbeat)
        XCTAssertNotNil(controls.audio.notice)
        XCTAssertFalse(f.player.isAudioMuted)
        await apply(.live(.denied, desktopRestricted: false))
        XCTAssertFalse(controls.desktopRestricted)
        XCTAssertFalse(controls.hasHeartbeat)
        XCTAssertNotNil(controls.audio.notice)
        XCTAssertTrue(changes.isEmpty)
        await apply(.live(.ok, desktopRestricted: true))
        XCTAssertTrue(controls.desktopRestricted)
        XCTAssertTrue(controls.hasHeartbeat)
        XCTAssertNil(controls.audio.notice)
        XCTAssertTrue(f.player.isAudioMuted)
        XCTAssertEqual(changes, [choice])
    }

    @MainActor
    func testManagedAudioWaitsForAckUsesLastAcceptedPolicyAndEndsBeforeRelease() async throws {
        let f = LANFixture()
        let live = expectation(description: "live")
        let changed = expectation(description: "changed")
        let ended = expectation(description: "ended")
        let preference = AppleAudioPreference(route: .host, after: .mute)
        let updated = AppleAudioPreference(route: .controller, after: .sync)
        var changes: [AppleAudioPreference] = []
        var reports: [LANAudioPhase] = []
        let controls = AppleLANDesktopControls { action, _ in
            switch action {
            case .audio(let phase, let sample):
                reports.append(phase)
                switch phase {
                case .live:
                    if reports.count == 1 {
                        XCTAssertEqual(sample.route, .host)
                        live.fulfill()
                    } else {
                        XCTAssertEqual(sample.route, .controller)
                        XCTAssertTrue(f.player.isAudioMuted)
                    }
                case .end:
                    XCTAssertEqual(sample.route, .controller)
                    XCTAssertEqual(sample.after, .sync)
                    XCTAssertEqual(AppleClientSession.currentSeatPhase, .player)
                    ended.fulfill()
                case .handoff: XCTFail("Not a handoff")
                }
                return .heartbeat
            case .heartbeat: XCTFail("Managed audio already renews the lease"); return .heartbeat
            case .leaveLock: return .leaving
            case .query: return .off
            default: return .legacy
            }
        }
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, controls: controls) { target, _, _, _, _ in
            XCTAssertEqual(target.audio, preference)
            return try AppleLANLaunch(json: """
                {"address":"192.168.1.8","rtsp_url":"rtspenc://192.168.1.8:48010",
                 "audio_capability":2,"aes_key_hex":"0123456789abcdef0123456789abcdef","aes_iv_u32":1}
                """)
        }
        playback.onAudioPreferenceChange = { changes.append($0); changed.fulfill() }
        try await playback.connect(to: recoveryHost, pairing: false, audio: preference)
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertTrue(f.player.isAudioMuted)
        XCTAssertTrue(reports.isEmpty)
        try f.submit(1)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        await fulfillment(of: [live], timeout: 1)
        controls.audio.apply(updated)
        XCTAssertTrue(changes.isEmpty)
        await fulfillment(of: [changed], timeout: 1)
        XCTAssertEqual(changes, [updated])
        XCTAssertFalse(f.player.isAudioMuted)
        playback.leaveDesktop()
        await fulfillment(of: [ended], timeout: 1)
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(reports, [.live, .live, .end])
    }

    @MainActor
    func testWANPreparationSwitchRequiresExplicitBackupAndFreshGeneration() async throws {
        let f = LANFixture()
        var attempts: [Int64] = []
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { target, _, attempt, pairing, _ in
            XCTAssertTrue(target.wan)
            XCTAssertFalse(pairing)
            attempts.append(attempt)
            if attempts.count == 1 {
                XCTAssertTrue(target.justPaired)
                XCTAssertFalse(target.forceRelay)
                throw LANFailure.wanBackup
            }
            XCTAssertFalse(target.justPaired)
            XCTAssertTrue(target.forceRelay)
            return try f.wanLaunch(local: 47002, relay: true)
        }
        try await playback.connect(to: recoveryHost, pairing: false, wan: true, justPaired: true)
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertTrue(playback.isRelay)
        XCTAssertEqual(Set(attempts).count, 2)
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertFalse(playback.isRelay)
        for failure in [LANFailure.identity, .revoked, .wanUnavailable, .wanDirect, .wanRelaySetup, .wanRelay] {
            var calls = 0
            let rejected = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
                calls += 1
                throw failure
            }
            do {
                try await rejected.connect(to: recoveryHost, pairing: false, wan: true)
                XCTFail("Terminal errors must not start a relay")
            } catch {
                XCTAssertEqual(error as? LANFailure, failure)
            }
            XCTAssertEqual(calls, 1)
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        }
    }

    @MainActor
    func testNativeStartupFailureCanOnlyMoveForwardToABridgeThenRelay() async throws {
        let f = LANFixture()
        var attempts: [LANControlTarget] = []
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { target, request, attempt, pairing, _ in
            XCTAssertNil(f.gate.currentAttemptId)
            XCTAssertTrue(target.wan)
            XCTAssertFalse(pairing)
            XCTAssertEqual(target.bridgeOnly, !attempts.isEmpty)
            XCTAssertEqual(target.forceRelay, attempts.count >= 2)
            attempts.append(.init(host: target.host, request: request, attempt: attempt))
            if !target.bridgeOnly {
                return try AppleLANLaunch(data: Data("""
                    {"address":"192.0.2.5","rtsp_url":"rtspenc://192.0.2.5:48010",
                     "native":true,"wan":true,"native_base":47989,
                     "aes_key_hex":"0123456789abcdef0123456789abcdef","aes_iv_u32":1}
                    """.utf8), wan: true, allowNative: true)
            }
            return try f.wanLaunch(local: 47000 + attempts.count, relay: target.forceRelay,
                                   backup: !target.forceRelay)
        }
        try await playback.connect(to: recoveryHost, pairing: false, wan: true)
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertTrue(playback.isNativeAddress)
        for index in 1...2 {
            let changed = expectation(description: "route change after native startup")
            let listener = playback.$phase.dropFirst().first(where: { $0 == .waitingForFrame }).sink { _ in
                changed.fulfill()
            }
            let (token, callbacks) = try f.connection()
            callbacks.onConnectionTerminated(token, ECONNRESET, true)
            await fulfillment(of: [changed], timeout: 2)
            listener.cancel()
            XCTAssertFalse(playback.isNativeAddress)
            XCTAssertEqual(playback.isRelay, index == 2)
        }
        XCTAssertEqual(Set(attempts.map(\.request)).count, 1)
        XCTAssertEqual(Set(attempts.map(\.attempt)).count, 3)
        try f.submit(3)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertTrue(playback.diagnosticReport.contains("bridgeRetry"))
        XCTAssertTrue(playback.diagnosticReport.contains("relayRetry"))
        XCTAssertFalse(playback.diagnosticReport.contains("192.0.2.5"))
        playback.stop()
        await awaitPhase(.idle, on: playback)
    }

    @MainActor
    func testWANLossUsesFreshRelayOnceBeforeFrameAndKeepsRelayDuringRecovery() async throws {
        for beforeFrame in [true, false] {
            let f = LANFixture()
            var attempts: [LANControlTarget] = []
            let playback = AppleLANPlayback(player: f.player, clock: f.clock) {
                target, request, attempt, pairing, _ in
                XCTAssertNil(f.gate.currentAttemptId)
                XCTAssertTrue(target.wan)
                XCTAssertFalse(pairing)
                XCTAssertEqual(target.forceRelay, !attempts.isEmpty)
                attempts.append(LANControlTarget(host: target.host, request: request, attempt: attempt))
                return try f.wanLaunch(local: 47000 + attempts.count, relay: target.forceRelay,
                                       backup: !target.forceRelay)
            }
            try await playback.connect(to: recoveryHost, pairing: false, wan: true)
            await awaitPhase(.waitingForFrame, on: playback)
            if !beforeFrame {
                try f.submit(1)
                f.presenter.triggerPresent()
                await awaitPhase(.playing, on: playback)
            }
            let switched = expectation(description: "New relay after old player teardown")
            let listener = playback.$isRelay.first(where: { $0 }).sink { _ in switched.fulfill() }
            let (token, callbacks) = try f.connection()
            callbacks.onConnectionTerminated(token, ECONNRESET, true)
            await fulfillment(of: [switched], timeout: 3)
            listener.cancel()
            await awaitPhase(.waitingForFrame, on: playback)
            XCTAssertFalse(playback.desktopReady)
            XCTAssertEqual(playback.recovery?.remainingSeconds, beforeFrame ? nil : 65)
            XCTAssertEqual(attempts.count, 2)
            let last = try XCTUnwrap(attempts.last)
            var raw = FlClientSessionSnapshot()
            XCTAssertEqual(fl_client_session_snapshot(last.request, last.attempt, &raw), 1)
            XCTAssertEqual(AppleSessionSnapshot(raw: raw).link?.path, .personalTurn)
            try f.submit(2)
            f.presenter.triggerPresent()
            await awaitPhase(.playing, on: playback)
            XCTAssertEqual(playback.recoveredConnections, beforeFrame ? 0 : 1)
            let (nextToken, nextCallbacks) = try f.connection()
            nextCallbacks.onConnectionTerminated(nextToken, ECONNRESET, true)
            await awaitPhase(.recovering, on: playback)
            f.clock.advance(ms: 1500)
            playback.updateRecovery()
            await awaitPhase(.waitingForFrame, on: playback)
            XCTAssertTrue(playback.isRelay)
            XCTAssertEqual(attempts.count, 3)
            playback.stop()
            await awaitPhase(.idle, on: playback)
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        }
    }

    @MainActor
    func testWANPlaybackBindsControlsAndRetryToThePairedHostAndDirectTunnel() async throws {
        try await exerciseWANPlayback(host: recoveryHost, justPaired: false)
    }

    @MainActor
    func testWANOnlyHostWaitsForRegistrationOnInitialLaunchButNotRecovery() async throws {
        let host = AppleDiscoveredHost(id: recoveryHost.id, name: recoveryHost.name, address: "", port: recoveryHost.port)
        try await exerciseWANPlayback(host: host, justPaired: true)
    }

    @MainActor
    private func exerciseWANPlayback(host: AppleDiscoveredHost, justPaired: Bool) async throws {
        let f = LANFixture()
        var attempts: [LANControlTarget] = []
        var heartbeat: LANControlTarget?
        let controls = AppleLANDesktopControls { action, target in
            switch action {
            case .heartbeat:
                heartbeat = target
                return .heartbeat
            case .query: return .on
            default: return .legacy
            }
        }
        let playback = AppleLANPlayback(player: f.player, clock: f.clock, controls: controls) {
            target, request, attempt, pairing, _ in
            XCTAssertTrue(target.wan)
            XCTAssertFalse(pairing)
            XCTAssertEqual(target.host, host)
            XCTAssertEqual(target.justPaired, justPaired && attempts.isEmpty)
            attempts.append(LANControlTarget(host: target.host, request: request, attempt: attempt))
            return try f.wanLaunch(local: 47000 + attempts.count)
        }
        if host.isWANOnly {
            do {
                try await playback.connect(to: host, pairing: false)
                XCTFail("The missing LAN address cannot be used as a destination")
            } catch LANFailure.invalid {}
            XCTAssertTrue(attempts.isEmpty)
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        }
        try await playback.connect(to: host, pairing: false, wan: true, justPaired: justPaired) {
            XCTFail("A WAN presentation must never update the saved LAN address")
        }
        defer { playback.stop() }
        for frame: Int32 in 1...2 {
            await awaitPhase(.waitingForFrame, on: playback)
            XCTAssertTrue(playback.isWAN)
            XCTAssertNil(playback.confirmationCode)
            try f.submit(frame)
            f.presenter.triggerPresent()
            await awaitPhase(.playing, on: playback)
            await awaitDesktopControls(controls)
            let target = try XCTUnwrap(attempts.last)
            XCTAssertEqual(heartbeat, target)
            var raw = FlClientSessionSnapshot()
            XCTAssertEqual(fl_client_session_snapshot(target.request, target.attempt, &raw), 1)
            XCTAssertEqual(AppleSessionSnapshot(raw: raw).link, AppleSessionLink(path: .iceDirect, carrier: .quicV2))
            if frame == 1 {
                let (token, callbacks) = try f.connection()
                callbacks.onConnectionTerminated(token, ECONNRESET, true)
                await awaitPhase(.recovering, on: playback)
                XCTAssertTrue(playback.isWAN)
                XCTAssertEqual(playback.recovery?.remainingSeconds, 65)
                f.clock.advance(ms: 750)
                playback.updateRecovery()
            }
        }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertEqual(attempts.first?.request, attempts.last?.request)
        XCTAssertNotEqual(attempts.first?.attempt, attempts.last?.attempt)
        XCTAssertEqual(playback.recoveredConnections, 1)
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertFalse(playback.isWAN)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testWANRejectsPairingReplayAndLANFallback() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { target, _, _, pairing, _ in
            XCTAssertTrue(target.wan)
            XCTAssertFalse(pairing)
            return try f.launch()
        }
        XCTAssertThrowsError(try playback.start(f.wanLaunch(local: 47000)))
        do {
            try await playback.connect(to: recoveryHost, pairing: true, wan: true)
            XCTFail("WAN must not initiate pairing")
        } catch LANFailure.invalid {}
        do {
            try await playback.connect(to: recoveryHost, pairing: false, wan: true)
            XCTFail("WAN must not open a LAN link")
        } catch LANFailure.protocolError {}
        XCTAssertEqual(playback.phase, .idle)
        XCTAssertFalse(playback.isWAN)
        XCTAssertNil(f.gate.currentAttemptId)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANRetriesOnlyAfterTeardownWithNewGenerationAndSavedIdentity() async throws {
        let f = LANFixture()
        let settings = AppleLANStreamSettings(quality: .balanced, playLocalAudio: false)
        var requests: [Int64] = []
        var generations: [Int64] = []
        var presentations = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { target, request, attempt, pairing, _ in
            XCTAssertEqual(target.host, self.recoveryHost)
            XCTAssertEqual(target.settings, settings)
            XCTAssertEqual(pairing, requests.isEmpty)
            XCTAssertNil(f.gate.currentAttemptId)
            requests.append(request)
            generations.append(attempt)
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: true, settings: settings) { presentations += 1 }
        defer { playback.stop() }
        f.player.setAudioMuted(true)
        try await interruptLAN(playback, fixture: f)
        let (oldToken, oldCallbacks) = try f.connection()
        XCTAssertEqual(playback.recovery?.remainingSeconds, 15)
        XCTAssertEqual(playback.recovery?.attempt, 1)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .player)
        f.clock.advance(ms: 749)
        playback.updateRecovery()
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(playback.recovery?.stage, .waiting)
        f.clock.advance(ms: 1)
        playback.updateRecovery()
        playback.updateRecovery()
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(playback.recovery?.stage, .waitingForFrame)
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(Set(requests).count, 1)
        XCTAssertEqual(Set(generations).count, 2)
        XCTAssertEqual(generations, generations.sorted())
        XCTAssertNotEqual(try f.connection().0, oldToken)
        oldCallbacks.onConnectionTerminated(oldToken, ECONNRESET, true)
        try f.submit(2)
        XCTAssertEqual(playback.recoveredConnections, 0)
        XCTAssertFalse(playback.desktopReady)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertTrue(playback.desktopReady)
        XCTAssertTrue(f.player.inputController.isInputEnabled)
        XCTAssertNil(playback.recovery)
        XCTAssertNil(playback.lastFailure)
        XCTAssertTrue(f.player.isAudioMuted)
        XCTAssertEqual(playback.recoveredConnections, 1)
        XCTAssertEqual(presentations, 1)
        // A brief return of video cannot reset the original deadline or retry count.
        f.clock.advance(ms: 250)
        let (token, callbacks) = try f.connection()
        callbacks.onConnectionTerminated(token, ECONNRESET, true)
        await awaitPhase(.recovering, on: playback)
        XCTAssertEqual(playback.recovery?.remainingSeconds, 14)
        XCTAssertEqual(playback.recovery?.attempt, 2)
        playback.stop()
        XCTAssertEqual(playback.phase, .idle)
        XCTAssertNil(playback.lastFailure)
        XCTAssertNil(playback.recoveryError)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANRetryTransientThenRevokedDoesNotAskToPairAgain() async throws {
        let f = LANFixture()
        var attempts = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, pairing, _ in
            XCTAssertFalse(pairing)
            attempts += 1
            if attempts == 2 { throw LANFailure.network }
            if attempts == 3 { throw LANFailure.revoked }
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        try await interruptLAN(playback, fixture: f)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await awaitRetry(2, on: playback)
        f.clock.advance(ms: 1499)
        playback.updateRecovery()
        XCTAssertEqual(playback.recovery?.stage, .waiting)
        f.clock.advance(ms: 1)
        playback.updateRecovery()
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(attempts, 3)
        XCTAssertNil(playback.recovery)
        XCTAssertEqual(playback.recoveryError, LANFailure.revoked.errorDescription)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANRecoveryBudgetIncludesTimeInBackground() async throws {
        let f = LANFixture()
        var calls = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
            calls += 1
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        try await interruptLAN(playback, fixture: f)
        playback.enterBackground()
        f.clock.advance(ms: 1000)
        playback.updateRecovery()
        XCTAssertEqual(playback.recovery?.stage, .waiting)
        f.clock.advance(ms: 14_000)
        playback.enterForeground()
        XCTAssertEqual(playback.phase, .idle)
        XCTAssertEqual(calls, 1)
        XCTAssertNotNil(playback.recoveryError)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANExitDuringRetryWaitsForWorkerAndDropsLateLaunch() async throws {
        let f = LANFixture()
        let started = expectation(description: "Retry in progress")
        var pending: CheckedContinuation<Void, Never>?
        var calls = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
            calls += 1
            if calls > 1 {
                await withCheckedContinuation { continuation in
                    pending = continuation
                    started.fulfill()
                }
                XCTAssertTrue(Task.isCancelled)
            }
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        try await interruptLAN(playback, fixture: f)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await fulfillment(of: [started], timeout: 2)
        playback.stop()
        playback.stop()
        XCTAssertEqual(playback.phase, .stopping)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .player)
        pending?.resume()
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(calls, 2)
        XCTAssertNil(f.gate.currentAttemptId)
        XCTAssertNil(playback.recoveryError)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANRetryPreparationTimesOutWhileWaitingForNetwork() async throws {
        let f = LANFixture()
        let started = expectation(description: "Retry waiting for the host")
        var calls = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
            calls += 1
            if calls == 2 {
                started.fulfill()
                try await Task.sleep(nanoseconds: 60_000_000_000)
                XCTFail("Deadline must interrupt preparation")
            }
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        try await interruptLAN(playback, fixture: f)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(playback.recovery?.stage, .preparing)
        f.clock.advance(ms: 14_250)
        playback.updateRecovery()
        await awaitPhase(.idle, on: playback)
        XCTAssertNotNil(playback.recoveryError)
        XCTAssertNil(f.gate.currentAttemptId)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANBackgroundDuringHandshakeWaitsForFreshForegroundAttempt() async throws {
        let f = LANFixture()
        let started = expectation(description: "Retry interrupted by backgrounding")
        var calls = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
            calls += 1
            if calls == 2 {
                started.fulfill()
                try await Task.sleep(nanoseconds: 60_000_000_000)
                XCTFail("Backgrounding must cancel preparation")
            }
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        try await interruptLAN(playback, fixture: f)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await fulfillment(of: [started], timeout: 2)
        playback.enterBackground()
        await awaitRetry(2, on: playback)
        f.clock.advance(ms: 3_250)
        playback.updateRecovery()
        XCTAssertEqual(playback.recovery?.stage, .waiting)
        XCTAssertEqual(calls, 2)
        playback.enterForeground()
        await awaitPhase(.waitingForFrame, on: playback)
        XCTAssertEqual(playback.recovery?.remainingSeconds, 11)
        XCTAssertEqual(calls, 3)
        try f.submit(2)
        f.presenter.triggerPresent()
        await awaitPhase(.playing, on: playback)
        XCTAssertTrue(playback.desktopReady)
        playback.stop()
        await awaitPhase(.idle, on: playback)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANRetryFirstFrameSharesOriginalDeadline() async throws {
        let f = LANFixture()
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in try f.launch() }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        try await interruptLAN(playback, fixture: f)
        f.clock.advance(ms: 750)
        playback.updateRecovery()
        await awaitPhase(.waitingForFrame, on: playback)
        try f.submit(2)
        f.clock.advance(ms: 14_250)
        playback.updateRecovery()
        await awaitPhase(.idle, on: playback)
        XCTAssertNotNil(playback.recoveryError)
        XCTAssertEqual(playback.recoveredConnections, 0)
        XCTAssertNil(f.gate.currentAttemptId)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    @MainActor
    func testLANInitialVideoNeverPresentedDoesNotReconnect() async throws {
        let f = LANFixture()
        var calls = 0
        let playback = AppleLANPlayback(player: f.player, clock: f.clock) { _, _, _, _, _ in
            calls += 1
            return try f.launch()
        }
        try await playback.connect(to: recoveryHost, pairing: false)
        defer { playback.stop() }
        await awaitPhase(.waitingForFrame, on: playback)
        let (token, callbacks) = try f.connection()
        callbacks.onConnectionTerminated(token, ECONNRESET, true)
        await awaitPhase(.idle, on: playback)
        XCTAssertNil(playback.recovery)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    // MARK: - AppleStreamPlayer <-> Rust lifecycle::Session adapter tests

    func testPlayerAdapterCommitsRouteOnlyOnFirstFramePresented() throws {
        let clock = FakeClock(startMs: 100)
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        presenter.autoPresent = false
        let player = AppleStreamPlayer(
            backend: backend,
            decoder: decoder,
            presenter: presenter,
            audioRenderer: AVAudioEngineAudioRenderer(enableHardwareOutput: false),
            clock: clock,
            sessionGate: ProcessStreamingSessionGate()
        )
        let adapter = ApplePlayerSessionAdapter(player: player, clock: clock)
        let session = try AppleClientSession(host: "192.168.1.42")
        defer { session.releaseSeat() }

        guard case let .prepared(attempt) = session.prepare(previousAttempt: 0, mode: .connect, nowMs: clock.nowMs) else {
            return XCTFail("expected prepare")
        }

        let connectedExp = expectation(description: "rust connected")
        let enqueuedExp = expectation(description: "frame enqueued")
        let committedExp = expectation(description: "rust route committed")
        let finishedExp = expectation(description: "rust attempt finished")
        let finalAction = LockedBox<AppleSessionAction?>(nil)

        adapter.setPlayerEventObserver { event in
            if case .firstFrameEnqueued = event {
                enqueuedExp.fulfill()
            }
        }
        adapter.setUpdateHandler { update in
            switch update {
            case .playerConnected:
                connectedExp.fulfill()
            case .routeCommitted:
                committedExp.fulfill()
            case let .attemptFinished(_, action, _, _):
                finalAction.withLock { $0 = action }
                finishedExp.fulfill()
            default:
                break
            }
        }

        _ = try adapter.startPlayback(
            session: session,
            attempt: attempt,
            route: .publicAddress,
            selectedPath: "public",
            nowMs: clock.nowMs
        ) { token in
            self.makeParams(attemptId: token)
        }
        wait(for: [connectedExp], timeout: 2.0)

        let waitingSnap = try XCTUnwrap(session.snapshot(attempt: attempt))
        XCTAssertEqual(waitingSnap.phase, .waitingForFrame)
        XCTAssertEqual(waitingSnap.link, AppleSessionLink(path: .publicAddress, carrier: .native))

        decoder.submitHandler = { _, cb in
            clock.advance(ms: 20)
            cb?.onFrameDecoded(Self.makeDecodedFrame())
            return .ok
        }

        backend.lock.lock()
        let tok = backend.lastToken
        let cb = backend.lastCallbacks
        backend.lock.unlock()

        _ = cb?.onSubmitDecodeUnit(tok, EncodedVideoUnit(frameNumber: 1, isKeyFrame: true, presentationTimeMs: 0, annexBData: Data([0x00])))
        wait(for: [enqueuedExp], timeout: 2.0)

        // Decoded and enqueued ONLY: Rust MUST stay in .waitingForFrame (never commit early!).
        XCTAssertEqual(session.snapshot(attempt: attempt)?.phase, .waitingForFrame)

        // On-screen presentation commits the route in Rust.
        clock.advance(ms: 10)
        presenter.triggerPresent()
        wait(for: [committedExp], timeout: 2.0)
        XCTAssertEqual(session.snapshot(attempt: attempt)?.phase, .playing)

        // Background suspend + foreground resume must NOT double-commit or alter phase.
        player.handleDidEnterBackground()
        player.handleWillEnterForeground()
        XCTAssertEqual(session.snapshot(attempt: attempt)?.phase, .playing)

        adapter.stopActivePlaybackAndWait()
        wait(for: [finishedExp], timeout: 2.0)
        XCTAssertEqual(finalAction.withLock { $0 }, .stop)
        let doneSnap = try XCTUnwrap(session.snapshot(attempt: attempt))
        XCTAssertEqual(doneSnap.phase, .finished)
        XCTAssertNil(doneSnap.failure)
    }

    func testPlayerAdapterLocalDecodeFailureSuppressesNetworkFallback() throws {
        let clock = FakeClock(startMs: 50)
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let player = AppleStreamPlayer(
            backend: backend,
            decoder: decoder,
            presenter: MockPresenter(),
            audioRenderer: AVAudioEngineAudioRenderer(enableHardwareOutput: false),
            clock: clock,
            sessionGate: ProcessStreamingSessionGate()
        )
        let adapter = ApplePlayerSessionAdapter(player: player, clock: clock)
        let session = try AppleClientSession(host: "203.0.113.10")
        defer { session.releaseSeat() }

        guard case let .prepared(attempt) = session.prepare(previousAttempt: 0, mode: .connect, nowMs: clock.nowMs) else {
            return XCTFail("expected prepare")
        }

        let connectedExp = expectation(description: "connected")
        let finishedExp = expectation(description: "finished")
        let observed = LockedBox<(event: AppleSessionPlayerEvent?, finalAction: AppleSessionAction?)>((nil, nil))

        adapter.setUpdateHandler { update in
            switch update {
            case .playerConnected:
                connectedExp.fulfill()
            case let .playerFailureRecorded(_, event, _, _, _):
                observed.withLock { $0.event = event }
            case let .attemptFinished(_, action, _, _):
                observed.withLock { $0.finalAction = action }
                finishedExp.fulfill()
            default:
                break
            }
        }

        decoder.submitHandler = { _, cb in
            cb?.onDecodeFailure(true, -12909, "mock VideoToolbox failure")
            return .needIDR
        }

        _ = try adapter.startPlayback(
            session: session,
            attempt: attempt,
            route: .publicAddress,
            selectedPath: "public",
            relayAvailable: true,
            nowMs: clock.nowMs
        ) { token in
            self.makeParams(attemptId: token, address: "203.0.113.10")
        }
        wait(for: [connectedExp], timeout: 2.0)

        backend.lock.lock()
        let tok = backend.lastToken
        let cb = backend.lastCallbacks
        backend.lock.unlock()

        _ = cb?.onSubmitDecodeUnit(tok, EncodedVideoUnit(frameNumber: 1, isKeyFrame: true, presentationTimeMs: 0, annexBData: Data([0x01])))
        wait(for: [finishedExp], timeout: 2.0)
        player.waitUntilStopped()

        let result = observed.withLock { $0 }
        XCTAssertEqual(result.event, .playerError)
        XCTAssertEqual(result.finalAction, .stop, "Local decode failure must NEVER trigger bridge/relay fallback")

        let snap = try XCTUnwrap(session.snapshot(attempt: attempt))
        XCTAssertEqual(snap.phase, .finished)
        XCTAssertEqual(snap.failure, .player)
        XCTAssertTrue(snap.canRetry)
    }

    func testPlayerAdapterFallbackChainAndPostFrameRecoveryBudget() throws {
        let clock = FakeClock(startMs: 0)
        let backend = MockStreamingBackend()
        let decoder = MockDecoder()
        let presenter = MockPresenter()
        let player = AppleStreamPlayer(
            backend: backend,
            decoder: decoder,
            presenter: presenter,
            audioRenderer: AVAudioEngineAudioRenderer(enableHardwareOutput: false),
            clock: clock,
            sessionGate: ProcessStreamingSessionGate()
        )
        let adapter = ApplePlayerSessionAdapter(player: player, clock: clock)
        let session = try AppleClientSession(host: "203.0.113.10")
        defer { session.releaseSeat() }

        // Attempt 1: Public direct fails with NO_VIDEO_TRAFFIC before first frame -> TRY_BRIDGE after stop.
        guard case let .prepared(a1) = session.prepare(previousAttempt: 0, mode: .connect, nowMs: clock.nowMs) else {
            return XCTFail("expected a1")
        }

        let connected1 = expectation(description: "a1 connected")
        let finished1 = expectation(description: "a1 finished")
        let queried1 = expectation(description: "a1 capability query")
        typealias Reply = @Sendable (Data?) -> Void
        let pending1 = LockedBox<Reply?>(nil)
        let action1 = LockedBox<AppleSessionAction?>(nil)
        adapter.setUpdateHandler { update in
            switch update {
            case .playerConnected: connected1.fulfill()
            case let .attemptFinished(_, action, _, _):
                action1.withLock { $0 = action }
                finished1.fulfill()
            default: break
            }
        }

        let player1 = try adapter.startPlayback(
            session: session,
            attempt: a1,
            route: .publicAddress,
            selectedPath: "public",
            relayAvailable: false,
            nowMs: clock.nowMs,
            capabilityQuery: { command, reply in
                XCTAssertEqual(command, Data("FLASHLINK_CAPABILITIES/1 query\n".utf8))
                pending1.withLock { $0 = reply }
                queried1.fulfill()
            }
        ) { self.makeParams(attemptId: $0, address: "203.0.113.10") }
        wait(for: [connected1, queried1], timeout: 2.0)

        clock.advance(ms: 20)
        backend.lock.lock()
        let tok1 = backend.lastToken
        let cb1 = backend.lastCallbacks
        backend.lock.unlock()
        cb1?.onConnectionTerminated(tok1, FL_ML_ERROR_NO_VIDEO_TRAFFIC, false)
        wait(for: [finished1], timeout: 2.0)
        player.waitUntilStopped()
        XCTAssertEqual(action1.withLock { $0 }, .tryBridge)
        XCTAssertEqual(session.snapshot(attempt: a1)?.phase, .switching(.bridge))

        // Attempt 2: Bridge ICE plays first frame, then loses control stream -> 65s recovery window.
        clock.set(ms: 100)
        guard case let .prepared(a2) = session.prepare(previousAttempt: a1, mode: .retryDue, nowMs: clock.nowMs) else {
            return XCTFail("expected a2")
        }
        XCTAssertFalse(session.authorizing(attempt: a2), "Fallback attempt must never re-enter authorization")

        let connected2 = expectation(description: "a2 connected")
        let pending2 = LockedBox<Reply?>(nil)
        let queried2 = DispatchSemaphore(value: 0)
        let committed2 = expectation(description: "a2 committed")
        let finished2 = expectation(description: "a2 finished")
        let action2 = LockedBox<AppleSessionAction?>(nil)
        adapter.setUpdateHandler { update in
            switch update {
            case .playerConnected: connected2.fulfill()
            case .routeCommitted: committed2.fulfill()
            case let .attemptFinished(_, action, _, _):
                action2.withLock { $0 = action }
                finished2.fulfill()
            default: break
            }
        }
        decoder.submitHandler = { _, cb in
            cb?.onFrameDecoded(Self.makeDecodedFrame())
            return .ok
        }

        let player2 = try adapter.startPlayback(
            session: session,
            attempt: a2,
            route: .bridge,
            selectedPath: "ice_direct",
            relayAvailable: true,
            immediateRelay: true,
            nowMs: clock.nowMs,
            capabilityQuery: { _, reply in
                pending2.withLock { $0 = reply }
                queried2.signal()
            }
        ) { self.makeParams(attemptId: $0, address: "127.0.0.1") }
        wait(for: [connected2], timeout: 2.0)
        func nextReply() throws -> Reply {
            XCTAssertEqual(queried2.wait(timeout: .now() + 2), .success)
            return try XCTUnwrap(pending2.withLock { $0 })
        }
        let initial = try nextReply()

        // Late stale callbacks from attempt 1 must never disturb attempt 2 or Rust state.
        cb1?.onConnectionTerminated(tok1, FL_ML_ERROR_NO_VIDEO_TRAFFIC, true)
        let available = Data("CAPABILITIES/1 windows host,client available none\n".utf8)
        let stale = try XCTUnwrap(pending1.withLock { $0 })
        stale(available)
        XCTAssertFalse(adapter.refreshCapabilities(for: player1))
        XCTAssertEqual(adapter.capabilities(for: player2), .unknown)
        XCTAssertEqual(session.snapshot(attempt: a2)?.phase, .waitingForFrame)

        backend.lock.lock()
        let tok2 = backend.lastToken
        let cb2 = backend.lastCallbacks
        backend.lock.unlock()

        _ = cb2?.onSubmitDecodeUnit(tok2, EncodedVideoUnit(frameNumber: 1, isKeyFrame: true, presentationTimeMs: 0, annexBData: Data([0x00])))
        wait(for: [committed2], timeout: 2.0)
        XCTAssertEqual(session.snapshot(attempt: a2)?.phase, .playing)
        XCTAssertEqual(session.snapshot(attempt: a2)?.link, AppleSessionLink(path: .iceDirect, carrier: .quicV2))

        // An unanswered capability query cannot hold up the first frame. A newer
        // panel refresh takes precedence over the original same-attempt reply.
        XCTAssertTrue(adapter.refreshCapabilities(for: player2))
        let refreshed = try nextReply()
        initial(Data("CAPABILITIES/1 macos host unsupported unsupported\n".utf8))
        XCTAssertEqual(adapter.capabilities(for: player2), .unknown)
        refreshed(available)
        XCTAssertEqual(adapter.capabilities(for: player2).privacy, .available)
        XCTAssertTrue(adapter.refreshCapabilities(for: player2))
        let revoked = try nextReply()
        adapter.invalidateCapabilities(for: player2)
        revoked(available)
        XCTAssertEqual(adapter.capabilities(for: player2), .unknown)
        XCTAssertFalse(adapter.refreshCapabilities(for: player2))

        // Control stream lost at t = 1_000 ms -> 65_000 ms bridge recovery deadline = 66_000 ms.
        clock.set(ms: 1_000)
        cb2?.onConnectionTerminated(tok2, ECONNRESET, true)
        wait(for: [finished2], timeout: 2.0)
        player.waitUntilStopped()

        XCTAssertEqual(action2.withLock { $0 }, .recover(deadlineMs: 66_000))
        let backoffSnap = try XCTUnwrap(session.snapshot(attempt: a2))
        XCTAssertEqual(backoffSnap.phase, .backoff)
        XCTAssertEqual(backoffSnap.deadlineMs, 66_000)
        XCTAssertEqual(backoffSnap.retryDelayMs(at: 1_000), 0)
        XCTAssertNil(backoffSnap.link)

        // Attempt 3: Recovery expires inside player before first frame arrives -> stops player and finishes expired.
        guard case let .prepared(a3) = session.prepare(previousAttempt: a2, mode: .retryDue, nowMs: 1_000) else {
            return XCTFail("expected a3")
        }
        let connected3 = expectation(description: "a3 connected")
        let expired3 = expectation(description: "a3 expired in player")
        let finished3 = expectation(description: "a3 finished")
        let action3 = LockedBox<AppleSessionAction?>(nil)
        adapter.setUpdateHandler { update in
            switch update {
            case .playerConnected: connected3.fulfill()
            case .recoveryExpiredInPlayer: expired3.fulfill()
            case let .attemptFinished(_, action, _, _):
                action3.withLock { $0 = action }
                finished3.fulfill()
            default: break
            }
        }
        _ = try adapter.startPlayback(
            session: session,
            attempt: a3,
            route: .bridge,
            selectedPath: "personal_turn",
            nowMs: 1_000
        ) { self.makeParams(attemptId: $0, address: "127.0.0.1") }
        wait(for: [connected3], timeout: 2.0)

        clock.set(ms: 66_000)
        XCTAssertEqual(adapter.notifyPlayerRecoveryTimeout(nowMs: 66_000), .expired)
        wait(for: [expired3, finished3], timeout: 2.0)
        player.waitUntilStopped()
        XCTAssertEqual(action3.withLock { $0 }, .expired)
        XCTAssertEqual(session.snapshot(attempt: a3)?.failure, .expired)
    }

    func testFailureClassificationMatchesWindowsAndAndroidRules() {
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .remoteGracefulTermination, message: "")),
            .userClosed
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .firstFrameDecodeFailed(osStatus: -12909), message: "")),
            .playerError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .localDecodeFailed(osStatus: -12911), message: "")),
            .playerError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .connectionFailed(stage: "RTSP", errorCode: ECONNREFUSED, isTransportError: true), message: "")),
            .networkError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .connectionFailed(stage: "RTSP", errorCode: 401, isTransportError: false), message: "")),
            .playerError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .noVideoTraffic(errorCode: FL_ML_ERROR_NO_VIDEO_TRAFFIC), message: "")),
            .networkError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .noCompleteVideoFrame(errorCode: FL_ML_ERROR_NO_VIDEO_FRAME), message: "")),
            .networkError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .streamInterrupted(errorCode: ECONNRESET, controlStreamLost: true), message: "")),
            .networkError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .streamInterrupted(errorCode: -1, controlStreamLost: true), message: "")),
            .networkError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .streamInterrupted(errorCode: ENOMEM, controlStreamLost: true), message: "")),
            .playerError
        )
        XCTAssertEqual(
            ApplePlayerSessionAdapter.classifyFailure(PlayerFailure(category: .streamInterrupted(errorCode: FL_ML_ERROR_UNEXPECTED_EARLY_TERM, controlStreamLost: false), message: "")),
            .playerError
        )
    }

    func testLANConnectionStartedAtRecoveryDeadlineStopsOnlyTheExpiredPlayer() throws {
        let f = LANFixture()
        let launch = try f.launch()
        let session = try AppleClientSession(host: launch.address)
        let adapter = ApplePlayerSessionAdapter(player: f.player, clock: f.clock)
        defer {
            adapter.stopActivePlaybackAndWait()
            session.releaseSeat()
        }
        guard case let .prepared(first) = session.prepare(mode: .connect, nowMs: f.clock.nowMs) else {
            return XCTFail("expected initial LAN attempt")
        }
        let connected = expectation(description: "initial player connected")
        let presented = expectation(description: "initial frame presented")
        let lost = expectation(description: "network loss entered backoff")
        adapter.setUpdateHandler { update in
            switch update {
            case .playerConnected: connected.fulfill()
            case .routeCommitted: presented.fulfill()
            case let .attemptFinished(_, _, _, snapshot):
                XCTAssertEqual(snapshot?.phase, .backoff)
                lost.fulfill()
            default: break
            }
        }
        let oldPlayer = try adapter.startPlayback(session: session, attempt: first, route: .direct, selectedPath: "lan") {
            launch.parameters(attemptId: $0)
        }
        wait(for: [connected], timeout: 2)
        try f.submit(1)
        f.presenter.triggerPresent()
        wait(for: [presented], timeout: 2)
        let (firstToken, initial) = try f.connection()
        initial.onConnectionTerminated(firstToken, ECONNRESET, true)
        wait(for: [lost], timeout: 2)

        let backoff = try XCTUnwrap(session.snapshot(attempt: first))
        f.clock.set(ms: try XCTUnwrap(UInt64(exactly: backoff.retryAtMs)))
        guard case let .prepared(retry) = session.prepare(
            previousAttempt: first, mode: .retryDue, nowMs: f.clock.nowMs
        ) else { return XCTFail("expected scheduled retry") }

        // Deliver Connected manually, before the new timer fires, exactly at the deadline.
        let ready = expectation(description: "retry backend ready")
        let expired = expectation(description: "Connected expired the retry")
        let finished = expectation(description: "expired player stopped")
        f.backend.startHandler = { _, _, _ in
            ready.fulfill()
            return 0
        }
        adapter.setUpdateHandler { update in
            switch update {
            case .playerConnected, .routeCommitted: XCTFail("expired connection was accepted")
            case let .recoveryExpiredInPlayer(attempt, snapshot):
                XCTAssertEqual(attempt, retry)
                XCTAssertEqual(snapshot?.phase, .stopping)
                expired.fulfill()
            case let .attemptFinished(attempt, action, _, snapshot):
                XCTAssertEqual(attempt, retry)
                XCTAssertEqual(action, .expired)
                XCTAssertEqual(snapshot?.phase, .finished)
                XCTAssertEqual(snapshot?.failure, .expired)
                finished.fulfill()
            default: break
            }
        }
        let player = try adapter.startPlayback(session: session, attempt: retry, route: .direct, selectedPath: "lan") {
            self.makeParams(attemptId: $0, address: launch.address)
        }
        wait(for: [ready], timeout: 2)
        f.clock.set(ms: try XCTUnwrap(UInt64(exactly: backoff.deadlineMs)))
        XCTAssertEqual(adapter.notifyPlayerRecoveryTimeout(for: oldPlayer), .ignored)
        XCTAssertEqual(adapter.boundAttempt?.playerAttemptId, player)
        XCTAssertEqual(session.snapshot(attempt: retry)?.phase, .starting)
        let (retryToken, callbacks) = try f.connection()
        callbacks.onConnectionStarted(retryToken)
        wait(for: [expired, finished], timeout: 2, enforceOrder: true)
        XCTAssertNil(adapter.boundAttempt)
        XCTAssertEqual(adapter.notifyPlayerRecoveryTimeout(for: player), .ignored)
        XCTAssertEqual(f.backend.lock.withLock { f.backend.stopCalls }, 2)
    }
}
