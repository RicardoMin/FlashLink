// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Owns the local Rust seat from LAN preparation through player teardown. No credentials
/// are cached for retry: /launch or /resume must supply a fresh session.
@MainActor
public final class AppleLANPlayback: ObservableObject {
    public enum Phase: Equatable {
        case idle, connecting, waitingForFrame, playing, suspended, resuming, stopping
    }

    @Published public private(set) var phase = Phase.idle
    @Published public private(set) var lastTimeline: PlayerTimelineSnapshot?
    @Published public private(set) var lastFailure: PlayerFailureCategory?
    @Published public private(set) var timedOut = false
    @Published public private(set) var lastRelease: PlayerResourceDiagnostics?
    @Published public private(set) var confirmationCode: String?
    @Published public private(set) var pairingSaved = false

    public let player: AppleStreamPlayer
    private let adapter: ApplePlayerSessionAdapter
    private let clock: MonotonicClock
    private var session: AppleClientSession?
    private var preparingRequest: Int64?
    private var preparation: Task<AppleLANLaunch, Error>?
    private var waitTask: Task<Void, Never>?
    private var isInBackground = false
    private var isInactive = false
    private var pendingResumes = 0
    private var firstFrameHandler: (@MainActor () -> Void)?

    public init(player: AppleStreamPlayer, clock: MonotonicClock = SystemMonotonicClock()) {
        self.player = player
        self.clock = clock
        adapter = ApplePlayerSessionAdapter(player: player, clock: clock)
    }

    private func begin(host: String) throws -> (AppleClientSession, Int64) {
        guard session == nil, preparingRequest == nil, phase == .idle else {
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

    public func connect(
        to host: AppleDiscoveredHost, pairing: Bool, settings: AppleLANStreamSettings = .init(),
        onFirstFrame: (@MainActor () -> Void)? = nil
    ) async throws {
        try Task.checkCancellation()
        let (next, generation) = try begin(host: host.address)
        let request = next.requestId
        preparingRequest = request
        defer {
            preparation = nil
            preparingRequest = nil
            confirmationCode = nil
            pairingSaved = false
        }
        let operation = Task {
            try await AppleLANConnector.prepare(
                host: host, requestID: request, attempt: generation, pairing: pairing, settings: settings
            ) { [weak self] code in
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.preparingRequest == request else { return }
                    self.confirmationCode = code
                    self.pairingSaved = code == nil
                }
            }
        }
        preparation = operation
        do {
            let launch = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: {
                operation.cancel()
            }
            try Task.checkCancellation()
            guard !operation.isCancelled else { throw CancellationError() }
            try start(launch, session: next, generation: generation, onFirstFrame: onFirstFrame)
        } catch {
            next.cancel(attempt: generation, nowMs: Int64(clock.nowNanoseconds() / 1_000_000))
            next.releaseSeat(failed: true)
            throw error
        }
    }

    public func start(_ launch: AppleLANLaunch, onFirstFrame: (@MainActor () -> Void)? = nil) throws {
        let (next, generation) = try begin(host: launch.address)
        do {
            try start(launch, session: next, generation: generation, onFirstFrame: onFirstFrame)
        } catch {
            next.releaseSeat(failed: true)
            throw error
        }
    }

    private func start(
        _ launch: AppleLANLaunch, session next: AppleClientSession, generation: Int64,
        onFirstFrame: (@MainActor () -> Void)?
    ) throws {
        let request = next.requestId

        // The adapter invokes both observers on the player's serialized event
        // queue. Keep that ordering when hopping to the UI, including stopped
        // (final counters) immediately before attemptFinished (seat release).
        adapter.setUpdateHandler { [weak self] update in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.session?.requestId == request else { return }
                self.handle(update)
            }
        }
        adapter.setPlayerEventObserver { [weak self] event in
            switch event {
            case .foregroundResumed, .foregroundFirstFramePresented, .stopped:
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.session?.requestId == request else { return }
                    self.handle(event)
                }
            default:
                break
            }
        }
        try adapter.startPlayback(
            session: next, attempt: generation, route: .once, selectedPath: "lan"
        ) { launch.parameters(attemptId: $0) }
        _ = player.inputController.coordinateMapper.resetZoom()
        session = next
        // Bind success to this session even if the device view is covered by
        // the player. Foreground resumes must not repeat the address update.
        firstFrameHandler = onFirstFrame
        lastTimeline = nil
        lastFailure = nil
        timedOut = false
        lastRelease = nil
        isInBackground = false
        pendingResumes = 0
        phase = .connecting
        armFrameTimeout()
    }

    public func stop() {
        preparation?.cancel()
        guard session != nil, phase != .stopping else { return }
        waitTask?.cancel()
        phase = .stopping
        player.handleFocusLost()
        adapter.stopActivePlayback()
    }

    /// The system may temporarily cover the stream without backgrounding it.
    /// A frame cannot be confirmed on an inactive scene.
    public func enterInactive() {
        isInactive = true
        waitTask?.cancel()
        player.handleFocusLost()
    }

    public func enterBackground() {
        preparation?.cancel()
        guard session != nil, !isInBackground, phase != .stopping else { return }
        waitTask?.cancel()
        isInBackground = true
        phase = .suspended
        player.handleDidEnterBackground()
    }

    public func enterForeground() {
        let wasInactive = isInactive
        isInactive = false
        if wasInactive && !isInBackground && [.connecting, .waitingForFrame, .resuming].contains(phase) {
            armFrameTimeout()
        }
        guard session != nil, isInBackground, phase != .stopping else { return }
        isInBackground = false
        pendingResumes += 1
        phase = .resuming
        armFrameTimeout()
        player.handleWillEnterForeground()
    }

    private func armFrameTimeout() {
        waitTask?.cancel()
        guard !isInactive else { return }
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
            showFrame()
        case .playerFailureRecorded, .recoveryExpiredInPlayer:
            waitTask?.cancel()
            phase = .stopping
        case let .attemptFinished(_, _, reason, _):
            firstFrameHandler = nil
            waitTask?.cancel()
            waitTask = nil
            switch reason {
            case .failed(let failure): lastFailure = failure.category
            case .remoteClosed: lastFailure = .remoteGracefulTermination
            case .userClosed, .cancelledDuringStartup: break
            }
            session?.releaseSeat(failed: lastFailure != nil || timedOut)
            session = nil
            lastRelease = player.resourceDiagnostics
            phase = .idle
        case .capabilitiesChanged:
            break
        }
    }
}
