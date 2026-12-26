// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import XCTest

final class AppleLANLaunchTests: XCTestCase {
    private let minimal = """
    {"address":"192.168.1.8","rtsp_url":"rtspenc://192.168.1.8:48010",
     "aes_key_hex":"00112233445566778899AaBbCcDdEeFf","aes_iv_u32":4294967295}
    """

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

    func testRustLaunchPreservesHostCapabilitiesButOnlyOffersH264() throws {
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
