// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Build diagnostics only from numeric counters and closed route choices.
/// Do not accept launch payloads, raw errors, peer names, IPs or input events.
struct AppleStreamReport {
    let wan: Bool
    let relay: Bool
    let recoveries: Int
    let timeline: PlayerTimelineSnapshot?
    let audio: AudioDiagnosticsSnapshot
    let window: AppleVideoWindow?
    let cuts: Int
    let rises: Int
    let reversals: Int
    var keyframeRequests = 0
    var degradedHandoffs = 0
    var lastRecoveryMs: Int64? = nil

    var text: String {
        let route = relay ? "relay" : (wan ? "direct" : "lan")
        var lines = [
            "FlashLink Apple · \(route) · recoveries=\(recoveries)",
            "adaptive cuts=\(cuts) rises=\(rises) reversals=\(reversals)"
        ]
        let elapsed = lastRecoveryMs.map(String.init) ?? "-"
        lines.append("recovery keyframe_requests=\(keyframeRequests) " +
                     "degraded_handoffs=\(degradedHandoffs) last_recovery_ms=\(elapsed)")
        if let timeline {
            let ms = timeline.firstFramePresentElapsedMs.map { String(format: "%.1f", $0) } ?? "-"
            lines.append("first_frame_ms=\(ms) decoded=\(timeline.decodedFrames) " +
                         "presented=\(timeline.presentedFrames) dropped=\(timeline.droppedFrames)")
        }
        if let window {
            let rtt = window.rttMs.map(String.init) ?? "-"
            lines.append("last_window_ms=\(window.durationMs) received_fps=\(window.receivedFPS) " +
                         "presented_fps=\(window.renderedFPS) missing=\(window.missing) " +
                         "video_kbps=\(window.videoKbps) rtt_ms=\(rtt)")
        }
        lines.append("audio packets=\(audio.decodedPackets) errors=\(audio.decodeErrors) " +
                     "underruns=\(audio.underrunInterruptions) overflow=\(audio.overflowDrops)")
        return lines.joined(separator: "\n")
    }
}
