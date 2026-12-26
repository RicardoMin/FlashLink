// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import XCTest

final class AppleLANStreamSettingsTests: XCTestCase {
    private let host = AppleDiscoveredHost(
        id: String(repeating: "b", count: 64), name: "PC", address: "192.168.1.8", port: 47989
    )

    func testDefaultAndQualityPresets() {
        var settings = AppleLANStreamSettings()
        XCTAssertEqual(settings.quality, .balanced)
        XCTAssertTrue(settings.playLocalAudio)
        XCTAssertEqual(AppleLANQuality.allCases, [.economy, .balanced, .clarity])
        let presets: [(AppleLANQuality, [Int32])] = [
            (.economy, [1280, 720, 30, 5_000]),
            (.balanced, [1920, 1080, 60, 15_000]),
            (.clarity, [1920, 1080, 60, 30_000])
        ]
        settings.playLocalAudio = false
        for (quality, video) in presets {
            settings.quality = quality
            XCTAssertEqual([settings.width, settings.height, settings.fps, settings.bitrateKbps], video)
            XCTAssertFalse(settings.playLocalAudio)
        }
    }

    func testRequestUsesOnlyPresetAndWindowsAudioPreference() throws {
        for quality in AppleLANQuality.allCases {
            for audio in [true, false] {
                let settings = AppleLANStreamSettings(quality: quality, playLocalAudio: audio)
                let data = try AppleLANConnector.requestData(
                    host: host, pairing: true, device: "iPad", settings: settings
                )
                let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(request["id"] as? String, host.id)
                XCTAssertEqual(request["device_name"] as? String, "iPad")
                XCTAssertEqual(request["pairing"] as? Bool, true)
                let options = try XCTUnwrap(request["settings"] as? [String: Any])
                XCTAssertEqual(options.keys.sorted(), ["play_local_audio", "quality"])
                XCTAssertEqual(options["quality"] as? String, quality.rawValue)
                XCTAssertEqual(options["play_local_audio"] as? Bool, audio)
                let encoded = try JSONSerialization.data(withJSONObject: options)
                XCTAssertEqual(try JSONDecoder().decode(AppleLANStreamSettings.self, from: encoded), settings)
            }
        }
    }

    func testInvalidPreferencesAreRejected() {
        for json in [
            #"{"quality":"4k","play_local_audio":true}"#,
            #"{"quality":"balanced","play_local_audio":1}"#,
            #"{"quality":"clarity"}"#
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(AppleLANStreamSettings.self, from: Data(json.utf8)))
        }
    }

    func testPlayerReceivesOnlyTheNegotiatedProfile() throws {
        for quality in AppleLANQuality.allCases {
            let settings = AppleLANStreamSettings(quality: quality)
            let payload: [String: Any] = [
                "address": host.address, "rtsp_url": "rtspenc://192.168.1.8:48010",
                "aes_key_hex": "00112233445566778899AABBCCDDEEFF", "aes_iv_u32": 123,
                "width": settings.width, "height": settings.height, "fps": settings.fps,
                "bitrate_kbps": settings.bitrateKbps
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let launch = try AppleLANConnector.verifiedLaunch(data: data, host: host, settings: settings)
            let parameters = launch.parameters(attemptId: 42)
            XCTAssertEqual([parameters.width, parameters.height, parameters.fps, parameters.bitrateKbps],
                           [settings.width, settings.height, settings.fps, settings.bitrateKbps])
            XCTAssertNoThrow(try parameters.validate())
            let partial = try JSONSerialization.data(withJSONObject: payload.filter { $0.key != "fps" })
            XCTAssertThrowsError(try AppleLANConnector.verifiedLaunch(data: partial, host: host, settings: settings))
            for other in AppleLANQuality.allCases where other != quality {
                XCTAssertThrowsError(try AppleLANConnector.verifiedLaunch(
                    data: data, host: host, settings: .init(quality: other)
                ))
            }
        }
    }
}
