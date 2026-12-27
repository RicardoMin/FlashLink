// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest

extension AppleVideoWindow {
    static func trace(missing: Int = 0, rtt: Int? = 30, rendered: Int? = nil,
                      kbps: Int = 10_000, poor: Bool = false, decodeMs: Int = 180) -> Self {
        Self(durationMs: 1_000, received: 60 - missing, rendered: rendered ?? (60 - missing),
             missing: missing, videoKbps: kbps, rttMs: rtt, poor: poor,
             decodeMs: decodeMs, decoded: 60 - missing)
    }
}

final class AppleAdaptiveBitrateTests: XCTestCase {
    func testWindowsConsumeEachFrameOnceAcrossWrapAndResetDiscontinuities() throws {
        var metrics = AppleStreamMetrics()
        XCTAssertNil(metrics.take(nowMs: 0, rttMs: nil))
        for i: Int32 in [-2, -1, 0, 2, 2] { metrics.receive(number: i, bytes: 125_000) }
        metrics.decode(nanoseconds: 5_000_000)
        metrics.present()
        XCTAssertNil(metrics.take(nowMs: 999, rttMs: nil))
        let first = try XCTUnwrap(metrics.take(nowMs: 1_000, rttMs: 90))
        XCTAssertEqual(first.receivedFPS, 4)
        XCTAssertEqual(first.missing, 1)
        XCTAssertEqual(first.renderedFPS, 1)
        XCTAssertEqual(first.videoKbps, 4_000)
        XCTAssertEqual(first.averageDecodeMs, 5)
        XCTAssertEqual(first.rttMs, 90)
        metrics.receive(number: 5, bytes: 10)
        XCTAssertEqual(metrics.take(nowMs: 2_000, rttMs: nil)?.missing, 2)
        metrics.receive(number: 1, bytes: 10)
        XCTAssertNil(metrics.take(nowMs: 3_000, rttMs: 10))
        XCTAssertNil(metrics.take(nowMs: 5_501, rttMs: 10))
        metrics.receive(number: 4_000, bytes: 10)
        XCTAssertEqual(metrics.take(nowMs: 6_501, rttMs: 10)?.missing, 0)
    }

    // Same 12 s overload, 50 ms SET latency and 180 s recovery vectors as
    // FlashLinkAdaptiveBitrateTest.recoveryTrace on Android.
    func testAndroidRecoveryTraces() {
        for (gap, first, full) in [(0, 8, 86), (9, 8, 137), (7, 9, 135), (4, 999, 999)] {
            var auto = AppleAdaptiveBitrate(ceiling: 40_000)
            auto.read(40_000, now: 0)
            var rates = [Int]()
            for second in -11...180 {
                let now = (second + 12) * 1_000
                let missing = second <= 0 ? 10 : (gap > 0 && second % gap == 0 ? 1 : 0)
                let window = AppleVideoWindow.trace(missing: missing, kbps: auto.confirmed / 2)
                if let next = auto.sample(window, fps: 60, now: now) {
                    auto.complete(next, now: now + 50)
                }
                if second >= 0 { rates.append(auto.confirmed) }
            }
            XCTAssertEqual(rates.first, 8_640)
            XCTAssertEqual(rates.firstIndex { $0 > 8_640 } ?? 999, first)
            XCTAssertEqual(rates.firstIndex(of: 40_000) ?? 999, full)
            XCTAssertEqual(auto.ceiling, 40_000)
            XCTAssertEqual(auto.cuts, 3)
        }
    }

    func testFailedHighRateProbeRollsBackAndWaitsAtLastStableRate() {
        var auto = AppleAdaptiveBitrate(ceiling: 40_000)
        auto.read(36_000, now: 0)
        var changes: [Int: Int] = [:]
        for second in 1...76 {
            let now = second * 1_000
            let loss = [11, 12].contains(second) ? 10 : 0
            if let target = auto.sample(.trace(missing: loss), fps: 60, now: now) {
                changes[second] = target
                auto.complete(target, now: now)
            }
        }
        XCTAssertEqual(changes, [8: 38_000, 12: 32_400, 20: 34_400, 28: 36_000, 76: 38_000])
        XCTAssertEqual(auto.reversals, 1)
    }

    func testRefreshCeilingOnlyDiscountsSuccessfullyDecodedSurplusFrames() {
        func window(decoded: Int, presented: Int) -> AppleVideoWindow {
            AppleVideoWindow(durationMs: 1_000, received: 180, rendered: presented, missing: 60,
                             videoKbps: 12_000, rttMs: 25, poor: false, decodeMs: 250, decoded: decoded,
                             displayLimitFPS: 60)
        }
        let smooth = window(decoded: 180, presented: 60)
        let delayed = window(decoded: 60, presented: 60)
        let stalled = window(decoded: 180, presented: 5)
        XCTAssertEqual(smooth.expectedPresentations, 60)
        XCTAssertEqual(smooth.renderedFPS, 60)
        XCTAssertEqual(smooth.receivedFPS, 180)
        XCTAssertEqual(delayed.expectedPresentations, 180)
        var auto = AppleAdaptiveBitrate(ceiling: 20_000)
        auto.read(20_000, now: 0)
        for (index, w) in [delayed, delayed, stalled, stalled, smooth].enumerated() {
            XCTAssertNil(auto.sample(w, fps: 240, now: (index + 1) * 1000))
        }
        XCTAssertEqual(auto.sample(smooth, fps: 240, now: 6_000), 12_000)
    }

    func testDecoderBacklogIdleDisplayAndPoorFlagAloneCannotCut() {
        var auto = AppleAdaptiveBitrate(ceiling: 20_000)
        auto.read(20_000, now: 0)
        var now = 0
        for window in [AppleVideoWindow.trace(missing: 10, rendered: 20),
                       .trace(missing: 10, decodeMs: 900), .trace(rtt: 90, kbps: 500), .trace(poor: true)] {
            for _ in 1...6 {
                now += 1_000
                XCTAssertNil(auto.sample(window, fps: 60, now: now))
            }
        }
        let loss = AppleVideoWindow.trace(missing: 10, rtt: nil)
        XCTAssertNil(auto.sample(loss, fps: 60, now: now + 1_000))
        XCTAssertNil(auto.sample(loss, fps: 60, now: now + 1_000))
        XCTAssertEqual(auto.sample(loss, fps: 60, now: now + 2_000), 12_000)
        XCTAssertNil(auto.sample(loss, fps: 60, now: now + 3_000))
        XCTAssertEqual(auto.confirmed, 20_000)
    }

    func testRelearnSlowerPathAndNeverUseStaleWindowForSecondCut() {
        var auto = AppleAdaptiveBitrate(ceiling: 20_000)
        auto.read(20_000, now: 0)
        XCTAssertNil(auto.sample(.trace(), fps: 60, now: 1_000))
        XCTAssertNil(auto.sample(.trace(rtt: 100), fps: 60, now: 2_000))
        XCTAssertNil(auto.sample(.trace(rtt: 100), fps: 60, now: 5_000))
        XCTAssertEqual(auto.sample(.trace(rtt: 100), fps: 60, now: 6_000), 12_000)
        auto.complete(12_000, now: 6_000)
        for second in 7...20 {
            XCTAssertNil(auto.sample(.trace(rtt: 100), fps: 60, now: second * 1_000))
        }
        XCTAssertEqual(auto.sample(.trace(rtt: 100), fps: 60, now: 21_000), 13_000)
    }

    func testRejectBackoffAndLowerLimit() {
        var auto = AppleAdaptiveBitrate(ceiling: 750)
        auto.read(750, now: 0)
        let loss = AppleVideoWindow.trace(missing: 10)
        XCTAssertNil(auto.sample(loss, fps: 60, now: 1_000))
        XCTAssertEqual(auto.sample(loss, fps: 60, now: 2_000), 500)
        auto.complete(750, now: 2_000)
        for second in 3...31 { XCTAssertNil(auto.sample(loss, fps: 60, now: second * 1_000)) }
        XCTAssertEqual(auto.sample(loss, fps: 60, now: 32_000), 500)
        auto.complete(500, now: 32_000)
        for second in 33...40 { XCTAssertNil(auto.sample(loss, fps: 60, now: second * 1_000)) }
        XCTAssertEqual(auto.cuts, 1)
    }
}
