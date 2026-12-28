// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest

final class AppleStreamHealthTests: XCTestCase {
    private let loss = AppleVideoWindow.trace(missing: 12, poor: true)

    func testHandoffRequiresSustainedDeliveryLossAndLocalDecodeHeadroom() {
        let resets: [AppleVideoWindow?] = [
            nil, .trace(missing: 11, poor: true), .trace(missing: 12),
            .trace(missing: 12, rendered: 38, poor: true),
            .trace(missing: 12, poor: true, decodeMs: 801),
            .trace(missing: 56, poor: true),
            .init(durationMs: 999, received: 48, rendered: 48, missing: 12, videoKbps: 8_000,
                  rttMs: nil, poor: true, decodeMs: 0, decoded: 48),
            .init(durationMs: 2_501, received: 48, rendered: 48, missing: 12, videoKbps: 8_000,
                  rttMs: nil, poor: true, decodeMs: 0, decoded: 48),
            .init(durationMs: 1_000, received: 48, rendered: 48, missing: 12, videoKbps: 8_000,
                  rttMs: nil, poor: true, decodeMs: 0, decoded: 0)
        ]
        for invalid in resets {
            var health = AppleRelayHealth()
            for i in 1...16 {
                let ok = health.shouldSwitch(at: i * 1_000, window: i == 8 ? invalid : loss,
                                             fps: 60, eligible: true, adjusting: false)
                XCTAssertEqual(ok, i == 16)
            }
        }
    }

    func testHandoffAccountsFor120FPSOn60HzButStillRejectsDecoderOrPresenterBacklog() {
        for (decoded, presented, limit, expected) in [(96, 60, 60, true), (60, 60, 60, false),
                                                       (96, 47, 60, false), (96, 60, 120, false)] {
            var health = AppleRelayHealth()
            let window = AppleVideoWindow(durationMs: 1_000, received: 96, rendered: presented, missing: 24,
                                          videoKbps: 9_000, rttMs: 50, poor: true, decodeMs: 200,
                                          decoded: decoded, displayLimitFPS: limit)
            for i in 1...8 {
                let switchNow = health.shouldSwitch(at: i * 1_000, window: window, fps: 120,
                                                    eligible: true, adjusting: false)
                XCTAssertEqual(switchNow, expected && i == 8)
            }
        }
    }

    func testHandoffWaitsForAFullWindowAfterAutoWriteAndResetsOnGapsAndEdits() {
        var health = AppleRelayHealth()
        func observe(_ ms: Int, _ eligible: Bool = true, adjusting: Bool = false) -> Bool {
            health.shouldSwitch(at: ms, window: loss, fps: 60, eligible: eligible, adjusting: adjusting)
        }
        for i in 1...7 { XCTAssertFalse(observe(i * 1_000)) }
        XCTAssertFalse(observe(10_000))
        for i in 11...16 { XCTAssertFalse(observe(i * 1_000)) }
        XCTAssertFalse(observe(17_000, false))
        for i in 18...24 { XCTAssertFalse(observe(i * 1_000)) }
        XCTAssertFalse(observe(25_000, adjusting: true))
        health.automaticResult(at: 25_001)
        XCTAssertFalse(observe(26_000))
        XCTAssertTrue(observe(27_000))
    }

    func testStalledVideoGetsTwoSpacedProbesPerFreezeWithNoIdleDesktopLoop() {
        var recovery = AppleVideoRecovery()
        func probe(_ ms: Int64, _ shown: UInt64, _ received: UInt64, waiting: Bool = false) -> Bool {
            recovery.repair(at: ms, presented: shown, received: received, waitingForFrame: waiting) != nil
        }
        XCTAssertFalse(probe(0, 0, 0, waiting: true))
        XCTAssertFalse(probe(1_999, 0, 0, waiting: true))
        XCTAssertTrue(probe(2_000, 0, 0, waiting: true))
        XCTAssertFalse(probe(4_999, 0, 1, waiting: true))
        XCTAssertTrue(probe(5_000, 0, 1, waiting: true))
        XCTAssertFalse(probe(12_000, 0, 2, waiting: true))
        XCTAssertFalse(probe(13_000, 1, 2))
        XCTAssertFalse(probe(100_000, 1, 2))
        XCTAssertFalse(probe(100_500, 1, 3))
        XCTAssertFalse(probe(101_000, 1, 4))
        XCTAssertTrue(probe(102_500, 1, 5))
        XCTAssertFalse(probe(103_000, 1, 6))
        XCTAssertTrue(probe(105_000, 1, 7))
        XCTAssertFalse(probe(200_000, 1, 10))
    }

    func testOnlyContinuousTrafficAfterTwoProbesCanRebuildOnceWithoutARefreshLoop() {
        for scenario in ["active", "idle", "startup", "stutter", "suspended", "healthy"] {
            var health = AppleVideoRecovery()
            var actions: [Int] = []
            var repairs: [Int] = []
            for tick in 0...300 {
                let now = tick * 500 + (scenario == "suspended" ? (tick / 8) * 2_000 : 0)
                let shown = scenario == "healthy" ? tick : (scenario == "startup" ? 0 : 1)
                let rx = scenario == "idle" ? 1 : (scenario == "stutter" ? tick / 3 : tick)
                if let repair = health.repair(at: Int64(now), presented: UInt64(shown),
                                              received: UInt64(rx), waitingForFrame: shown == 0) {
                    actions.append(now)
                    if repair == .rebuildAtKeyframe { repairs.append(now) }
                }
            }
            XCTAssertEqual(repairs, scenario == "active" ? [8_000] : [], scenario)
            if scenario == "active" { XCTAssertEqual(actions, [2_000, 5_000, 8_000]) }
            if scenario == "idle" || scenario == "healthy" { XCTAssertTrue(actions.isEmpty, scenario) }
        }
    }

    func testManualRefreshDefersButDoesNotConsumeAnAutomaticRepair() {
        var health = AppleVideoRecovery()
        var rebuilds: [Int] = []
        for tick in 0...40 {
            let now = tick * 500
            if now == 7_500 { health.didRefreshManually(at: Int64(now)) }
            if health.repair(at: Int64(now), presented: 10, received: UInt64(10 + tick),
                             waitingForFrame: false) == .rebuildAtKeyframe {
                rebuilds.append(now)
            }
        }
        XCTAssertEqual(rebuilds, [9_500])
    }

    func testRepeatedFreezesRequireProgressAndCoolDownBetweenRebuilds() {
        var health = AppleVideoRecovery()
        var rebuilds: [Int] = []
        for i in 0...180 {
            let now = i * 500
            if health.repair(at: Int64(now), presented: i < 25 ? 1 : 2, received: UInt64(i),
                             waitingForFrame: false) == .rebuildAtKeyframe {
                rebuilds.append(now)
            }
        }
        XCTAssertEqual(rebuilds, [8_000, 68_000])
    }

    func testUnknownOrStaleRustSeatCannotReportWANFailure() {
        XCTAssertEqual(AppleWANPlaybackState.read(-1, -1), .unknown)
    }
}
