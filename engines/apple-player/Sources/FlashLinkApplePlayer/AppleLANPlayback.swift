// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Owns the local Rust seat from connection preparation through player teardown. No credentials
/// are cached for retry: /launch or /resume must supply a fresh session.
@MainActor
public final class AppleLANPlayback: ObservableObject {
    public enum Phase: Equatable {
        case idle, connecting, waitingForFrame, playing, suspended, resuming, recovering, stopping
    }

    @Published public private(set) var phase = Phase.idle
    @Published public private(set) var isWAN = false
    @Published public private(set) var isRelay = false
    @Published public private(set) var isFixed = false
    @Published public private(set) var isNativeAddress = false
    @Published public private(set) var connectingOverWAN = false
    @Published public private(set) var lastTimeline: PlayerTimelineSnapshot?
    @Published public private(set) var lastReport: String?
    @Published public private(set) var lastHostID: String?

    /// An explicit retry must request a fresh paired launch on the same
    /// LAN/WAN route. Never replay the original session or its pairing.
    public private(set) var h264Retry: (host: AppleDiscoveredHost, wan: Bool)?

    public func clearDiagnostics(for id: String) {
        guard phase == .idle, preparingRequest == nil, lookup == nil else { return }
        if let diagnosticsDefaults { AppleConnectionDiagnostics.clear(id, defaults: diagnosticsDefaults) }
        if lastHostID == id {
            lastHostID = nil
            h264Retry = nil
            lastReport = nil
            lastTimeline = nil
            lastRelease = nil
        }
    }
    @Published public private(set) var lastFailure: PlayerFailureCategory?
    @Published public private(set) var timedOut = false
    @Published public private(set) var controlExitWarning: String?
    @Published public private(set) var lastRelease: PlayerResourceDiagnostics?
    @Published public private(set) var confirmationCode: String?
    @Published public private(set) var pairingSaved = false
    @Published public private(set) var recovery: AppleLANRecoveryProgress?
    @Published public private(set) var recoveryError: String?
    @Published public private(set) var recoveredConnections = 0

    /// The core may already be connected during startup. The LAN view must
    /// keep all controls gated until the new desktop has been presented.
    public var desktopReady: Bool { phase == .playing && recovery == nil }

    /// The first-frame callback can use this hint to persist a verified move.
    /// Discovery replies and WAN endpoints alone are never sufficient.
    public var verifiedLANHost: AppleDiscoveredHost? {
        desktopReady && !isWAN ? target?.host : nil
    }

    public var diagnosticReport: String {
        guard let connectionLog else { return streamReport.text }
        return connectionLog.record.text + "\n\n" + streamReport.text
    }

    private var streamReport: AppleStreamReport {
        let video = desktopControls.video
        return AppleStreamReport(
            wan: isWAN, relay: isRelay, recoveries: recoveredConnections,
            timeline: player.currentTimeline ?? lastTimeline, audio: player.audioDiagnostics,
            window: video.lastWindow, cuts: video.automaticCuts, rises: video.automaticRises,
            reversals: video.probeReversals, keyframeRequests: keyframeRequests,
            rebuildRequests: rebuildRequests,
            degradedHandoffs: degradedHandoffs, lastRecoveryMs: lastRecoveryMs,
            display: displayCapabilities, timing: displayTiming
        )
    }

    /// Read on the main actor during each launch, including automatic recovery.
    public internal(set) var displayCapabilities = AppleDisplayCapabilities()
    public internal(set) var displayTiming: AppleDisplayTiming?
    private let hardwareHEVC: Bool
    public let player: AppleStreamPlayer
    public let desktopControls: AppleLANDesktopControls
    public var onVideoPreferenceChange: (@MainActor (AppleVideoPreferences) -> Void)?
    public var onAudioPreferenceChange: (@MainActor (AppleAudioPreference) -> Void)?
    private let adapter: ApplePlayerSessionAdapter
    private let clock: MonotonicClock
    private var session: AppleClientSession?
    private var preparingRequest: Int64?
    private var lookup: Task<AppleDiscoveredHost?, Never>?
    private let locate: @Sendable (AppleDiscoveredHost) async -> AppleDiscoveredHost?
    private var preparation: Task<AppleLANLaunch, Error>?
    private var waitTask: Task<Void, Never>?
    private var connectionLog: AppleConnectionLog?
    private var diagnosticsDefaults: UserDefaults?
    private var covers: AppleDeviceCovers?
    private var coverTask: Task<Void, Never>?
    private var isInBackground = false
    private var isInactive = false
    private var pendingResumes = 0
    private var firstFrameHandler: (@MainActor () -> Void)?
    private let prepare: LANPrepare
    private var target: LANPlaybackTarget?
    private var generation: Int64 = 0
    private var recoveryPlan: LANRecoveryPlan?
    private var recoveryTimer: Task<Void, Never>?
    private var userStopped = false
    private let pathState: @MainActor (Int64, Int64) -> AppleWANPlaybackState
    private var healthTask: Task<Void, Never>?
    private var videoRecovery = AppleVideoRecovery()
    private var networkUnavailable = false
    public private(set) var keyframeRequests = 0
    public private(set) var rebuildRequests = 0
    private var degradedHandoffs = 0
    private var lastRecoveryMs: Int64?
    private var recoveryStartedMs: Int64?
    private var playingSinceMs: Int64?
    private var lastRefreshMs: Int64?
    private var nowMs: Int64 { Int64(clock.nowNanoseconds() / 1_000_000) }

    public convenience init(player: AppleStreamPlayer, clock: MonotonicClock = SystemMonotonicClock()) {
        let controls = AppleLANDesktopControls { action, target in
            try await AppleLANControlTransport.send(action, to: target)
        }
        self.init(player: player, clock: clock, controls: controls,
                  locate: { await AppleLANDiscovery.relocated($0) }) { target, request, generation, pairing, onCode in
            try await AppleLANConnector.prepare(
                host: target.host, requestID: request, attempt: generation, pairing: pairing,
                settings: target.settings, wan: target.wan, justPaired: target.justPaired,
                forceRelay: target.forceRelay, smart: target.smart,
                audio: target.compatibilityAudio ? nil : target.audio.map { AppleAudioSample.current($0) },
                bridgeOnly: target.bridgeOnly, onCode: onCode
            )
        }
        diagnosticsDefaults = .standard
        covers = .shared
    }

    init(player: AppleStreamPlayer, clock: MonotonicClock,
         controls: AppleLANDesktopControls? = nil,
         hardwareHEVC: Bool = VideoToolboxDecoder.supportsHardwareHEVC,
         diagnosticsDefaults: UserDefaults? = nil,
         locate: @escaping @Sendable (AppleDiscoveredHost) async -> AppleDiscoveredHost? = { _ in nil },
         pathState: @escaping @MainActor (Int64, Int64) -> AppleWANPlaybackState = AppleWANPlaybackState.read,
         prepare: @escaping LANPrepare) {
        self.hardwareHEVC = hardwareHEVC
        self.locate = locate
        self.pathState = pathState
        self.diagnosticsDefaults = diagnosticsDefaults
        // A stand-in prepare function must never opt in to real paired host I/O.
        desktopControls = controls ?? AppleLANDesktopControls { _, _ in .legacy }
        self.prepare = prepare
        self.player = player
        self.clock = clock
        adapter = ApplePlayerSessionAdapter(player: player, clock: clock)
    }

    private func begin(host: String) throws -> (AppleClientSession, Int64) {
        guard session == nil, preparingRequest == nil, lookup == nil, phase == .idle else {
            throw AppleClientBeginError.busy
        }
        let next = try AppleClientSession(host: host)
        let now = Int64(clock.nowNanoseconds() / 1_000_000)
        guard case let .prepared(generation) = next.prepare(mode: .connect, nowMs: now) else {
            next.releaseSeat(failed: true)
            throw AppleClientBeginError.unavailable
        }
        return (next, generation)
    }

    public static func canRetryWithLegacyAudio(_ error: Error) -> Bool {
        (error as? LANFailure) == .audioUnavailable
    }

    /// A smart tap may leave the LAN only before an authenticated launch.
    /// The failed LAN seat is fully retired before opening a WAN room.
    /// A pairing, an explicit route or a stream retry never opts into this.
    public func connect(
        to host: AppleDiscoveredHost, pairing: Bool, settings: AppleLANStreamSettings = .init(),
        wan: Bool = false, justPaired: Bool = false, automaticBitrate: Bool = false, fitDisplay: Bool = false,
        codec: AppleVideoCodecPreference = .automatic, h264ForThisConnection: Bool = false,
        smart: Bool = false, audio: AppleAudioPreference? = nil, compatibilityAudio: Bool = false,
        onFirstFrame: (@MainActor () -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        guard !smart || (!pairing && !wan && !justPaired) else { throw LANFailure.invalid }
        guard phase == .idle, preparingRequest == nil, lookup == nil, session == nil else {
            throw AppleClientBeginError.busy
        }
        let remote = wan || (smart && host.isWANOnly)
        try AppleLANConnector.validate(host, pairing: pairing, wan: remote, justPaired: justPaired)
        if compatibilityAudio && (remote || smart || pairing || AppleManagedAudio.known(host.id, defaults: diagnosticsDefaults)) {
            throw LANFailure.audioUnconfirmed
        }
        h264Retry = nil
        let log = AppleConnectionLog(host, pairing: pairing, now: nowMs, defaults: diagnosticsDefaults)
        connectionLog = log
        if smart { log.mark(.smart, at: nowMs) }
        var settings = settings
        if let audio { settings.playLocalAudio = audio.playLocalAudio }
        func open(_ candidate: AppleDiscoveredHost, wan: Bool) async throws {
            connectingOverWAN = wan
            log.mark(wan ? .wan : (pairing ? .pairing : .lan), at: nowMs)
            let target = LANPlaybackTarget(
                host: candidate, settings: settings, automaticBitrate: automaticBitrate, fitDisplay: fitDisplay,
                codec: codec, h264ForThisConnection: h264ForThisConnection,
                wan: wan, justPaired: justPaired, smart: smart && !wan, audio: audio,
                compatibilityAudio: compatibilityAudio
            )
            do {
                try await connectOnce(target, pairing: pairing, onFirstFrame: onFirstFrame)
            } catch LANFailure.audioUnavailable where wan || candidate != host
                || AppleManagedAudio.known(host.id, defaults: diagnosticsDefaults) {
                throw LANFailure.audioUnconfirmed
            } catch let failure as LANFailure where failure == .audioInUse || failure == .audioUnconfirmed {
                AppleManagedAudio.remember(host.id, defaults: diagnosticsDefaults)
                throw failure
            }
        }
        defer { connectingOverWAN = false }
        do {
            do {
                try await open(host, wan: remote)
            } catch LANFailure.lanUnreachable where smart && !remote {
                try Task.checkCancellation()
                guard !isInBackground, !isInactive else { throw CancellationError() }
                log.mark(.lanUnavailable, at: nowMs)
                if let moved = try await movedHost(host) {
                    log.mark(.lanAddressRetry, at: nowMs)
                    do {
                        try await open(moved, wan: false)
                        return
                    } catch LANFailure.lanUnreachable {
                        log.mark(.lanUnavailable, at: nowMs)
                    }
                }
                try Task.checkCancellation()
                guard !isInBackground, !isInactive else { throw CancellationError() }
                log.mark(.fallback, at: nowMs)
                try await open(host, wan: true)
            }
        } catch {
            log.mark(.classify(error), at: nowMs)
            connectionLog = nil
            throw error
        }
    }

    private func movedHost(_ host: AppleDiscoveredHost) async throws -> AppleDiscoveredHost? {
        let operation = Task { [locate] in await locate(host) }
        lookup = operation
        defer { lookup = nil }
        let reply = await withTaskCancellationHandler {
            await operation.value
        } onCancel: {
            operation.cancel()
        }
        try Task.checkCancellation()
        guard !operation.isCancelled, !isInactive, !isInBackground else { throw CancellationError() }
        guard let reply, reply.id == host.id, reply.endpoint != host.endpoint,
              LANKeychain.validHint(reply) else { return nil }
        // Never take a name or pairing identity from an unverified UDP reply.
        return AppleDiscoveredHost(id: host.id, name: host.name, address: reply.address, port: reply.port)
    }

    private func connectOnce(
        _ original: LANPlaybackTarget, pairing: Bool, onFirstFrame: (@MainActor () -> Void)?
    ) async throws {
        let host = original.host
        let (next, generation) = try begin(host: host.isWANOnly ? "wan.invalid" : host.address)
        let request = next.requestId
        preparingRequest = request
        defer {
            preparation = nil
            preparingRequest = nil
            confirmationCode = nil
            pairingSaved = false
        }
        var target = original
        var attempt = generation
        do {
            let launch: AppleLANLaunch
            do {
                launch = try await initialLaunch(target, request, attempt, pairing)
            } catch LANFailure.wanBackup where original.wan && !pairing {
                // Only an established direct tunnel with an unused TURN route
                // can report this. Release it before opening the new room.
                try Task.checkCancellation()
                guard preparation?.isCancelled != true, !isInBackground else { throw CancellationError() }
                guard next.preparationFailed(attempt: attempt, nowMs: nowMs, kind: .transport,
                                             alternative: .relay) == .tryRelay,
                      case let .prepared(retry) = next.prepare(
                        previousAttempt: attempt, mode: .retryDue, nowMs: nowMs
                      ) else { throw LANFailure.wanDirect }
                attempt = retry
                connectionLog?.mark(.relayRetry, at: nowMs)
                target.justPaired = false
                target.forceRelay = true
                launch = try await initialLaunch(target, request, attempt, false)
            }
            try start(launch, session: next, generation: attempt, target: target, onFirstFrame: onFirstFrame)
        } catch {
            next.cancel(attempt: attempt, nowMs: nowMs)
            next.releaseSeat(failed: true)
            if preparation?.isCancelled == true || Task.isCancelled { throw CancellationError() }
            throw error
        }
    }

    private func initialLaunch(
        _ target: LANPlaybackTarget, _ request: Int64, _ generation: Int64, _ pairing: Bool
    ) async throws -> AppleLANLaunch {
        let operation = Task { [prepare, weak self] in
            try Task.checkCancellation()
            return try await prepare(target, request, generation, pairing) { [weak self] code in
                guard pairing else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.preparingRequest == request else { return }
                    self.confirmationCode = code
                    self.pairingSaved = code == nil
                }
            }
        }
        preparation = operation
        let launch = try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
        try Task.checkCancellation()
        guard !operation.isCancelled else { throw CancellationError() }
        return launch
    }

    public func start(_ launch: AppleLANLaunch, onFirstFrame: (@MainActor () -> Void)? = nil) throws {
        // A tunnel belongs to the request that prepared it, never to a new seat.
        guard !launch.isWAN else { throw LANFailure.protocolError }
        let (next, generation) = try begin(host: launch.address)
        do {
            try start(launch, session: next, generation: generation, target: nil, onFirstFrame: onFirstFrame)
        } catch {
            next.releaseSeat(failed: true)
            throw error
        }
    }

    private func start(
        _ launch: AppleLANLaunch, session next: AppleClientSession, generation: Int64,
        target: LANPlaybackTarget?, onFirstFrame: (@MainActor () -> Void)?
    ) throws {
        guard launch.isWAN == (target?.wan ?? false),
              target?.forceRelay != true || launch.isRelay else { throw LANFailure.protocolError }
        let request = next.requestId

        // The adapter invokes both observers on the player's serialized event
        // queue. Keep that ordering when hopping to the UI, including stopped
        // (final counters) immediately before attemptFinished (seat release).
        adapter.setUpdateHandler { [weak self] update in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session?.requestId == request, self.generation == generation else { return }
                self.handle(update)
            }
        }
        adapter.setPlayerEventObserver { [weak self] event in
            switch event {
            case .foregroundResumed, .foregroundFirstFramePresented, .stopped:
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session?.requestId == request, self.generation == generation else { return }
                    self.handle(event)
                }
            default:
                break
            }
        }
        player.setVideoFeedbackHandler { [weak self] feedback in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session?.requestId == request, self.generation == generation,
                      self.desktopReady, !self.userStopped, !self.isInactive else { return }
                self.desktopControls.video.receive(feedback)
            }
        }
        let route: AppleSessionPlaybackRoute
        if launch.native { route = .publicAddress }
        else if launch.isWAN { route = .bridge }
        else { route = target == nil ? .once : .direct }
        if let target, (launch.audioCapability ?? 0) > 0 {
            AppleManagedAudio.remember(target.host.id, defaults: diagnosticsDefaults)
        }
        desktopControls.audio.configure(target?.audio, capability: launch.audioCapability, player: player) {
            [weak self] choice in
            self?.target?.audio = choice
            self?.target?.settings.playLocalAudio = choice.playLocalAudio
            self?.onAudioPreferenceChange?(choice)
        }
        do {
            try adapter.startPlayback(
                session: next, attempt: generation, route: route, selectedPath: launch.path,
                relayAvailable: launch.relayAvailable, immediateRelay: launch.relayAvailable
            ) { [hardwareHEVC, displayCapabilities] in
                launch.parameters(attemptId: $0, preference: target?.launchCodec ?? .h264,
                                  hardwareHEVC: hardwareHEVC, display: displayCapabilities)
            }
        } catch {
            if recoveryPlan == nil { desktopControls.audio.end() }
            throw error
        }
        _ = player.inputController.coordinateMapper.resetZoom()
        self.generation = generation
        displayTiming = nil
        desktopControls.video.startSession(recovering: recoveryPlan != nil)
        self.target = target
        // The host registration grace period applies only to the first launch.
        self.target?.justPaired = false
        self.target?.smart = false
        // A direct stream with an unused backup hands off on network loss.
        // Keep that relay for the rest of this run, never as a new preference.
        self.target?.forceRelay = launch.isRelay || launch.relayAvailable
        session = next
        connectionLog?.mark(.connected, at: nowMs, launch: launch)
        isWAN = launch.isWAN
        isRelay = launch.isRelay
        isFixed = launch.fixed
        isNativeAddress = launch.native
        self.target?.bridgeOnly = launch.isWAN && !launch.native
        // Bind success to this session even if the device view is covered by
        // the player. Foreground resumes must not repeat the address update.
        if recoveryPlan == nil {
            // The loopback endpoint never updates a saved LAN address.
            firstFrameHandler = launch.isWAN ? nil : onFirstFrame
            controlExitWarning = nil
            userStopped = false
            lastTimeline = nil
            lastReport = nil
            h264Retry = nil
            lastHostID = target?.host.id
            lastFailure = nil
            timedOut = false
            lastRelease = nil
            recoveryError = nil
            recoveredConnections = 0
            keyframeRequests = 0
            rebuildRequests = 0
            degradedHandoffs = 0
            lastRecoveryMs = nil
            recoveryStartedMs = nil
        }
        pendingResumes = 0
        phase = .connecting
        startHealthChecks()
        if recoveryPlan == nil {
            armFrameTimeout()
        } else {
            updateRecovery()
        }
    }

    private func activateDesktopControls() {
        guard desktopReady, !isInactive, !isInBackground, !userStopped, let session, let target else { return }
        // Rust resolves the paired host to the tunnel owned by this request and attempt.
        let peer = LANControlTarget(host: target.host, request: session.requestId, attempt: generation)
        if isWAN, let covers, coverTask == nil {
            // Only use the already authenticated bridge. Avoid competing
            // with initial media and tear down with the current attempt.
            coverTask = Task(priority: .utility) {
                do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
                _ = await covers.refresh(peer)
            }
        }
        desktopControls.activate(peer) { [weak player] kind, id, value in
            player?.sendVideoSetting(kind, id: id, value: value) == true
        }
        desktopControls.video.monitor(
            profile: target.settings.video, automatic: target.automaticBitrate, fitDisplay: target.fitDisplay,
            codec: target.codec,
            sample: { [weak self, weak player] in
                guard var sample = await player?.sampleVideo() else { return nil }
                if let timing = self?.displayTiming, timing.streamFPS > timing.preferredFPS {
                    sample.displayLimitFPS = timing.preferredFPS
                }
                return sample
            },
            busy: { [weak desktopControls] in desktopControls?.videoBlocked ?? true },
            maySwitchRoute: { [weak self] in self?.maySwitchToRelay == true },
            switchRoute: { [weak self] in self?.switchToRelay() == true }
        ) { [weak self] active, next in
            self?.target?.settings.video = active.profile
            self?.target?.automaticBitrate = active.automaticBitrate
            self?.target?.fitDisplay = active.fitDisplay
            self?.onVideoPreferenceChange?(next)
        }
    }

    /// Only an explicit user action may ask Windows to restore physical screens.
    public func leaveDesktop(lock: Bool = true) {
        guard !userStopped, !desktopControls.isLeaving else { return }
        guard desktopReady, let request = session?.requestId, target != nil else { stop(); return }
        userStopped = true
        stopHealthChecks()
        let attempt = generation
        player.cancelVideoSettings()
        player.handleFocusLost()
        if desktopControls.needsExitConfirmation {
            // Preserve the warning if the player stops before the reply arrives.
            controlExitWarning = "电脑未确认退出时的防窥处理，请核对 Windows 屏幕状态。"
        }
        desktopControls.leave(lock: lock) { [weak self] accepted in
            guard let self, self.session?.requestId == request, self.generation == attempt else { return }
            if accepted { self.controlExitWarning = nil }
            self.stop()
        }
    }

    public func stop() {
        lookup?.cancel()
        preparation?.cancel()
        guard let session else { return }
        userStopped = true
        stopHealthChecks()
        desktopControls.suspend()
        recoveryTimer?.cancel()
        waitTask?.cancel()
        if phase == .recovering {
            // Keep the seat until the worker has acknowledged cancellation.
            phase = .stopping
            if preparation == nil {
                session.cancel(attempt: generation, nowMs: nowMs)
                finishSession()
            }
            return
        }
        guard phase != .stopping else { return }
        phase = .stopping
        player.handleFocusLost()
        adapter.stopActivePlayback()
    }

    /// The system may temporarily cover the stream without backgrounding it.
    /// A frame cannot be confirmed on an inactive scene.
    public func enterInactive() {
        isInactive = true
        stopHealthChecks()
        player.cancelVideoSettings()
        if desktopControls.isLeaving { stop(); return }
        desktopControls.suspend()
        waitTask?.cancel()
        recoveryTimer?.cancel()
        player.handleFocusLost()
    }

    public func enterBackground() {
        enterInactive()
        lookup?.cancel()
        preparation?.cancel()
        guard !isInBackground else { return }
        isInBackground = true
        if session != nil { connectionLog?.mark(.background, at: nowMs) }
        guard session != nil, phase != .recovering, phase != .stopping else { return }
        phase = .suspended
        player.handleDidEnterBackground()
    }

    public func enterForeground() {
        let wasInactive = isInactive
        isInactive = false
        let wasBackground = isInBackground
        isInBackground = false
        guard session != nil, phase != .stopping else { return }
        if recoveryPlan != nil {
            updateRecovery()
            guard phase != .stopping, phase != .idle, phase != .recovering else { return }
        }
        if wasBackground { connectionLog?.mark(.foreground, at: nowMs) }
        if wasInactive { startHealthChecks() }
        if wasInactive && !wasBackground && [.connecting, .waitingForFrame, .resuming].contains(phase) {
            armFrameTimeout()
        }
        guard wasBackground, phase == .suspended else {
            activateDesktopControls()
            return
        }
        pendingResumes += 1
        phase = .resuming
        armFrameTimeout()
        player.handleWillEnterForeground()
    }

    private func armFrameTimeout() {
        waitTask?.cancel()
        guard !isInactive, recoveryPlan == nil else { return }
        waitTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 25_000_000_000) } catch { return }
            guard !Task.isCancelled, let self else { return }
            self.timedOut = true
            self.stop()
        }
    }

    private func showFrame() {
        // A presentation queued before suspension cannot unlock a resumed view.
        guard !isInBackground, pendingResumes == 0, phase != .stopping else { return }
        waitTask?.cancel()
        phase = .playing
        playingSinceMs = nowMs
        activateDesktopControls()
        let presented = firstFrameHandler
        firstFrameHandler = nil
        presented?()
    }

    private func handle(_ event: PlayerEvent) {
        switch event {
        case .foregroundResumed:
            pendingResumes = max(0, pendingResumes - 1)
        case .foregroundFirstFramePresented:
            if phase == .resuming { showFrame() }
        case let .stopped(_, _, timeline, _):
            lastTimeline = timeline
        default:
            break
        }
    }

    private func handle(_ update: ApplePlayerSessionUpdate) {
        switch update {
        case .playerConnected:
            if phase == .connecting { phase = .waitingForFrame }
        case .routeCommitted:
            connectionLog?.mark(recoveryPlan == nil ? .frame : .recovered, at: nowMs)
            if recoveryPlan != nil {
                lastRecoveryMs = recoveryStartedMs.map { max(0, nowMs - $0) }
                recoveryStartedMs = nil
                clearRecovery()
                recoveredConnections += 1
                lastFailure = nil
                // The presentation may have been queued just before suspension.
                // A foreground resume then still needs its own frame watchdog.
                if phase == .resuming && pendingResumes > 0 { armFrameTimeout() }
            }
            showFrame()
        case .playerFailureRecorded:
            stopHealthChecks()
            desktopControls.suspend()
            waitTask?.cancel()
            recoveryTimer?.cancel()
            phase = .stopping
        case .recoveryExpiredInPlayer:
            stopHealthChecks()
            desktopControls.suspend()
            recoveryError = Self.expiredMessage
            recoveryTimer?.cancel()
            waitTask?.cancel()
            phase = .stopping
        case let .attemptFinished(attempt, action, reason, snapshot):
            guard attempt == generation, let session else { return }
            stopHealthChecks()
            desktopControls.suspend()
            waitTask?.cancel()
            waitTask = nil
            if userStopped {
                if snapshot?.phase == .backoff { session.cancel(attempt: attempt, nowMs: nowMs) }
                finishSession()
                return
            }
            switch reason {
            case .failed(let failure): lastFailure = failure.category
            case .remoteClosed: lastFailure = .remoteGracefulTermination
            case .userClosed, .cancelledDuringStartup: break
            }
            if let lastFailure { connectionLog?.mark(.player(lastFailure), at: nowMs) }
            let bridge = action == .tryBridge && snapshot?.phase == .switching(.bridge) && isNativeAddress
            let relay = action == .tryRelay && snapshot?.phase == .switching(.relay)
                && target?.forceRelay == true && !isRelay
            if bridge || relay {
                // The shared session permits a bounded address → bridge → relay
                // handoff only after the old player and its channel have drained.
                if bridge {
                    target?.bridgeOnly = true
                    connectionLog?.mark(.bridgeRetry, at: nowMs)
                }
                guard !isInactive, !isInBackground else {
                    session.cancel(attempt: attempt, nowMs: nowMs)
                    finishSession()
                    return
                }
                phase = .recovering
                beginRetry(session)
                return
            }
            if scheduleRecovery(action, snapshot) { return }
            if action == .expired || snapshot?.failure == .expired { recoveryError = Self.expiredMessage }
            finishSession()
        case .capabilitiesChanged:
            break
        }
    }

    private static let expiredMessage = "自动重连超时，请检查电脑和网络后重新进入桌面。"

    private func clearRecovery() {
        recoveryTimer?.cancel()
        recoveryTimer = nil
        recoveryPlan = nil
        recovery = nil
    }

    private func finishSession() {
        stopHealthChecks()
        networkUnavailable = false
        if timedOut { connectionLog?.mark(.timeout, at: nowMs) }
        else if userStopped { connectionLog?.mark(.stopped, at: nowMs) }
        else if recoveryError == Self.expiredMessage { connectionLog?.mark(.expired, at: nowMs) }
        else if lastFailure == nil && recoveryError == nil { connectionLog?.mark(.ended, at: nowMs) }
        if lastTimeline != nil {
            connectionLog?.snapshot(streamReport)
            lastReport = diagnosticReport
        }
        connectionLog = nil
        clearRecovery()
        player.setVideoFeedbackHandler(nil)
        desktopControls.end()
        firstFrameHandler = nil
        if !userStopped, !timedOut, let target, target.launchCodec == .automatic,
           lastTimeline?.negotiatedCodec == .hevc, lastFailure?.isLocalDecodeFailure == true {
            h264Retry = (target.host, target.wan)
        }
        target = nil
        if userStopped && !timedOut {
            lastFailure = nil
            recoveryError = nil
        }
        session?.releaseSeat(failed: lastFailure != nil || timedOut || recoveryError != nil)
        session = nil
        lastRelease = player.resourceDiagnostics
        phase = .idle
        isWAN = false
        isRelay = false
        isFixed = false
        isNativeAddress = false
    }
}

// MARK: - Reconnect a verified desktop after the previous player drains

extension AppleLANPlayback {
    private func scheduleRecovery(_ action: AppleSessionAction, _ snapshot: AppleSessionSnapshot?) -> Bool {
        guard target != nil, !userStopped, let plan = LANRecoveryPlan(action: action, snapshot: snapshot) else {
            return false
        }
        if recoveryStartedMs == nil { recoveryStartedMs = nowMs }
        recoveryPlan = plan
        phase = .recovering
        updateRecovery()
        return true
    }

    /// Called when the countdown wakes and when a scene becomes active. Always
    /// use absolute Rust times, never resume a suspended relative delay.
    func updateRecovery() {
        recoveryTimer?.cancel()
        guard let session, let plan = recoveryPlan, !userStopped, phase != .stopping else { return }
        let now = nowMs
        // A default Internet path says nothing about reachability of a LAN peer.
        let offline = isWAN && networkUnavailable
        let progress = plan.progress(at: now, offline: offline)
        if recovery != progress { recovery = progress }
        guard !isInactive, !isInBackground else { return }
        if now >= plan.deadlineMs {
            expireRecovery(session, stage: plan.stage)
            return
        }
        let delay = plan.nextWakeMs(at: now, offline: offline)
        if delay == 0 {
            beginRetry(session)
            return
        }
        let request = session.requestId
        let attempt = generation
        recoveryTimer = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000) } catch { return }
            guard !Task.isCancelled, let self, self.session?.requestId == request,
                  self.generation == attempt else { return }
            self.updateRecovery()
        }
    }

    private func expireRecovery(_ current: AppleClientSession, stage: AppleLANRecoveryProgress.Stage) {
        if stage == .waitingForFrame {
            // The player can already have committed a frame or stopped on its
            // serial queue. In that case its pending update owns the transition.
            if let bound = adapter.boundAttempt, bound.requestId == current.requestId,
               bound.attempt == generation,
               adapter.notifyPlayerRecoveryTimeout(for: bound.playerAttemptId, nowMs: nowMs) == .expired {
                recoveryError = Self.expiredMessage
                phase = .stopping
            }
            return
        }
        // Cancel I/O while Rust still recognizes this preparing generation.
        preparation?.cancel()
        _ = current.recordEvent(attempt: generation, kind: .expireRecovery, nowMs: nowMs)
        recoveryError = Self.expiredMessage
        phase = .stopping
        if preparation == nil {
            current.cancel(attempt: generation, nowMs: nowMs)
            finishSession()
        }
    }

    private func beginRetry(_ current: AppleClientSession) {
        guard let target, phase == .recovering, preparation == nil else { return }
        let result = current.prepare(previousAttempt: generation, mode: .retryDue, nowMs: nowMs)
        guard case let .prepared(attempt) = result else {
            recoveryError = result == .expired ? Self.expiredMessage : LANFailure.protocolError.errorDescription
            current.cancel(attempt: generation, nowMs: nowMs)
            finishSession()
            return
        }
        generation = attempt
        connectionLog?.mark(target.forceRelay ? .relayRetry : .retry, at: nowMs)
        recoveryPlan?.stage = .preparing
        let request = current.requestId
        let operation = Task { [prepare] in
            try Task.checkCancellation()
            return try await prepare(target, request, attempt, false) { _ in }
        }
        preparation = operation
        Task { [weak self] in
            let outcome = await operation.result
            guard let self, self.session?.requestId == request, self.generation == attempt else { return }
            self.preparation = nil
            self.finishRetry(outcome, interrupted: operation.isCancelled)
        }
        updateRecovery()
    }

    private func finishRetry(_ result: Result<AppleLANLaunch, Error>, interrupted: Bool) {
        // A pre-frame switch has no recovery deadline. It may only run once.
        guard let session, let target else { return }
        let deadline = recoveryPlan?.deadlineMs ?? Int64.max
        if userStopped || recoveryError != nil {
            session.cancel(attempt: generation, nowMs: nowMs)
            finishSession()
            return
        }
        // Preserve terminal identity/authorization errors even if the scene
        // was deactivated while the worker delivered its result.
        if case let .failure(error) = result, !(error is CancellationError) {
            let failure = error as? LANFailure ?? .protocolError
            retryFailed(failure, session: session)
            return
        }
        if nowMs >= deadline {
            expireRecovery(session, stage: .preparing)
            return
        }
        if interrupted || isInactive || isInBackground {
            if recoveryPlan == nil {
                // A cancelled pre-frame handoff has no recovery window.
                userStopped = true
                session.cancel(attempt: generation, nowMs: nowMs)
                finishSession()
                return
            }
            // Never play parameters received while inactive. Ask Rust for the
            // next eligible attempt without resetting its deadline.
            retryFailed(.network, session: session)
            return
        }
        guard case let .success(launch) = result else {
            session.cancel(attempt: generation, nowMs: nowMs)
            finishSession()
            return
        }
        recoveryPlan?.stage = .waitingForFrame
        do {
            try start(launch, session: session, generation: generation, target: target, onFirstFrame: nil)
        } catch {
            session.cancel(attempt: generation, nowMs: nowMs)
            recoveryError = nowMs >= deadline ? Self.expiredMessage : "未能重新启动播放器，请重新进入桌面。"
            finishSession()
        }
    }

    private func retryFailed(_ failure: LANFailure, session: AppleClientSession) {
        connectionLog?.mark(.classify(failure), at: nowMs)
        if failure == .wanBackup { target?.forceRelay = true }
        let action = session.preparationFailed(attempt: generation, nowMs: nowMs, kind: failure.recoveryKind)
        if scheduleRecovery(action, session.snapshot(attempt: generation)) { return }
        recoveryError = action == .expired ? Self.expiredMessage : failure.errorDescription
        finishSession()
    }
}

// MARK: - Foreground transport and presentation health

extension AppleLANPlayback {
    /// An unsatisfied default path can defer the next WAN dial. It cannot end
    /// a working session, arm a retry, or extend the Rust recovery deadline.
    public func setNetworkUnavailable(_ unavailable: Bool) {
        guard isWAN, networkUnavailable != unavailable else { return }
        networkUnavailable = unavailable
        if recoveryPlan?.stage == .waiting { updateRecovery() }
    }

    private func stopHealthChecks() {
        coverTask?.cancel()
        coverTask = nil
        healthTask?.cancel()
        healthTask = nil
        videoRecovery = AppleVideoRecovery()
        playingSinceMs = nil
        lastRefreshMs = nil
    }

    private func startHealthChecks() {
        stopHealthChecks()
        guard let session, !isInactive, !isInBackground, !userStopped else { return }
        let request = session.requestId
        let attempt = generation
        if desktopReady { playingSinceMs = nowMs }
        healthTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 500_000_000) } catch { return }
                guard !Task.isCancelled, let self, self.session?.requestId == request,
                      self.generation == attempt else { return }
                self.checkPlaybackHealth()
            }
        }
    }

    private var activePlayerID: UInt64? {
        guard !isInactive, !isInBackground, !userStopped, !desktopControls.isLeaving,
              [.connecting, .waitingForFrame, .playing, .resuming].contains(phase),
              let bound = adapter.boundAttempt, session?.requestId == bound.requestId,
              generation == bound.attempt else { return nil }
        return bound.playerAttemptId
    }

    func checkPlaybackHealth() {
        guard let id = activePlayerID, let session else { return }
        if isWAN && !isNativeAddress {
            switch pathState(session.requestId, generation) {
            case .lost:
                interrupt(id, .wanTransportLost, "远程连接已中断。")
                return
            case .ended:
                interrupt(id, .wanChannelEnded, "远程通道已关闭。")
                return
            case .unknown, .ready, .directWithRelay: break
            }
        }
        guard phase != .connecting, let timeline = player.currentTimeline, timeline.attemptId == id,
              timeline.connectionEstablishedAtNs != nil, !desktopControls.videoBlocked,
              !desktopControls.video.resizing else {
            videoRecovery = AppleVideoRecovery()
            return
        }
        if let repair = videoRecovery.repair(at: nowMs, presented: timeline.presentedFrames,
                                             received: timeline.receivedVideoUnits, waitingForFrame: !desktopReady) {
            requestRefresh(timeline, rebuild: repair == .rebuildAtKeyframe)
        }
    }

    /// Also available from diagnostics if the user can see a frozen desktop
    /// but no packets are arriving to distinguish it from an idle one.
    @discardableResult
    public func refreshVideo() -> Bool {
        guard desktopReady, let id = activePlayerID, let timeline = player.currentTimeline,
              timeline.attemptId == id, !desktopControls.videoBlocked, !desktopControls.video.resizing else {
            return false
        }
        guard requestRefresh(timeline) else { return false }
        videoRecovery.didRefreshManually(at: nowMs)
        return true
    }

    @discardableResult
    private func requestRefresh(_ timeline: PlayerTimelineSnapshot, rebuild: Bool = false) -> Bool {
        let now = nowMs
        guard lastRefreshMs.map({ now - $0 >= 2_000 }) ?? true,
              player.requestVideoRefresh(attempt: timeline.attemptId, presented: timeline.presentedFrames,
                                         rebuild: rebuild) else {
            return false
        }
        lastRefreshMs = now
        keyframeRequests += 1
        if rebuild { rebuildRequests += 1 }
        return true
    }

    private var maySwitchToRelay: Bool {
        guard isWAN, !isRelay, target?.forceRelay == true, !networkUnavailable,
              let since = playingSinceMs, nowMs - since >= 15_000, desktopReady,
              desktopControls.privacy == .off, desktopControls.warning == nil,
              desktopControls.hasHeartbeat, !desktopControls.videoBlocked, activePlayerID != nil else { return false }
        return true
    }

    private func switchToRelay() -> Bool {
        guard maySwitchToRelay, let session, let id = activePlayerID,
              pathState(session.requestId, generation) == .directWithRelay,
              interrupt(id, .directPathDegraded, "直连持续丢帧，正在切换个人中继。") else { return false }
        degradedHandoffs += 1
        return true
    }

    @discardableResult
    private func interrupt(_ id: UInt64, _ category: PlayerFailureCategory, _ message: String) -> Bool {
        let failure = PlayerFailure(category: category, message: message)
        guard player.interruptPlayback(attempt: id, failure: failure) else { return false }
        // Session ownership stays with the adapter until the old player drains.
        stopHealthChecks()
        desktopControls.suspend()
        waitTask?.cancel()
        phase = .stopping
        return true
    }
}
