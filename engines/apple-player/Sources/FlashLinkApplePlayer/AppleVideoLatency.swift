// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// The native receiver and Swift do not share a clock epoch. Only take
/// differences within each domain and join the intervals at the callback.
struct AppleFrameArrival: Sendable {
    let callbackNs: UInt64
    let assemblyMs: Double
    let queueMs: Double
    let hostMs: Double?

    init?(receiveMs: UInt64, enqueueMs: UInt64, callbackMs: UInt64, callbackNs: UInt64,
          hostTenthsMs: UInt16) {
        guard receiveMs > 0, enqueueMs >= receiveMs,
              callbackMs >= enqueueMs, callbackMs - receiveMs <= 10_000 else { return nil }
        self.callbackNs = callbackNs
        assemblyMs = Double(enqueueMs - receiveMs)
        queueMs = Double(callbackMs - enqueueMs)
        // Sunshine sends zero for a missing sample and saturates at UInt16.max.
        hostMs = hostTenthsMs > 0 && hostTenthsMs < .max ? Double(hostTenthsMs) / 10 : nil
    }
}

struct AppleFrameTiming: Sendable {
    let arrival: AppleFrameArrival
    let submitNs: UInt64
    let outputNs: UInt64
}

/// All stages belong to the same visible frames. The end point is the
/// display layer's commit confirmation, not physical scanout or input echo.
public struct AppleVideoLatency: Equatable, Codable, Sendable {
    public let samples: Int
    public let hostSamples: Int
    public let assemblyMs: Double
    public let queueMs: Double
    public let decodeMs: Double
    public let displayMs: Double
    public let hostMs: Double?
    public let estimatedVideoMs: Double?
    public let clientP95Ms: Double?
    public var clientMs: Double { assemblyMs + queueMs + decodeMs + displayMs }

    var text: String {
        func ms(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "-" }
        return "latency samples=\(samples) host_samples=\(hostSamples) host_ms=\(ms(hostMs)) assembly_ms=\(ms(assemblyMs)) " +
            "queue_ms=\(ms(queueMs)) decode_ms=\(ms(decodeMs)) display_ms=\(ms(displayMs)) " +
            "client_ms=\(ms(clientMs)) client_p95_ms=\(ms(clientP95Ms)) estimated_video_ms=\(ms(estimatedVideoMs))"
    }
}

/// Bounded storage per reporting window. No frame data or absolute times
/// are retained. Partial host telemetry cannot bias the client's averages.
struct AppleLatencyAccumulator {
    private var samples = 0
    private var assembly = 0.0
    private var queue = 0.0
    private var decode = 0.0
    private var display = 0.0
    private var hostSamples = 0
    private var host = 0.0
    private var pairedTotal = 0.0
    private var clientDurations: [Double] = []

    // A normal window covers 1–2.5 s at up to 240 FPS. Skip short or
    // incomplete windows instead of reporting the max or a biased subset.
    private var clientP95Ms: Double? {
        guard samples >= 20, samples == clientDurations.count else { return nil }
        return clientDurations.sorted()[samples - samples / 20 - 1]
    }

    mutating func present(_ frame: AppleFrameTiming, at nowNs: UInt64) {
        let arrival = frame.arrival
        guard arrival.callbackNs <= frame.submitNs, frame.submitNs <= frame.outputNs,
              frame.outputNs <= nowNs, nowNs - arrival.callbackNs <= 10_000_000_000 else { return }
        samples += 1
        assembly += arrival.assemblyMs
        queue += arrival.queueMs + Double(frame.submitNs - arrival.callbackNs) / 1_000_000
        decode += Double(frame.outputNs - frame.submitNs) / 1_000_000
        display += Double(nowNs - frame.outputNs) / 1_000_000
        let client = arrival.assemblyMs + arrival.queueMs + Double(nowNs - arrival.callbackNs) / 1_000_000
        if clientDurations.count < 1024 { clientDurations.append(client) }
        if let hostMs = arrival.hostMs {
            hostSamples += 1
            host += hostMs
            pairedTotal += hostMs + client
        }
    }

    func summary(rttMs: Int?) -> AppleVideoLatency? {
        guard samples > 0 else { return nil }
        let divisor = Double(samples)
        var estimate: Double?
        // Only the control-channel round trip is observable. Use its half
        // as an explicit approximation of the trip to the first video packet.
        if hostSamples > 0, let rttMs, rttMs > 0 {
            estimate = pairedTotal / Double(hostSamples) + Double(rttMs) / 2
        }
        return AppleVideoLatency(
            samples: samples, hostSamples: hostSamples, assemblyMs: assembly / divisor, queueMs: queue / divisor,
            decodeMs: decode / divisor, displayMs: display / divisor,
            hostMs: hostSamples > 0 ? host / Double(hostSamples) : nil, estimatedVideoMs: estimate,
            clientP95Ms: clientP95Ms
        )
    }
}
