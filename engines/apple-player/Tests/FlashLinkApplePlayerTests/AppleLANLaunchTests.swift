// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import XCTest

final class AppleLANLaunchTests: XCTestCase {
    private let minimal = """
    {"address":"192.168.1.8","rtsp_url":"rtspenc://192.168.1.8:48010",
     "aes_key_hex":"00112233445566778899AaBbCcDdEeFf","aes_iv_u32":4294967295}
    """

    private let tunnel = """
    {"address":"127.0.0.1","rtsp_url":"rtspenc://127.0.0.1:48010",
     "wan":true,"local_base":47000,"remote_base":47989,"port_offset":-989,
     "width":1920,"height":1080,"fps":60,"bitrate_kbps":15000,
     "aes_key_hex":"00112233445566778899AaBbCcDdEeFf","aes_iv_u32":123}
    """

    func testNativeAddressOnlyEntersExplicitPairedLaunchAndMayNotRedirectThePlayer() throws {
        for address in ["192.0.2.44", "2001:db8::10"] {
            let host = address.contains(":") ? "[\(address)]" : address
            let packet = """
                {"wan":true,"native":true,"native_base":47989,"address":"\(address)",
                 "rtsp_url":"rtspenc://\(host):48010","audio_capability":2,
                 "aes_key_hex":"00112233445566778899AaBbCcDdEeFf","aes_iv_u32":1}
                """
            func decode(_ wire: String) throws -> AppleLANLaunch {
                try AppleLANLaunch(data: Data(wire.utf8), wan: true, allowNative: true)
            }
            XCTAssertThrowsError(try AppleLANLaunch(data: Data(packet.utf8), wan: true))
            XCTAssertThrowsError(try AppleLANLaunch(json: packet))
            let result = try decode(packet)
            XCTAssertEqual(result.path, "ip")
            XCTAssertTrue(result.native)
            XCTAssertEqual(result.audioCapability, 2)
            let parameters = result.parameters(attemptId: 1)
            XCTAssertEqual(parameters.streamingMode, .remote)
            XCTAssertEqual(parameters.packetSize, 1024)
            XCTAssertEqual(parameters.address, address)
            XCTAssertEqual(parameters.rtspSessionURL, "rtspenc://\(host):48010")
            XCTAssertThrowsError(try result.validateRoute(mode: .relay, forceRelay: false))
            XCTAssertThrowsError(try result.validateRoute(mode: .auto, forceRelay: true))
            for (before, after) in [
                ("//\(host)", "//192.0.2.111"), ("48010", "48011"),
                (address, "127.0.0.1"), (address, "169.254.1.1"), (address, "example.org"),
                ("\"native\":true", "\"native\":true,\"relay\":false"), ("47989", "1")
            ] { XCTAssertThrowsError(try decode(packet.replacingOccurrences(of: before, with: after))) }
        }
    }

    func testFixedQUICRequiresExactSelectionWithoutRelayAndTimingsAreBounded() throws {
        func fixed(_ fields: String) throws -> AppleLANLaunch {
            try AppleLANLaunch(data: Data(tunnel.replacingOccurrences(of: "\"wan\":true",
                with: "\"wan\":true,\"fixed\":true,\(fields)").utf8), wan: true)
        }
        let result = try fixed("\"quic_ms\":82")
        XCTAssertEqual(result.path, "direct_udp")
        XCTAssertEqual(result.quicMs, 82)
        XCTAssertNil(result.iceMs)
        XCTAssertNoThrow(try result.validateRoute(mode: .direct, forceRelay: false, expectedFixed: true))
        XCTAssertThrowsError(try result.validateRoute(mode: .direct, forceRelay: false))
        for fields in ["\"relay\":true","\"relay_available\":true","\"ice_ms\":-1","\"audio_capability\":3"] {
            XCTAssertThrowsError(try fixed(fields))
        }
    }

    func testExplicitWANLaunchMapsOnlyTheRTSPPortAndKeepsMediaOffset() throws {
        let host = AppleDiscoveredHost(
            id: String(repeating: "a", count: 64), name: "PC", address: "192.168.1.8", port: 47989
        )
        for (scheme, local) in [("rtspenc", 47000), ("rtsp", 47989), ("rtspenc", 65514)] {
            let json = tunnel.replacingOccurrences(of: "rtspenc:", with: "\(scheme):")
                .replacingOccurrences(of: "47000", with: String(local))
                .replacingOccurrences(of: "-989", with: String(local - 47989))
            let data = Data(json.utf8)
            let launch = try AppleLANConnector.verifiedLaunch(data: data, host: host, settings: .init(), wan: true)
            XCTAssertTrue(launch.isWAN)
            let parameters = launch.parameters(attemptId: 1)
            XCTAssertEqual(parameters.address, "127.0.0.1")
            XCTAssertEqual(parameters.rtspSessionURL, "\(scheme)://127.0.0.1:\(local + 21)")
            XCTAssertEqual(parameters.portOffset, Int32(local - 47989))
            XCTAssertEqual(parameters.packetSize, 1024)
            XCTAssertEqual(parameters.streamingMode, .remote)
            XCTAssertNoThrow(try parameters.validate())
            XCTAssertThrowsError(try AppleLANLaunch(json: json))
            XCTAssertThrowsError(try AppleLANConnector.verifiedLaunch(data: data, host: host, settings: .init()))
            XCTAssertThrowsError(try AppleLANConnector.verifiedLaunch(
                data: data, host: host, settings: .init(quality: .economy), wan: true
            ))
        }
    }

    func testRelayResultMustMatchTheRequestedRouteAndCannotOfferItselfAsBackup() throws {
        func launch(_ relay: Bool, _ backup: Bool) throws -> AppleLANLaunch {
            let json = tunnel.replacingOccurrences(
                of: #""wan":true"#, with: #""wan":true,"relay":\#(relay),"relay_available":\#(backup)"#
            )
            return try AppleLANLaunch(data: Data(json.utf8), wan: true)
        }
        let relay = try launch(true, false)
        XCTAssertTrue(relay.isRelay)
        XCTAssertFalse(relay.relayAvailable)
        XCTAssertNoThrow(try relay.validateRoute(mode: .auto, forceRelay: true))
        XCTAssertNoThrow(try relay.validateRoute(mode: .relay, forceRelay: false))
        XCTAssertThrowsError(try relay.validateRoute(mode: .direct, forceRelay: false))
        let direct = try launch(false, true)
        XCTAssertNoThrow(try direct.validateRoute(mode: .auto, forceRelay: false))
        XCTAssertThrowsError(try direct.validateRoute(mode: .auto, forceRelay: true))
        XCTAssertThrowsError(try direct.validateRoute(mode: .relay, forceRelay: false))
        XCTAssertThrowsError(try direct.validateRoute(mode: .direct, forceRelay: false))
        XCTAssertThrowsError(try launch(true, true))
        XCTAssertThrowsError(try AppleLANLaunch(json: minimal.replacingOccurrences(
            of: "{", with: #"{"relay":true,"#
        )))
    }

    func testWANRejectsLANResponsesAndMismatchedTunnelEndpoints() {
        XCTAssertThrowsError(try AppleLANLaunch(data: Data(minimal.utf8), wan: true))
        for (before, after) in [
            ("true", "false"), (#""wan":true,"#, ""), ("127.0.0.1", "127.0.0.2"),
            ("127.0.0.1", "192.168.1.8"), ("rtspenc:", "https:"),
            ("48010", "47021"), ("48010", "48010/session"), ("48010", "48010?x=1"),
            (#""port_offset":-989,"#, ""), ("-989", "989"), ("47000", "65536"),
            ("47000", "null"), ("47989", "null")
        ] {
            let data = Data(tunnel.replacingOccurrences(of: before, with: after).utf8)
            XCTAssertThrowsError(try AppleLANLaunch(data: data, wan: true))
        }
        for local in [1031, 65515] {
            let json = tunnel.replacingOccurrences(of: "47000", with: String(local))
                .replacingOccurrences(of: "-989", with: String(local - 47989))
            XCTAssertThrowsError(try AppleLANLaunch(data: Data(json.utf8), wan: true))
        }
    }

    func testWindowsPayloadAndBigEndianIV() throws {
        let json = """
        {"watch_direct":false,"address":"172.16.0.12","rtsp_url":"rtsp://172.16.0.12:51021/session",
         "port_offset":0,"app_version":"7.1.431.-1","gfe_version":"3.23.0.74",
         "server_codec_mode_support":259,"width":1280,"height":720,"fps":30,"bitrate_kbps":8000,
         "aes_key_hex":"00112233445566778899AABBCCDDEEFF","aes_iv_u32":305419896,
         "host_name":"工作电脑","route_label":"局域网","scale_mode":"fit","dark":false}
        """
        let launch = try AppleLANLaunch(json: json)
        let parameters = launch.parameters(attemptId: UInt64.max)
        XCTAssertEqual(launch.address, "172.16.0.12")
        XCTAssertEqual(parameters.address, launch.address)
        XCTAssertEqual(parameters.attemptId, UInt64.max)
        XCTAssertEqual(parameters.rtspSessionURL, "rtsp://172.16.0.12:51021/session")
        XCTAssertEqual(parameters.portOffset, 0)
        XCTAssertEqual(parameters.serverCodecModeSupport, 259)
        XCTAssertEqual([parameters.width, parameters.height, parameters.fps, parameters.bitrateKbps],
                       [1280, 720, 30, 8000])
        XCTAssertEqual(parameters.remoteInputAesIv, Data([0x12, 0x34, 0x56, 0x78]) + Data(repeating: 0, count: 12))
        XCTAssertEqual(parameters.remoteInputAesKey, Data((0...15).map { UInt8($0 * 17) }))
        XCTAssertNoThrow(try parameters.validate())
    }

    func testMinimalEncryptedLaunchUsesWindowsDefaults() throws {
        let launch = try AppleLANLaunch(json: minimal)
        let parameters = launch.parameters(attemptId: 42)
        XCTAssertEqual(parameters.attemptId, 42)
        XCTAssertEqual(parameters.rtspSessionURL, "rtspenc://192.168.1.8:48010")
        XCTAssertEqual(parameters.appVersion, "7.1.431.-1")
        XCTAssertEqual(parameters.gfeVersion, "3.23.0.74")
        XCTAssertEqual(parameters.serverCodecModeSupport, 0x03)
        XCTAssertEqual(parameters.codec, .h264)
        XCTAssertEqual(parameters.packetSize, 1392)
        XCTAssertEqual([parameters.width, parameters.height, parameters.fps, parameters.bitrateKbps],
                       [1920, 1080, 60, 15_000])
        XCTAssertEqual(parameters.remoteInputAesIv.prefix(4), Data(repeating: 255, count: 4))
        XCTAssertThrowsError(try launch.parameters(attemptId: 0).validate())
        XCTAssertFalse(String(reflecting: launch).contains("00112233"))
        XCTAssertEqual(Mirror(reflecting: launch).children.count, 0)
    }

    func testAutomaticCodecRequiresBothHardwareAndMainOnLANAndWAN() throws {
        for wan in [false, true] {
            for (mask, offered) in [(0x01, false), (0x03, false), (0x201, false),
                                    (0x301, true), (0x101, true), (0x30001, false)] {
                let json = (wan ? tunnel : minimal).replacingOccurrences(
                    of: "{\"address\"", with: "{\"server_codec_mode_support\":\(mask),\"address\""
                )
                let launch = try AppleLANLaunch(data: Data(json.utf8), wan: wan)
                for hardware in [false, true] {
                    for choice in [AppleVideoCodecPreference.h264, .automatic] {
                        let useHEVC = offered && hardware && choice == .automatic
                        let config = launch.parameters(attemptId: 5, preference: choice,
                                                       hardwareHEVC: hardware, display: .init(maximumFPS: 120))
                        XCTAssertEqual(config.supportedVideoFormats, useHEVC ? 0x101 : 1)
                        XCTAssertEqual(config.codec, useHEVC ? .hevc : .h264)
                        XCTAssertEqual(config.serverCodecModeSupport, Int32(mask))
                        XCTAssertEqual(config.clientRefreshRateX100, 12_000)
                        XCTAssertEqual(config.fps, 60)
                        XCTAssertEqual(config.portOffset, wan ? -989 : 0)
                        XCTAssertEqual(config.attemptId, 5)
                    }
                }
            }
        }
        XCTAssertEqual(AppleVideoCodec(limelightVideoFormat: 0x100), .hevc)
        XCTAssertEqual(AppleVideoCodec(limelightVideoFormat: 1), .h264)
        for invalid: Int32 in [-1, 0, 2, 0x101, 0x200, 0x1000] {
            XCTAssertNil(AppleVideoCodec(limelightVideoFormat: invalid))
        }
    }

    func testStandaloneLaunchPreservesHostCapabilitiesButOnlyOffersH264() throws {
        // lan_ffi::prepare omits port_offset and watch_direct for a real LAN route.
        let data = Data("""
        {"address":"10.1.2.3","rtsp_url":"rtspenc://10.1.2.3:65535",
         "app_version":"7.1.431.-1","gfe_version":"3.23.0.74","server_codec_mode_support":197377,
         "width":1920,"height":1080,"fps":60,"bitrate_kbps":15000,
         "aes_key_hex":"FEEDC0DE0123456789ABCDEF01234567","aes_iv_u32":0}
        """.utf8)
        let parameters = try AppleLANLaunch(data: data).parameters(attemptId: 7)
        XCTAssertEqual(parameters.rtspSessionURL, "rtspenc://10.1.2.3:65535")
        XCTAssertEqual(parameters.serverCodecModeSupport, 0x30301)
        XCTAssertEqual(parameters.codec.limelightFormatMask, 0x0001)
        XCTAssertEqual(parameters.portOffset, 0)
        XCTAssertEqual(parameters.encryptionFlags, UInt32.max)
        XCTAssertEqual(parameters.remoteInputAesIv, Data(repeating: 0, count: 16))
    }

    func testRejectsNonLANAndMalformedRTSPWithoutRewriting() {
        for address in ["localhost", "127.0.0.1", "8.8.8.8", "172.32.1.2", "192.168.1.256",
                        "192.168.01.1", "192.168.1.2:48010", "192.168.1.2\\u0000", "::1"] {
            XCTAssertThrowsError(try AppleLANLaunch(json: minimal.replacingOccurrences(of: "192.168.1.8", with: address)))
        }
        for url in ["rtsp://192.168.1.9:48010", "rtsp://192.168.1.8:", "rtsp://192.168.1.8:65536",
                    "rtsp://192.168.1.8:80", "rtsp://192.168.1.8:48010?key=1", "rtsp://192.168.1.8:48010\\r\\n",
                    "rtsps://192.168.1.8:48010", "rtsp://user@192.168.1.8:48010", "rtsp://192.168.1.8:1:48010"] {
            let invalid = minimal.replacingOccurrences(of: "rtspenc://192.168.1.8:48010", with: url)
            XCTAssertThrowsError(try AppleLANLaunch(json: invalid))
        }
    }

    func testRejectsOverflowUnsupportedStreamAndTunnel() {
        for value in ["-1", "4294967296", "true", "null", "9.25", "1e100", "\"1\""] {
            XCTAssertThrowsError(try AppleLANLaunch(json: minimal.replacingOccurrences(of: "4294967295", with: value)))
        }
        for field in ["\"port_offset\":1", "\"port_offset\":-3", "\"watch_direct\":true",
                      "\"wan\":true", "\"local_base\":47989", "\"remote_base\":47989",
                      "\"width\":2147483648", "\"height\":0", "\"fps\":24", "\"bitrate_kbps\":80001",
                      "\"server_codec_mode_support\":2", "\"server_codec_mode_support\":-1",
                      "\"app_version\":\"7.1.431.0\"", "\"gfe_version\":\"3.23.0.74\\u0000\""] {
            XCTAssertThrowsError(try AppleLANLaunch(json: minimal.replacingOccurrences(of: "}", with: ",\(field)}")))
        }
    }

    func testInvalidInputNeverEchoesSource() {
        for value in ["invalid", "+12233445566778899aabbccddeeff00", "00112233445566778899aabbccddeefg",
                      String(repeating: "F", count: 8192)] {
            let invalid = minimal.replacingOccurrences(of: "00112233445566778899AaBbCcDdEeFf", with: value)
            XCTAssertThrowsError(try AppleLANLaunch(json: invalid)) { error in
                XCTAssertFalse(error.localizedDescription.contains(value))
                XCTAssertFalse(error.localizedDescription.contains("192.168.1.8"))
            }
        }
    }
}
