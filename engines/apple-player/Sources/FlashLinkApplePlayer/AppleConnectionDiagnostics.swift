// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// A per-computer report, kept locally. The computer ID is the storage key,
/// never a report field. Persist only closed categories, dates and counters.
public struct AppleConnectionDiagnostics: Codable, Sendable {
    enum Event: String, Codable, Sendable {
        case smart, lan, pairing, wan, fallback, retry, bridgeRetry, relayRetry, connected, frame, recovered, background, foreground
        case lanUnavailable, lanAddressRetry, network, signal, offline, direct, relay, configuration, identity, revoked, authorization
        case audioInUse, audioUnavailable, storage, busy, desktop, invalid, cancelled, player, decode, noVideo
        case interrupted, degraded, expired, ended, timeout, stopped
        case noQUIC, signalAuth, signalCapabilities, rateLimit

        static func classify(_ error: Error) -> Event {
            if error is CancellationError { return .cancelled }
            if error is WANSettingsError { return .configuration }
            if error is AppleClientBeginError { return .busy }
            guard let failure = error as? LANFailure else { return .invalid }
            switch failure {
            case .lanUnreachable: return .lanUnavailable
            case .network: return .network
            case .identity: return .identity
            case .revoked: return .revoked
            case .authorization, .invalidPairCode, .alreadyPaired: return .authorization
            case .keychain, .corruptRecord, .missingRecord: return .storage
            case .busy: return .busy
            case .desktop: return .desktop
            case .wanOffline: return .offline
            case .wanSignalNetwork: return .signal
            case .wanDirect, .wanBackup: return .direct
            case .wanRelay, .wanRelaySetup: return .relay
            case .wanUnavailable: return .configuration
            case .wanNoQUIC: return .noQUIC
            case .wanSignalAuth: return .signalAuth
            case .wanSignalCapabilities: return .signalCapabilities
            case .wanRateLimit: return .rateLimit
            case .audioInUse: return .audioInUse
            case .audioUnavailable, .audioUnconfirmed: return .audioUnavailable
            case .invalid, .protocolError: return .invalid
            }
        }

        static func player(_ failure: PlayerFailureCategory) -> Event {
            switch failure {
            case .firstFrameDecodeFailed, .localDecodeFailed: return .decode
            case .noVideoTraffic, .noCompleteVideoFrame: return .noVideo
            case .wanTransportLost, .wanChannelEnded, .streamInterrupted: return .interrupted
            case .directPathDegraded: return .degraded
            case .remoteGracefulTermination: return .ended
            case .connectionFailed: return .player
            }
        }
    }

    enum Route: String, Codable, Sendable {
        case lan, ip, iceDirect = "ice_direct", fixed = "direct_udp", turn = "personal_turn"

        var title: String {
            switch self {
            case .lan: return "局域网"
            case .ip: return "指定地址直连"
            case .iceDirect: return "跨网直连"
            case .fixed: return "指定 QUIC 直连"
            case .turn: return "个人中继"
            }
        }
    }

    struct Step: Codable, Sendable {
        let ms: Int64
        let event: Event
        var route: Route?
        var ice: Int?
        var quic: Int?
        var audio: Int?

        var text: String {
            var line = "+\(ms)ms \(event.rawValue)"
            if let route { line += " path=\(route.rawValue)" }
            if let ice { line += " ice_ms=\(ice)" }
            if let quic { line += " quic_ms=\(quic)" }
            if let audio { line += " audio_capability=\(audio)" }
            return line
        }
    }

    /// Preserve the last playback separately. A subsequent failed connection
    /// has its own timeline and does not erase evidence of an earlier stream.
    struct Playback: Codable, Sendable {
        let started: Date
        let route: Route
        let recoveries: Int
        let presented: Int
        let dropped: Int
        let missing: Int?
        let rtt: Int?
        let kbps: Int?
        let refreshes: Int
        let rebuildRequests: Int?
        let audioErrors: Int
        // Optional so previous on-device diagnostics remain readable.
        let codec: AppleVideoCodec?
        let hardware: Bool?
        let launchFPS: Int?
        let preferredHz: Int?
        let callbackFPS: Int?
        let receivedFPS: Int?
        let presentedFPS: Int?
        let averageDecodeMs: Double?
        let latency: AppleVideoLatency?

        var text: String {
            var line = "last_playback path=\(route.rawValue) recoveries=\(recoveries) presented=\(presented)"
            line += " dropped=\(dropped) keyframe_requests=\(refreshes) audio_errors=\(audioErrors)"
            if let rebuildRequests { line += " rebuild_requests=\(rebuildRequests)" }
            if let missing { line += " last_window_missing=\(missing)" }
            if let rtt { line += " rtt_ms=\(rtt)" }
            if let kbps { line += " video_kbps=\(kbps)" }
            if let codec {
                line += " negotiated=\(codec.rawValue) hw=" + (hardware.map { $0 ? "yes" : "no" } ?? "unknown")
            }
            if let launchFPS { line += " launch_fps=\(launchFPS)" }
            if let preferredHz { line += " preferred_hz=\(preferredHz)" }
            if let callbackFPS { line += " callbacks_fps=\(callbackFPS)" }
            if let receivedFPS { line += " received_fps=\(receivedFPS)" }
            if let presentedFPS { line += " presented_fps=\(presentedFPS)" }
            if let averageDecodeMs { line += String(format: " avg_decode_ms=%.2f", averageDecodeMs) }
            if let latency { line += "\n" + latency.text }
            return line
        }
    }

    public let started: Date
    var steps: [Step] = []
    var playback: Playback?

    public var lastVideoLatency: AppleVideoLatency? { playback?.latency }
    public var lastPlaybackStarted: Date? { playback?.started }
    public var route: String? { steps.compactMap(\.route).last?.title }
    public var firstFrameMs: Int64? { steps.first { $0.event == .frame }?.ms }
    public var usedFallback: Bool { steps.contains { $0.event == .fallback } }
    public var triedNewLANAddress: Bool { steps.contains { $0.event == .lanAddressRetry } }

    public var result: String {
        switch steps.last?.event {
        case .identity: return "电脑身份不符，请核对 Windows 上的配对记录。"
        case .revoked, .authorization, .storage: return "请检查授权和本机配对记录。"
        case .offline: return "电脑不在线，请检查 Windows 被控端。"
        case .signal: return "信令连接失败，请检查网络和信令设置。"
        case .noQUIC: return LANFailure.wanNoQUIC.localizedDescription
        case .signalAuth: return LANFailure.wanSignalAuth.localizedDescription
        case .signalCapabilities: return LANFailure.wanSignalCapabilities.localizedDescription
        case .rateLimit: return LANFailure.wanRateLimit.localizedDescription
        case .lanUnavailable, .network: return "无法连接局域网，请检查地址和本地网络权限。"
        case .direct, .relay, .configuration: return "跨网连接失败，请核对直连地址、信令与中继设置。"
        case .audioUnavailable, .audioInUse: return "声音控制未确认，请检查电脑的声音设置和其他观看者。"
        case .expired, .interrupted: return "串流中断，请检查网络稳定性。"
        case .decode: return "解码失败，请降低画质后重试。"
        case .timeout, .noVideo: return "未能显示画面，请检查网络和电脑的显示器。"
        case .cancelled: return "已取消连接"
        case .stopped, .ended: return "串流已结束"
        case .frame, .recovered: return "已显示桌面"
        case .busy: return "播放器或电脑正忙"
        case .desktop: return "电脑未提供桌面"
        case .invalid, .player, .degraded: return "连接未完成"
        default: return "上次连接未记录结束状态"
        }
    }

    public var text: String {
        var lines = ["FlashLink Apple · connection"]
        lines += steps.map(\.text)
        if let playback {
            if playback.started != started { lines.append("previous_stream") }
            lines.append(playback.text)
        }
        return lines.joined(separator: "\n")
    }

    static func key(_ id: String) -> String { "flashlink.mobile.connection.v1." + id }

    public static func latest(for id: String, defaults: UserDefaults = .standard) -> Self? {
        guard LANKeychain.validID(id), let data = defaults.data(forKey: key(id)), data.count <= 32_768,
              let value = try? JSONDecoder().decode(Self.self, from: data),
              (1...64).contains(value.steps.count) else { return nil }
        return value
    }

    public static func clear(_ id: String, defaults: UserDefaults = .standard) {
        guard LANKeychain.validID(id) else { return }
        defaults.removeObject(forKey: key(id))
    }
}

/// The player checks request and attempt ownership before feeding this log.
/// Record the first steps and a rolling tail, including the terminal result.
@MainActor
final class AppleConnectionLog {
    typealias Record = AppleConnectionDiagnostics
    private let defaults: UserDefaults?
    private let id: String
    private let start: Int64
    private var mayPersist: Bool
    private(set) var record: Record

    init(_ host: AppleDiscoveredHost, pairing: Bool, now: Int64, defaults: UserDefaults?) {
        self.defaults = defaults
        id = host.id
        start = now
        mayPersist = !pairing && LANKeychain.validID(id)
        let previous = defaults.flatMap { Record.latest(for: host.id, defaults: $0) }
        record = Record(started: Date(), playback: previous?.playback)
    }

    func mark(_ event: Record.Event, at now: Int64, launch: AppleLANLaunch? = nil) {
        if launch != nil { mayPersist = LANKeychain.validID(id) }
        if record.steps.count >= 64 { record.steps.remove(at: 12) }
        let step = Record.Step(ms: max(0, now - start), event: event,
                               route: launch.flatMap { Record.Route(rawValue: $0.path) },
                               ice: launch?.iceMs, quic: launch?.quicMs, audio: launch?.audioCapability)
        record.steps.append(step)
        save()
    }

    func snapshot(_ sample: AppleStreamReport) {
        guard let route = record.steps.compactMap(\.route).last, let timeline = sample.timeline else { return }
        record.playback = Record.Playback(
            started: record.started, route: route, recoveries: sample.recoveries,
            presented: Int(clamping: timeline.presentedFrames), dropped: Int(clamping: timeline.droppedFrames),
            missing: sample.window?.missing, rtt: sample.window?.rttMs, kbps: sample.window?.videoKbps,
            refreshes: sample.keyframeRequests, rebuildRequests: sample.rebuildRequests,
            audioErrors: Int(clamping: sample.audio.decodeErrors),
            codec: timeline.negotiatedCodec, hardware: timeline.usingHardwareDecoder,
            launchFPS: timeline.launchFPS, preferredHz: sample.timing?.preferredFPS,
            callbackFPS: sample.timing?.callbackFPS, receivedFPS: sample.window?.receivedFPS,
            presentedFPS: sample.window?.renderedFPS, averageDecodeMs: sample.window?.averageDecodeMs,
            latency: sample.window?.latency
        )
        save()
    }

    private func save() {
        guard mayPersist, let defaults, let data = try? JSONEncoder().encode(record), data.count <= 32_768 else { return }
        defaults.set(data, forKey: Record.key(id))
    }
}
