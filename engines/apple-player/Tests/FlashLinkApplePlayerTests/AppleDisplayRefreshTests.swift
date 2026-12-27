// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest

final class AppleDisplayRefreshTests: XCTestCase {
    func testScreenAndSystemLimitsAreIndependentOfTheRemoteRate() {
        let normal = AppleDisplayCapabilities(maximumFPS: 120)
        XCTAssertEqual(normal.clientRefreshRateX100, 12_000)
        for fps in [0, 30, 45, 60] { XCTAssertNil(normal.preferredFPS(for: fps)) }
        for fps in [90, 120, 144, 165, 240] { XCTAssertEqual(normal.preferredFPS(for: fps), 120) }

        let cases: [(AppleDisplayCapabilities, Int?, AppleDisplayCapabilities.Limit)] = [
            (.init(), nil, .none),
            (.init(maximumFPS: -10), nil, .none),
            (.init(maximumFPS: 60), 60, .none),
            (.init(maximumFPS: 90), 90, .none),
            (.init(maximumFPS: 120, lowPower: true), 60, .lowPower),
            (.init(maximumFPS: 120, lowPower: true, hot: true), 60, .thermal),
            (.init(maximumFPS: 50, hot: true), 50, .thermal),
            (.init(maximumFPS: .max), 120, .none)
        ]
        for (screen, expected, limit) in cases {
            XCTAssertEqual(screen.preferredFPS(for: 120), expected)
            XCTAssertEqual(screen.clientRefreshRateX100, Int32((expected ?? 0) * 100))
            XCTAssertEqual(screen.limit, limit)
        }
    }

    func testDeliveredCadenceHandlesSwitchingAndDoesNotCountAStallAsRefreshes() {
        var samples = AppleDisplayCadence()
        XCTAssertNil(samples.record(at: 0))
        for i in 1..<120 { XCTAssertNil(samples.record(at: Double(i) / 120)) }
        XCTAssertEqual(samples.record(at: 1), 120)
        for i in 1..<60 { XCTAssertNil(samples.record(at: 1 + Double(i) / 60)) }
        XCTAssertEqual(samples.record(at: 2), 60)
        XCTAssertNil(samples.record(at: 15))
        XCTAssertNil(samples.record(at: .nan))
        XCTAssertNil(samples.record(at: 14))
        for i in 1..<80 { XCTAssertNil(samples.record(at: 14 + Double(i) / 80)) }
        XCTAssertEqual(samples.record(at: 15), 80)
    }
}
