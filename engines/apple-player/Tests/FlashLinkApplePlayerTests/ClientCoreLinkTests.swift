// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import FlashLinkApplePlayer
import Foundation
import XCTest

final class ClientCoreLinkTests: XCTestCase {
    func testClientCoreBridgeABISelfCheckAndStageNames() {
        XCTAssertTrue(fl_core_abi_self_check())

        let rtspStage = String(cString: fl_core_get_stage_name(FL_STAGE_RTSP_HANDSHAKE))
        XCTAssertFalse(rtspStage.isEmpty)
        XCTAssertTrue(rtspStage.lowercased().contains("rtsp"))

        let videoStage = String(cString: fl_core_get_stage_name(FL_STAGE_VIDEO_STREAM_START))
        XCTAssertFalse(videoStage.isEmpty)
        XCTAssertNotEqual(videoStage, "unknown")
    }

    func testLaunchParametersHexKeyAndIvEncoding() throws {
        let key = try XCTUnwrap(AppleStreamLaunchParameters.decodeHex16("00112233445566778899aabbccddeeff"))
        XCTAssertEqual(key.count, 16)
        XCTAssertEqual(key.first, 0x00)
        XCTAssertEqual(key.last, 0xFF)

        XCTAssertNil(AppleStreamLaunchParameters.decodeHex16("short"))
        XCTAssertNil(AppleStreamLaunchParameters.decodeHex16("zzzzzzzzzzzzzzzzzzzzzzzzzzzzzzzz"))

        let iv = AppleStreamLaunchParameters.makeAesIv(rikeyId: 0x12345678)
        XCTAssertEqual(iv.count, 16)
        XCTAssertEqual([UInt8](iv.prefix(4)), [0x12, 0x34, 0x56, 0x78])
        XCTAssertEqual([UInt8](iv.dropFirst(4)), [UInt8](repeating: 0, count: 12))

        let valid = AppleStreamLaunchParameters(
            attemptId: 42,
            address: "192.168.1.50",
            remoteInputAesKey: key,
            remoteInputAesIv: iv
        )
        XCTAssertNoThrow(try valid.validate())
        XCTAssertEqual(valid.packetSize, 1392)
        XCTAssertEqual(valid.streamingMode, .auto)

        let loopback = AppleStreamLaunchParameters(
            attemptId: 43,
            address: "127.0.0.1",
            remoteInputAesKey: key,
            remoteInputAesIv: iv
        )
        XCTAssertEqual(loopback.packetSize, 1024)
        XCTAssertEqual(loopback.streamingMode, .remote)
    }

    func testLaunchParametersValidationRejectsInvalidInputs() {
        let validKey = Data(repeating: 0xAB, count: 16)
        let validIv = Data(repeating: 0x00, count: 16)

        var bad = AppleStreamLaunchParameters(attemptId: 0, address: "10.0.0.2", remoteInputAesKey: validKey, remoteInputAesIv: validIv)
        XCTAssertThrowsError(try bad.validate())

        bad.attemptId = 1
        bad.address = "   "
        XCTAssertThrowsError(try bad.validate())

        bad.address = "10.0.0.2"
        bad.remoteInputAesKey = Data([1, 2, 3])
        XCTAssertThrowsError(try bad.validate())
    }
}
