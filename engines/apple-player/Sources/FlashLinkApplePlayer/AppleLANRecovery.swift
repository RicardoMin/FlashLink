// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Public UI state intentionally excludes addresses, pairing data and raw errors.
public struct AppleLANRecoveryProgress: Equatable, Sendable {
    public enum Stage: Equatable, Sendable {
        case waiting, waitingForNetwork, preparing, waitingForFrame, noRetryScheduled
    }

    public let attempt: Int
    public let stage: Stage
    public let remainingSeconds: Int
}

/// The only reusable inputs are the original target and the user's settings.
/// A recovery always reads the saved pairing and obtains new launch parameters.
struct LANPlaybackTarget: Sendable {
    let host: AppleDiscoveredHost
    var settings: AppleLANStreamSettings
    var automaticBitrate = false
    var fitDisplay = false
    var codec: AppleVideoCodecPreference = .automatic
    var h264ForThisConnection = false
    var launchCodec: AppleVideoCodecPreference { h264ForThisConnection ? .h264 : codec }
    let wan: Bool
    var justPaired = false
    // Sticky only within one run. The next explicit connection starts from
    // the per-computer preference again. No credentials live in this target.
    var forceRelay = false
    var smart = false
    var bridgeOnly = false
    var audio: AppleAudioPreference?
    var compatibilityAudio = false
}

typealias LANPrepare = @MainActor (
    _ target: LANPlaybackTarget, _ requestID: Int64, _ generation: Int64, _ pairing: Bool,
    _ onCode: @escaping @Sendable (String?) -> Void
) async throws -> AppleLANLaunch

/// Rust is the only retry policy. A missing retry time means wait for expiry,
/// never dispatch an extra attempt just because the countdown reached zero.
struct LANRecoveryPlan {
    let deadlineMs: Int64
    let retryAtMs: Int64?
    let attempt: Int
    var stage: AppleLANRecoveryProgress.Stage = .waiting

    init?(action: AppleSessionAction, snapshot: AppleSessionSnapshot?) {
        guard case let .recover(deadline) = action, let snapshot,
              snapshot.phase == .backoff, snapshot.deadlineMs == deadline else { return nil }
        deadlineMs = deadline
        retryAtMs = snapshot.retryAtMs >= 0 ? snapshot.retryAtMs : nil
        attempt = Int(snapshot.retryCount) + 1
    }

    func progress(at now: Int64, offline: Bool = false) -> AppleLANRecoveryProgress {
        let remaining = max(0, deadlineMs - now)
        var visibleStage = stage
        if stage == .waiting {
            if retryAtMs == nil { visibleStage = .noRetryScheduled }
            else if offline { visibleStage = .waitingForNetwork }
        }
        return AppleLANRecoveryProgress(
            attempt: attempt, stage: visibleStage,
            remainingSeconds: Int((remaining + 999) / 1000)
        )
    }

    func nextWakeMs(at now: Int64, offline: Bool = false) -> Int64 {
        let remaining = deadlineMs - now
        guard remaining > 0 else { return 0 }
        let nextSecond = (remaining - 1) % 1000 + 1
        guard !offline, stage == .waiting, let retryAtMs else { return nextSecond }
        return min(nextSecond, max(0, retryAtMs - now))
    }
}

extension LANFailure {
    // The retry path never enters authorization. Refusals and local failures
    // must not be converted into transient network errors.
    var recoveryKind: ApplePreparationFailureKind {
        switch self {
        case .network, .wanDirect, .wanOffline, .wanRelay, .wanBackup, .wanSignalNetwork: return .transport
        case .identity: return .identity
        case .revoked: return .revoked
        default: return .setup
        }
    }
}
