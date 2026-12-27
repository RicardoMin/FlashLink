// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest

final class AppleVideoPreferencesTests: XCTestCase {
    func testExactDecimalRateAndKeyboardSeparators() {
        for (input, kbps) in [(".5", 500), ("0,501", 501), ("12.345", 12_345), (" 150.000 ", 150_000)] {
            XCTAssertEqual(AppleVideoPreferences.parseMbps(input), kbps)
        }
        for value in ["", ".", "-1", "0.499", "150.001", "12..0", "1,0.0", "3.0001", "1e2", "100000000000000"] {
            XCTAssertNil(AppleVideoPreferences.parseMbps(value))
        }
        for kbps in [500, 501, 999, 10_000, 15_025, 30_200, 90_111, 150_000] {
            XCTAssertEqual(AppleVideoPreferences.parseMbps(AppleVideoPreferences.mbps(kbps)), kbps)
        }
    }

    func testProfileStorageValidatesAndMigratesWithoutLosingOldRates() throws {
        for legacy in AppleLANQuality.allCases {
            let old = AppleVideoPreferences(stored: nil, legacy: legacy)
            XCTAssertEqual(old.profile, legacy.video)
            XCTAssertFalse(old.fitDisplay)
            XCTAssertFalse(old.automaticBitrate)
        }
        var next = AppleVideoPreferences(stored: nil, legacy: nil)
        XCTAssertTrue(next.fitDisplay)
        next.automaticBitrate = true
        let data = try JSONEncoder().encode(next)
        XCTAssertEqual(AppleVideoPreferences(stored: data, legacy: .economy), next)
        let invalid = String(decoding: data, as: UTF8.self).replacingOccurrences(of: "20000", with: "150001")
        XCTAssertEqual(AppleVideoPreferences(stored: Data(invalid.utf8), legacy: .clarity).profile,
                       AppleLANQuality.clarity.video)
    }

    func testAutomaticWindowFitsAnIPhoneOrTabletWithoutChangingBitrateOrFps() {
        let choice = AppleVideoPreferences(stored: nil, legacy: nil)
        let phone = choice.resolved(in: .init(width: 1170, height: 2532))
        let tablet = choice.resolved(in: .init(width: 2048, height: 1536))
        XCTAssertEqual(phone.profile.size, .init(width: 1920, height: 1080))
        XCTAssertEqual(tablet.profile.size, .init(width: 2048, height: 1536))
        XCTAssertEqual(tablet.profile.fps, 60)
        XCTAssertEqual(phone.profile.bitrateKbps, 20_000)
        XCTAssertEqual(choice.resolved(in: .init(width: 0, height: 0)).profile.size,
                       .init(width: 1280, height: 720))
    }
}
