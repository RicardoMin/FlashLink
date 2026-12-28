// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore

enum AppleWANPlaybackState {
    case unknown, ready, directWithRelay, lost, ended

    static func read(_ request: Int64, _ attempt: Int64) -> Self {
        switch fl_client_wan_playback_state(request, attempt) {
        case FL_CLIENT_WAN_READY: return .ready
        case FL_CLIENT_WAN_DIRECT_WITH_RELAY: return .directWithRelay
        case FL_CLIENT_WAN_LOST: return .lost
        case FL_CLIENT_WAN_ENDED: return .ended
        default: return .unknown
        }
    }
}

/// Match FlashLinkReconnect.RelayHealth. Measure delivery independently of
/// automatic bitrate, and let any in-flight cut settle before changing path.
struct AppleRelayHealth {
    private var windows = 0
    private var since = 0
    private var lastAt = 0
    private var settledAt = 0

    mutating func reset() { windows = 0 }
    mutating func automaticResult(at now: Int) { settledAt = now }

    mutating func shouldSwitch(
        at now: Int, window: AppleVideoWindow?, fps: Int, eligible: Bool, adjusting: Bool
    ) -> Bool {
        guard eligible, let w = window, w.poor, fps > 0, (1_000...2_500).contains(w.durationMs),
              w.received >= 5, w.missing >= 2, w.missing * 5 >= w.received + w.missing,
              w.rendered * 5 >= w.expectedPresentations * 4, w.decoded > 0,
              w.decodeMs >= 0, w.decodeMs * fps <= w.received * 1_000 else {
            reset()
            return false
        }
        if now <= lastAt || now - lastAt > 2_500 { reset() }
        if windows == 0 { since = now - w.durationMs }
        lastAt = now
        windows += 1
        return windows >= 8 && now - since >= 8_000 && !adjusting && now - w.durationMs >= settledAt
    }
}

/// A static desktop may send nothing. Ask for a keyframe only during startup,
/// after a resume, or when packets arrive without presentation progress.
/// A stall alone never ends playback or changes the route.
struct AppleVideoRecovery {
    enum Repair { case keyframe, rebuildAtKeyframe }

    private var baseline: (presented: UInt64, received: UInt64, at: Int64)?
    private var lastSample: (received: UInt64, at: Int64)?
    private var trafficSince: Int64?
    private var probes = 0
    private var lastProbe: Int64?
    private var lastRebuild: Int64?

    mutating func didRefreshManually(at now: Int64) {
        // Consume the shared IDR cooldown without spending an automatic
        // recovery attempt that would be rejected by the player.
        lastProbe = now
    }

    mutating func repair(
        at now: Int64, presented: UInt64, received: UInt64, waitingForFrame: Bool
    ) -> Repair? {
        defer { lastSample = (received, now) }
        guard let start = baseline, start.presented == presented, now >= start.at else {
            baseline = (presented, received, now)
            probes = 0
            trafficSince = nil
            return nil
        }
        // A stalled decoder must see *new* traffic at consecutive health
        // checks. Never infer it from a silent PC or a suspended main queue.
        if !waitingForFrame, presented > 0, let lastSample,
           (1...1_500).contains(now - lastSample.at), received > lastSample.received {
            if trafficSince == nil { trafficSince = lastSample.at }
        } else {
            trafficSince = nil
        }
        // Silence before the next desktop update is not part of a stall.
        if !waitingForFrame && received == start.received {
            baseline = (presented, received, now)
            return nil
        }
        guard lastProbe.map({ now - $0 >= 2_000 }) ?? true else { return nil }
        // After both IDR requests, allow one in-place rebuild per stall,
        // at most once a minute. The stream and transport stay connected.
        if probes == 2, let trafficSince, now - trafficSince >= 8_000,
           lastRebuild.map({ now - $0 >= 60_000 }) ?? true {
            probes += 1
            lastProbe = now
            lastRebuild = now
            return .rebuildAtKeyframe
        }
        guard probes < 2,
              now - start.at >= (probes == 0 ? 2_000 : 5_000) else { return nil }
        probes += 1
        lastProbe = now
        return .keyframe
    }
}
