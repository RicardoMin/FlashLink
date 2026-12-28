// SPDX-License-Identifier: GPL-3.0-only

import Foundation

public struct ParsedAccessUnit: Sendable, Equatable {
    public let codec: AppleVideoCodec
    public let vps: [Data]
    public let sps: [Data]
    public let pps: [Data]
    public let sliceNALUs: [Data]
    public let containsKeyFrameSlice: Bool

    public var hasParameterSets: Bool {
        switch codec {
        case .h264:
            return !sps.isEmpty && !pps.isEmpty
        case .hevc:
            return !vps.isEmpty && !sps.isEmpty && !pps.isEmpty
        }
    }

    /// Converts parsed VCL/slice NALUs into 4-byte big-endian length-prefixed AVCC/HVCC payload
    /// suitable for CMBlockBuffer / CMSampleBuffer ingestion by VideoToolbox.
    public func makeLengthPrefixedPayload() -> Data {
        let totalLength = sliceNALUs.reduce(0) { $0 + 4 + $1.count }
        var output = Data()
        output.reserveCapacity(totalLength)
        for nalu in sliceNALUs {
            var lengthBE = UInt32(nalu.count).bigEndian
            withUnsafeBytes(of: &lengthBE) { output.append(contentsOf: $0) }
            output.append(nalu)
        }
        return output
    }
}

public enum AnnexBParser {
    /// Splits an Annex B elementary bitstream (`0x000001` or `0x00000001` start codes)
    /// into raw NALU payloads (start codes stripped).
    public static func splitNALUs(_ data: Data) -> [Data] {
        slices(in: data, shareStorage: false)
    }

    private static func slices(in data: Data, shareStorage: Bool) -> [Data] {
        guard data.count >= 4 else { return [] }
        return data.withUnsafeBytes { raw -> [Data] in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return [] }
            var result: [Data] = []
            var payload: Int?
            func append(until end: Int) {
                guard let payload, end > payload else { return }
                if shareStorage {
                    result.append(data[(data.startIndex + payload)..<(data.startIndex + end)])
                } else {
                    result.append(Data(bytes: base + payload, count: end - payload))
                }
            }

            // Search for the terminator of a three- or four-byte start code.
            // Never consume a zero from the preceding code or an emulation-
            // prevention sequence (00 00 03 01).
            var offset = 2
            while offset < raw.count,
                  let one = memchr(base + offset, 1, raw.count - offset) {
                let i = base.distance(to: one.assumingMemoryBound(to: UInt8.self))
                offset = i + 1
                guard base[i - 1] == 0, base[i - 2] == 0 else { continue }
                let long = i - 3 >= (payload ?? 0) && base[i - 3] == 0
                append(until: i - (long ? 3 : 2))
                payload = offset
                offset += 2
            }
            append(until: raw.count)
            return result
        }
    }

    public static func parse(annexB data: Data, codec: AppleVideoCodec) -> ParsedAccessUnit {
        parse(annexB: data, codec: codec, forDecoder: false)
    }

    // Decoder slices only live until the owned CMBlockBuffer has been
    // populated. Parameter sets outlive this frame, so detach those below.
    static func parse(annexB data: Data, codec: AppleVideoCodec, forDecoder: Bool) -> ParsedAccessUnit {
        let nalus = slices(in: data, shareStorage: forDecoder)
        func parameter(_ data: Data) -> Data {
            forDecoder ? data.subdata(in: data.startIndex..<data.endIndex) : data
        }
        var vps: [Data] = []
        var sps: [Data] = []
        var pps: [Data] = []
        var slices: [Data] = []
        var containsKeyFrame = false

        switch codec {
        case .h264:
            for nalu in nalus {
                guard let first = nalu.first else { continue }
                let nalType = first & 0x1F
                switch nalType {
                case 7: // SPS
                    sps.append(parameter(nalu))
                case 8: // PPS
                    pps.append(parameter(nalu))
                case 9: // Access Unit Delimiter — skip
                    continue
                case 5: // IDR slice
                    containsKeyFrame = true
                    slices.append(nalu)
                default:
                    slices.append(nalu)
                }
            }
        case .hevc:
            for nalu in nalus {
                guard let first = nalu.first else { continue }
                let nalType = (first >> 1) & 0x3F
                switch nalType {
                case 32: // VPS
                    vps.append(parameter(nalu))
                case 33: // SPS
                    sps.append(parameter(nalu))
                case 34: // PPS
                    pps.append(parameter(nalu))
                case 35: // AUD
                    continue
                case 19, 20, 21: // IDR_W_RADL, IDR_N_LP, CRA_NUT
                    containsKeyFrame = true
                    slices.append(nalu)
                default:
                    slices.append(nalu)
                }
            }
        }

        return ParsedAccessUnit(
            codec: codec,
            vps: vps,
            sps: sps,
            pps: pps,
            sliceNALUs: slices,
            containsKeyFrameSlice: containsKeyFrame
        )
    }
}
