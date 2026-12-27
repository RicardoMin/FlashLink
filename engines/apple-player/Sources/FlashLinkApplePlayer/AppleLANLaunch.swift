// SPDX-License-Identifier: GPL-3.0-only

import Foundation
import Network

/// Ephemeral parameters from the Rust GameStream launch/resume (crates/client/src/lan_ffi.rs).
/// Keep this value only for the current attempt. Never persist or log the source JSON.
public struct AppleLANLaunch: Sendable, CustomStringConvertible, CustomReflectable {
    public let address: String
    let isWAN: Bool
    let isRelay: Bool
    let relayAvailable: Bool
    let fixed: Bool
    let native: Bool
    let audioCapability: Int?
    let iceMs: Int?
    let quicMs: Int?

    var path: String {
        if isRelay { return "personal_turn" }
        if fixed { return "direct_udp" }
        if native { return "ip" }
        return isWAN ? "ice_direct" : "lan"
    }
    private let template: AppleStreamLaunchParameters

    public var description: String { "AppleLANLaunch(<redacted>)" }
    public var customMirror: Mirror { Mirror(self, unlabeledChildren: EmptyCollection<Any>()) }

    public init(json: String) throws {
        guard json.utf8.count <= 8192 else { throw InvalidLaunch.json }
        try self.init(data: Data(json.utf8))
    }

    init(data: Data, expectedSettings: AppleLANStreamSettings? = nil, wan: Bool = false,
         allowNative: Bool = false) throws {
        // Bound the one-shot handoff and never forward Foundation errors containing input.
        guard data.count <= 8192,
              let payload = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw InvalidLaunch.json
        }
        // Only an explicit paired WAN request may consume a loopback handoff.
        guard (payload.wan ?? false) == wan, payload.watch_direct != true,
              wan || (payload.relay == nil && payload.relay_available == nil),
              !(payload.relay == true && payload.relay_available == true),
              payload.fixed != true || (wan && payload.relay != true && payload.relay_available != true),
              wan || (payload.ice_ms == nil && payload.quic_ms == nil),
              (0...2).contains(payload.audio_capability ?? 0),
              (payload.ice_ms ?? 0) >= 0, (payload.quic_ms ?? 0) >= 0 else {
            throw InvalidLaunch.address
        }
        let sessionURL: String
        native = payload.native == true
        guard native || payload.native_base == nil else { throw InvalidLaunch.address }
        if native {
            guard allowNative, wan, payload.fixed == nil, payload.relay == nil, payload.relay_available == nil,
                  payload.local_base == nil, payload.remote_base == nil, payload.port_offset == nil,
                  payload.ice_ms == nil, payload.quic_ms == nil,
                  let base = payload.native_base, (1032...65514).contains(base),
                  let host = Self.nativeHost(payload.address) else { throw InvalidLaunch.address }
            let scheme = payload.rtsp_url.hasPrefix("rtspenc:") ? "rtspenc" : "rtsp"
            guard payload.rtsp_url == "\(scheme)://\(host):\(Int(base) + 21)" else { throw InvalidLaunch.rtsp }
            sessionURL = payload.rtsp_url
        } else if wan {
            guard payload.address == "127.0.0.1",
                  let local = payload.local_base, let remote = payload.remote_base,
                  (1032...65514).contains(local), (1032...65514).contains(remote),
                  payload.port_offset == Int32(local) - Int32(remote) else {
                throw InvalidLaunch.address
            }
            let scheme = payload.rtsp_url.hasPrefix("rtspenc:") ? "rtspenc" : "rtsp"
            guard payload.rtsp_url == "\(scheme)://127.0.0.1:\(Int(remote) + 21)" else {
                throw InvalidLaunch.rtsp
            }
            // Connection.c reads RTSP directly. LiSetPortOffset only shifts
            // the remote SETUP ports for the media and control streams.
            sessionURL = "\(scheme)://127.0.0.1:\(Int(local) + 21)"
        } else {
            guard AppleLANDiscovery.isPrivateIPv4(payload.address),
                  payload.local_base == nil, payload.remote_base == nil,
                  (payload.port_offset ?? 0) == 0 else { throw InvalidLaunch.address }
            guard Self.isLocalRTSPURL(payload.rtsp_url, address: payload.address) else {
                throw InvalidLaunch.rtsp
            }
            sessionURL = payload.rtsp_url
        }
        guard payload.aes_key_hex.utf8.count == 32,
              payload.aes_key_hex.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let key = AppleStreamLaunchParameters.decodeHex16(payload.aes_key_hex) else {
            throw InvalidLaunch.key
        }

        // FFI replies must explicitly describe the complete requested mode.
        // Independent JSON consumers can still use the legacy defaults.
        if let settings = expectedSettings {
            guard payload.width == settings.width, payload.height == settings.height,
                  payload.fps == settings.fps, payload.bitrate_kbps == settings.bitrateKbps else {
                throw InvalidLaunch.video
            }
        }
        let width = payload.width ?? 1920
        let height = payload.height ?? 1080
        let fps = payload.fps ?? 60
        let bitrate = payload.bitrate_kbps ?? 15_000
        // Keep the conservative Windows bounds for standalone launch JSON.
        // A verified handoff already matched all four locally validated fields.
        if expectedSettings == nil && !((640...3840).contains(width) && (480...2160).contains(height)
            && [30, 60, 90, 120, 144].contains(fps) && (2000...80_000).contains(bitrate)) {
            throw InvalidLaunch.video
        }

        // Keep the complete server mask for RTSP. H.264 must remain
        // available as a fallback even when we also offer HEVC Main.
        let appVersion = payload.app_version ?? AppleStreamLaunchParameters.defaultSunshineAppVersion
        let gfeVersion = payload.gfe_version ?? "3.23.0.74"
        let codecs = payload.server_codec_mode_support ?? 0x03
        let h264Mode: Int32 = 0x00001 // SCM_H264 in engines/client-core/src/Limelight.h
        guard Self.isVersion(appVersion, sunshine: true), Self.isVersion(gfeVersion, sunshine: false),
              codecs > 0, codecs & h264Mode != 0 else {
            throw InvalidLaunch.host
        }
        address = payload.address
        isWAN = wan
        isRelay = payload.relay == true
        fixed = payload.fixed == true
        audioCapability = payload.audio_capability
        iceMs = payload.ice_ms
        quicMs = payload.quic_ms
        relayAvailable = payload.relay_available == true
        template = AppleStreamLaunchParameters(
            attemptId: 1, address: payload.address, appVersion: appVersion, gfeVersion: gfeVersion,
            rtspSessionURL: sessionURL, serverCodecModeSupport: codecs, portOffset: payload.port_offset ?? 0,
            width: width, height: height, fps: fps, bitrateKbps: bitrate,
            packetSize: native ? 1024 : nil, streamingMode: native ? .remote : nil,
            codec: .h264, remoteInputAesKey: key,
            remoteInputAesIv: AppleStreamLaunchParameters.makeAesIv(rikeyId: payload.aes_iv_u32)
        )
    }

    func validateRoute(mode: AppleWANSettings.Mode, forceRelay: Bool, expectedFixed: Bool = false) throws {
        guard isWAN, native || fixed == expectedFixed, mode != .direct || (!isRelay && !relayAvailable),
              !(forceRelay || mode == .relay) || isRelay else { throw LANFailure.protocolError }
    }

    /// Use only the attempt ID allocated by ApplePlayerSessionAdapter.
    public func parameters(attemptId: UInt64) -> AppleStreamLaunchParameters {
        parameters(attemptId: attemptId, preference: .h264, hardwareHEVC: false, display: .init())
    }

    // Resolve these local choices again for every fresh launch or resume.
    // Never infer HEVC from Main10, 4:4:4, or the legacy serverinfo default.
    func parameters(attemptId: UInt64, preference: AppleVideoCodecPreference,
                    hardwareHEVC: Bool, display: AppleDisplayCapabilities) -> AppleStreamLaunchParameters {
        var parameters = template
        parameters.attemptId = attemptId
        let hevcMain: Int32 = 0x00100 // SCM_HEVC in Limelight.h
        if preference == .automatic, hardwareHEVC, parameters.serverCodecModeSupport & hevcMain != 0 {
            parameters.codec = .hevc
        }
        parameters.clientRefreshRateX100 = display.clientRefreshRateX100
        return parameters
    }

    // The paired WAN handoff includes both tunnel bases. Windows-only UI fields are discarded.
    private struct Payload: Decodable {
        let address: String
        let rtsp_url: String
        let aes_key_hex: String
        let aes_iv_u32: UInt32
        let wan: Bool?
        let fixed: Bool?
        let native: Bool?
        let native_base: UInt16?
        let audio_capability: Int?
        let ice_ms: Int?
        let quic_ms: Int?
        let relay: Bool?
        let relay_available: Bool?
        let local_base: UInt16?
        let remote_base: UInt16?
        let port_offset: Int32?
        let watch_direct: Bool?
        let app_version: String?
        let gfe_version: String?
        let server_codec_mode_support: Int32?
        let width: Int32?
        let height: Int32?
        let fps: Int32?
        let bitrate_kbps: Int32?
    }

    /// Only a paired, explicitly configured handoff can reach this branch.
    /// Rust resolves the name once. The player receives a numeric endpoint.
    private static func nativeHost(_ address: String) -> String? {
        if let ip = IPv4Address(address) {
            let bytes = ip.rawValue
            guard !ip.isLoopback, !ip.isLinkLocal, !ip.isMulticast, bytes[0] != 0,
                  bytes.contains(where: { $0 != 255 }) else { return nil }
            return address
        }
        guard let ip = IPv6Address(address), !address.contains("%"), !ip.isLinkLocal, !ip.isLoopback,
              !ip.isMulticast, !ip.isIPv4Mapped, ip.rawValue.prefix(12).contains(where: { $0 != 0 })
        else { return nil }
        return "[\(address)]"
    }

    private static func isLocalRTSPURL(_ url: String, address: String) -> Bool {
        // The C core reads the port after the final colon and detects encryption
        // by literal scheme. Validate the original bytes without URL normalization.
        let parts = url.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "rtsp" || parts[0] == "rtspenc",
              parts[1] == "//" + address else { return false }
        let tail = parts[2].split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        guard let number = tail.first, let port = UInt16(number),
              port >= 1024, String(port) == number else { return false }
        return tail.count == 1 || tail[1].isEmpty || tail[1] == "session"
    }

    private static func isVersion(_ version: String, sunshine: Bool) -> Bool {
        let fields = version.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4 else { return false }
        // The C core's IS_SUNSHINE() checks for a negative fourth component.
        if sunshine {
            guard let suffix = Int32(fields[3]), suffix < 0, String(suffix) == fields[3] else { return false }
        }
        return fields.prefix(sunshine ? 3 : 4).allSatisfy { field in
            guard let value = UInt16(field) else { return false }
            return String(value) == field
        }
    }

    private enum InvalidLaunch: LocalizedError {
        case json, address, rtsp, key, video, host

        var errorDescription: String? {
            switch self {
            case .json: return "请检查会话 JSON 的格式、必填字段和数值范围。"
            case .address: return "会话地址或端口偏移与连接方式不符。"
            case .rtsp: return "RTSP 地址需指向同一台电脑，并包含有效的端口。"
            case .key: return "会话密钥应为 32 个十六进制字符。"
            case .video: return "分辨率、帧率或码率超出 Windows 直连设置范围。"
            case .host: return "请检查 Windows 主机版本和 H.264 支持。"
            }
        }
    }
}
