// SPDX-License-Identifier: GPL-3.0-only

import XCTest
@testable import FlashLinkApplePlayer

final class AppleVideoLatencyTests: XCTestCase {
    private func arrival(_ host: UInt16 = 25, receive: UInt64 = 90_000, enqueue: UInt64 = 90_003,
                         callback: UInt64 = 90_004) -> AppleFrameArrival? {
        AppleFrameArrival(receiveMs: receive, enqueueMs: enqueue, callbackMs: callback,
                          callbackNs: 500_000, hostTenthsMs: host)
    }

    private func timing(_ host: UInt16 = 25) throws -> AppleFrameTiming {
        AppleFrameTiming(arrival: try XCTUnwrap(arrival(host)), submitNs: 1_000_000, outputNs: 3_750_000)
    }

    func testIndependentEpochsAndOnlyConfirmedFramesContribute() throws {
        var metrics = AppleStreamMetrics()
        XCTAssertNil(metrics.take(nowMs: 100, rttMs: nil))
        metrics.decode(nanoseconds: 900_000_000)
        metrics.present(try timing(), at: 6_000_000)
        metrics.present()
        let window = try XCTUnwrap(metrics.take(nowMs: 1100, rttMs: 11))
        let latency = try XCTUnwrap(window.latency)
        XCTAssertEqual(window.rendered, 2)
        XCTAssertEqual(latency.samples, 1)
        XCTAssertEqual(latency.assemblyMs, 3)
        XCTAssertEqual(latency.queueMs, 1.5)
        XCTAssertEqual(latency.decodeMs, 2.75)
        XCTAssertEqual(latency.displayMs, 2.25)
        XCTAssertEqual(latency.clientMs, 9.5)
        XCTAssertEqual(latency.estimatedVideoMs, 17.5)
        XCTAssertTrue(latency.text.contains("client_ms=9.50"))
        XCTAssertEqual(try JSONDecoder().decode(AppleVideoLatency.self, from: JSONEncoder().encode(latency)), latency)
        XCTAssertNil(try XCTUnwrap(metrics.take(nowMs: 2100, rttMs: 11)).latency)
    }

    func testEstimateRequiresMatchingHostTelemetryAndPositiveRTT() throws {
        var accumulator = AppleLatencyAccumulator()
        accumulator.present(try timing(0), at: 16_000_000)
        accumulator.present(try timing(.max), at: 16_000_000)
        let partial = try XCTUnwrap(accumulator.summary(rttMs: 40))
        XCTAssertNil(partial.hostMs)
        XCTAssertNil(partial.estimatedVideoMs)
        XCTAssertTrue(partial.text.contains("estimated_video_ms=-"))
        accumulator.present(try timing(25), at: 6_000_000)
        XCTAssertNil(accumulator.summary(rttMs: nil)?.estimatedVideoMs)
        XCTAssertNil(accumulator.summary(rttMs: 0)?.estimatedVideoMs)
        let mixed = try XCTUnwrap(accumulator.summary(rttMs: 12))
        XCTAssertEqual(mixed.samples, 3)
        XCTAssertEqual(mixed.hostSamples, 1)
        XCTAssertEqual(mixed.hostMs, 2.5)
        XCTAssertEqual(mixed.clientMs, (19.5 * 2 + 9.5) / 3, accuracy: 0.0001)
        XCTAssertEqual(mixed.estimatedVideoMs, 18)
    }

    func testClientP95UsesNearestRankOnAllConfirmedFramesOrIsOmitted() throws {
        var accumulator = AppleLatencyAccumulator()
        // Reverse order, one host sample and a single large spike.
        accumulator.present(try timing(), at: 200_000_000)
        for ms in (5...22).reversed() {
            accumulator.present(try timing(0), at: UInt64(ms) * 1_000_000)
        }
        XCTAssertNil(accumulator.summary(rttMs: 6)?.clientP95Ms)
        accumulator.present(try timing(0), at: 4_000_000)
        let sample = try XCTUnwrap(accumulator.summary(rttMs: nil))
        XCTAssertEqual(sample.clientP95Ms, 25.5)
        XCTAssertTrue(sample.text.contains("client_p95_ms=25.50"))
        // At n=21 the second largest sample is still the 95th percentile.
        accumulator.present(try timing(0), at: 24_000_000)
        XCTAssertEqual(accumulator.summary(rttMs: nil)?.clientP95Ms, 27.5)
        for _ in 22...1025 { accumulator.present(try timing(), at: 6_000_000) }
        let overflow = try XCTUnwrap(accumulator.summary(rttMs: nil))
        XCTAssertEqual(overflow.samples, 1025)
        XCTAssertNil(overflow.clientP95Ms)
    }

    func testRejectsMissingBackwardOrStaleIntervals() throws {
        XCTAssertNil(arrival(receive: 0))
        XCTAssertNil(arrival(enqueue: 89_999))
        XCTAssertNil(arrival(callback: 90_002))
        XCTAssertNil(arrival(callback: .max))
        var accumulator = AppleLatencyAccumulator()
        accumulator.present(try timing(), at: 3_749_999)
        accumulator.present(try timing(), at: .max)
        let valid = try XCTUnwrap(arrival())
        accumulator.present(AppleFrameTiming(arrival: valid, submitNs: 0, outputNs: 3), at: 4)
        accumulator.present(AppleFrameTiming(arrival: valid, submitNs: 1_000_000, outputNs: 999_999), at: 2_000_000)
        XCTAssertNil(accumulator.summary(rttMs: 5))
    }

    func testSequenceDiscontinuityAndLongGapsDiscardLatency() throws {
        var metrics = AppleStreamMetrics()
        _ = metrics.take(nowMs: 0, rttMs: nil)
        metrics.receive(number: 1, bytes: 10)
        metrics.present(try timing(), at: 4_000_000)
        metrics.receive(number: 1_000, bytes: 10)
        XCTAssertNil(metrics.take(nowMs: 1000, rttMs: 20))
        XCTAssertNil(try XCTUnwrap(metrics.take(nowMs: 2000, rttMs: 20)).latency)
        metrics.present(try timing(), at: 4_000_000)
        XCTAssertNil(metrics.take(nowMs: 5000, rttMs: 20))
        XCTAssertNil(try XCTUnwrap(metrics.take(nowMs: 6000, rttMs: 20)).latency)
    }
}
