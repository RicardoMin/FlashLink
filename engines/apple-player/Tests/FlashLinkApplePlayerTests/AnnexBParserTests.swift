// SPDX-License-Identifier: GPL-3.0-only

import CoreMedia
@testable import FlashLinkApplePlayer
import Foundation
import XCTest

final class AnnexBParserTests: XCTestCase {
    func testParsesH264MixedStartCodesAndBuildsLengthPrefixedPayload() {
        // AUD (9, skipped) + SPS (7) + PPS (8) + IDR slice (5) using mixed 3-byte and 4-byte start codes.
        let aud: [UInt8] = [0x09, 0x10]
        let sps: [UInt8] = [0x67, 0x42, 0xC0, 0x1E]
        let pps: [UInt8] = [0x68, 0xCE, 0x3C, 0x80]
        let idr: [UInt8] = [0x65, 0x88, 0x84, 0x21, 0xA0]

        var stream = Data()
        stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01] + aud)
        stream.append(contentsOf: [0x00, 0x00, 0x01] + sps)
        stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01] + pps)
        stream.append(contentsOf: [0x00, 0x00, 0x01] + idr)

        let parsed = AnnexBParser.parse(annexB: stream, codec: .h264)
        XCTAssertTrue(parsed.hasParameterSets)
        XCTAssertTrue(parsed.containsKeyFrameSlice)
        XCTAssertEqual(parsed.sps, [Data(sps)])
        XCTAssertEqual(parsed.pps, [Data(pps)])
        XCTAssertEqual(parsed.sliceNALUs, [Data(idr)])

        let avcc = parsed.makeLengthPrefixedPayload()
        XCTAssertEqual(avcc.count, 4 + idr.count)
        XCTAssertEqual([UInt8](avcc.prefix(4)), [0x00, 0x00, 0x00, UInt8(idr.count)])
        XCTAssertEqual(Data(avcc.dropFirst(4)), Data(idr))
    }

    func testParsesHEVCParameterSetsAndKeyFrame() {
        // HEVC nal_unit_type = (byte0 >> 1) & 0x3F
        let vps: [UInt8] = [UInt8(32 << 1), 0x01, 0xAA]
        let sps: [UInt8] = [UInt8(33 << 1), 0x01, 0xBB, 0xCC]
        let pps: [UInt8] = [UInt8(34 << 1), 0x01, 0xDD]
        let idr: [UInt8] = [UInt8(19 << 1), 0x01, 0xEE, 0xFF]

        var stream = Data()
        stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01] + vps)
        stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01] + sps)
        stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01] + pps)
        stream.append(contentsOf: [0x00, 0x00, 0x00, 0x01] + idr)

        let parsed = AnnexBParser.parse(annexB: stream, codec: .hevc)
        XCTAssertTrue(parsed.hasParameterSets)
        XCTAssertTrue(parsed.containsKeyFrameSlice)
        XCTAssertEqual(parsed.vps, [Data(vps)])
        XCTAssertEqual(parsed.sps, [Data(sps)])
        XCTAssertEqual(parsed.pps, [Data(pps)])
        XCTAssertEqual(parsed.sliceNALUs, [Data(idr)])
    }

    func testOwnedDecodeBlockMatchesPublicParserAndOutlivesItsInput() throws {
        for codec in AppleVideoCodec.allCases {
            let sets: [[UInt8]] = codec == .hevc ? [[64, 1], [66, 1], [68, 1]] : [[0x67], [0x68]]
            let key: UInt8 = codec == .hevc ? 38 : 0x65
            let picture: [[UInt8]] = [[key, 1, 42], [2, 0, 0, 3, 1, 0xAB], [2] + [UInt8](repeating: 0xAB, count: 65537)]
            var input = Data([0x99, 0x99, 0x01])
            for (index, bytes) in (sets + picture).enumerated() {
                input.append(contentsOf: index.isMultiple(of: 2) ? [0, 0, 0, 1] : [0, 0, 1])
                input.append(contentsOf: bytes)
            }
            input.removeFirst(2)
            let parsed = AnnexBParser.parse(annexB: input, codec: codec, forDecoder: true)
            XCTAssertEqual(parsed, AnnexBParser.parse(annexB: input, codec: codec))
            XCTAssertEqual(parsed.sliceNALUs, picture.map { Data($0) })
            XCTAssertTrue(parsed.hasParameterSets)
            XCTAssertTrue(parsed.containsKeyFrameSlice)
            let block = try XCTUnwrap(VideoToolboxDecoder.makeOwnedBlock(slices: parsed.sliceNALUs))
            input.removeAll()
            var bytes = Data(count: CMBlockBufferGetDataLength(block))
            let count = bytes.count
            let status = bytes.withUnsafeMutableBytes { data in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: data.baseAddress!)
            }
            XCTAssertEqual(status, noErr)
            XCTAssertEqual(bytes, parsed.makeLengthPrefixedPayload())
        }
        XCTAssertNil(VideoToolboxDecoder.makeOwnedBlock(slices: []))
        XCTAssertNil(VideoToolboxDecoder.makeOwnedBlock(slices: [Data()]))
    }

    func testStartCodesAtBoundariesAndEscapedPayload() {
        let nalu = Data([0x45, 0, 0, 3, 1, 0, 1, 5])
        for prefix in [Data([0, 0, 1]), Data([0, 0, 0, 1])] {
            for next in [Data([0, 0, 1]), Data([0, 0, 0, 1])] {
                let bytes = prefix + next + nalu + prefix + nalu + next
                XCTAssertEqual(AnnexBParser.splitNALUs(bytes), [nalu, nalu])
                XCTAssertEqual(AnnexBParser.splitNALUs(prefix + Data([42])), [Data([42])])
            }
        }
    }

    func testEmptyOrGarbageDataReturnsEmptyAccessUnit() {
        XCTAssertTrue(AnnexBParser.splitNALUs(Data()).isEmpty)
        XCTAssertTrue(AnnexBParser.splitNALUs(Data([0xDE, 0xAD, 0xBE, 0xEF])).isEmpty)
        let parsed = AnnexBParser.parse(annexB: Data([0x12, 0x34, 0x56]), codec: .h264)
        XCTAssertFalse(parsed.hasParameterSets)
        XCTAssertTrue(parsed.sliceNALUs.isEmpty)
    }
}
