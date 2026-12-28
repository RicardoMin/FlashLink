// SPDX-License-Identifier: GPL-3.0-only

/// A completed interval of video payloads. Gaps are missing video frame
/// numbers, not packet loss. The control-channel RTT can be unavailable.
public struct AppleVideoWindow: Equatable, Sendable {
    public let durationMs: Int
    public let received: Int
    public let rendered: Int
    public let missing: Int
    public let videoKbps: Int
    public let rttMs: Int?
    public let poor: Bool
    let decodeMs: Int
    let decoded: Int
    var displayLimitFPS: Int?
    public internal(set) var latency: AppleVideoLatency?

    /// A 120 FPS stream on a 60 Hz screen intentionally confirms at most
    /// 60 presentations per second. Discount only *decoded* frames over
    /// that budget, never gaps, a slow decoder or missed display ticks.
    var expectedPresentations: Int {
        guard let limit = displayLimitFPS, (1...120).contains(limit),
              (1_000...2_500).contains(durationMs) else { return received }
        let budget = (durationMs * limit + 999) / 1_000
        return received - max(0, min(received, decoded) - budget)
    }

    public var receivedFPS: Int { (received * 1000 + durationMs / 2) / durationMs }
    public var renderedFPS: Int { (rendered * 1000 + durationMs / 2) / durationMs }
    public var averageDecodeMs: Double? { decoded == 0 ? nil : Double(decodeMs) / Double(decoded) }
}

/// Only accessed under the player's state lock. No frame payloads, identities
/// or timestamps leave the player. An interval can be consumed exactly once.
struct AppleStreamMetrics {
    private var started: UInt64?
    private var previous: UInt32?
    private var bytes = 0
    private var received = 0
    private var rendered = 0
    private var missing = 0
    private var decodeNs: UInt64 = 0
    private var decoded = 0
    private var latency = AppleLatencyAccumulator()
    var poor = false

    mutating func receive(number: Int32, bytes: Int) {
        guard started != nil else { return }
        let current = UInt32(bitPattern: number)
        if let previous {
            let delta = current &- previous
            guard delta != 0 else { return }
            // The stream can restart its sequence on a format switch. Never
            // charge a discontinuity as a burst of billions of lost frames.
            if delta > 600 {
                self = Self()
                return
            }
            missing += Int(delta - 1)
        }
        previous = current
        self.bytes += bytes
        received += 1
    }

    mutating func decode(nanoseconds: UInt64?) {
        guard started != nil, let nanoseconds else { return }
        decodeNs += nanoseconds
        decoded += 1
    }

    mutating func present(_ timing: AppleFrameTiming? = nil, at nowNs: UInt64 = 0) {
        guard started != nil else { return }
        rendered += 1
        if let timing { latency.present(timing, at: nowNs) }
    }

    mutating func take(nowMs: UInt64, rttMs: Int?) -> AppleVideoWindow? {
        let duration = started.map { nowMs &- $0 }
        if let duration, duration < 1_000 { return nil }
        defer {
            started = nowMs
            bytes = 0
            received = 0
            rendered = 0
            missing = 0
            decodeNs = 0
            decoded = 0
            latency = AppleLatencyAccumulator()
        }
        guard let duration, duration <= 2_500 else {
            previous = nil
            return nil
        }
        return AppleVideoWindow(
            durationMs: Int(duration), received: received, rendered: rendered,
            missing: missing, videoKbps: bytes * 8 / Int(duration), rttMs: rttMs,
            poor: poor, decodeMs: Int(decodeNs / 1_000_000), decoded: decoded,
            latency: latency.summary(rttMs: rttMs)
        )
    }
}
