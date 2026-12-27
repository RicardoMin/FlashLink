// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import Foundation

/// These fields belong to a single paired computer. They are never exported as
/// discovery hints or passed to the player, even when a TURN route is selected.
public struct AppleWANSettings: Codable, Sendable, Equatable, CustomStringConvertible, CustomReflectable {
    public enum Mode: String, Codable, Sendable, CaseIterable, Hashable {
        case direct, auto, relay
    }

    public var mode: Mode = .direct
    public var endpoint: String?
    public var nativeAddress: String?
    public var custom = false

    public var fixedEndpoint: String? {
        guard mode != .relay else { return nil }
        return Self.trimmed(endpoint)
    }

    public var gameStreamEndpoint: String? {
        mode == .relay ? nil : Self.trimmed(nativeAddress)
    }

    private static func trimmed(_ input: String?) -> String? {
        guard let value = input?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    public var profile = ""
    public var address = ""
    public var username = ""
    public var password = ""

    public init() {}

    public var description: String { "AppleWANSettings(<redacted>)" }
    public var customMirror: Mirror { Mirror(self, unlabeledChildren: EmptyCollection<Any>()) }

    public static func load(host: AppleDiscoveredHost) throws -> Self {
        try LANKeychain().credentials(id: host.id, pairing: false).wan
    }

    public func save(host: AppleDiscoveredHost) throws {
        try LANKeychain().updateWAN(id: host.id, settings: self)
    }

    /// Validate even the disabled fields we intend to retain. This is an offline
    /// check using the same parser and certificate verification as a real launch.
    public func validate() throws {
        _ = try checked(includeDisabled: true)
    }

    struct Transport: Encodable, CustomStringConvertible, CustomReflectable {
        let mode: Mode
        let endpoint: String?
        let native: String?
        let profile: String?
        let address: String
        let username: String
        let password: String

        var description: String { "Transport(<redacted>)" }
        var customMirror: Mirror { Mirror(self, unlabeledChildren: EmptyCollection<Any>()) }
    }

    func transport() throws -> Transport {
        try checked(includeDisabled: false)
    }

    func wireData() throws -> Data {
        try JSONEncoder().encode(transport())
    }

    private func checked(includeDisabled: Bool) throws -> Transport {
        let useProfile = custom || (includeDisabled && !profile.isEmpty)
        let useTurn = mode != .direct || (includeDisabled && (!address.isEmpty || !username.isEmpty || !password.isEmpty))
        if useProfile {
            guard !profile.isEmpty, profile.utf8.count <= 16_384 else { throw WANSettingsError.profile }
        }
        if useTurn {
            guard address.utf8.count <= 512, username.utf8.count <= 512,
                  password.utf8.count <= 255 else { throw WANSettingsError.relay }
        }
        let fixed = includeDisabled ? Self.trimmed(endpoint) : fixedEndpoint
        let native = includeDisabled ? Self.trimmed(nativeAddress) : gameStreamEndpoint
        guard (native?.utf8.count ?? 0) <= 261, (nativeAddress?.utf8.count ?? 0) <= 512 else {
            throw WANSettingsError.native
        }
        guard (fixed?.utf8.count ?? 0) <= 64, (endpoint?.utf8.count ?? 0) <= 256 else {
            throw WANSettingsError.endpoint
        }
        // When retaining inactive fields, validate both independently without
        // ever sending the inactive endpoint on a relay connection.
        let checkBoth = includeDisabled && useTurn && (mode == .direct || fixed != nil || native != nil)
        let wire = Transport(
            mode: checkBoth ? .auto : mode,
            endpoint: fixed, native: native,
            profile: useProfile ? profile : nil,
            address: useTurn ? address.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            username: useTurn ? username.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            password: useTurn ? password : ""
        )
        if useTurn && (wire.address.isEmpty || wire.username.isEmpty || wire.password.isEmpty) {
            throw WANSettingsError.incomplete
        }
        guard useProfile || useTurn || fixed != nil || native != nil else { return wire }
        var input = try JSONEncoder().encode(wire)
        defer { input.resetBytes(in: 0..<input.count) }
        let result = withDataBytes(input) { fl_client_wan_validate($0, $1) }
        guard result == 1 else { throw LANFailure.from(result, wan: true) }
        return wire
    }
}

enum WANSettingsError: LocalizedError, Equatable {
    case profile, incomplete, relay, pairDirect, endpoint, native

    var errorDescription: String? {
        switch self {
        case .native:
            return "电脑直连地址无效。请输入 IP 或完整域名，可附加 1032 到 65514 的基础端口。IPv6 带端口时请用方括号。"
        case .endpoint:
            return "指定直连地址无效。请填写 IP 和 UDP 端口，例如 192.0.2.1:443 或 [2001:db8::1]:443。"
        case .profile:
            return "自建信令配置无效。请粘贴完整的 JSON 配置，核对证书和指纹，文件大小不能超过 16 KiB。"
        case .incomplete:
            return "请填写个人中继地址、用户名和密码。如不再保留，请清空这三项。"
        case .relay:
            return "个人中继设置无效。请检查 TURN/UDP 地址、端口、用户名和密码。"
        case .pairDirect:
            return "跨网配对未能直连。请在跨网设置中选择「仅中继」，然后在 Windows 上生成新的配对码。"
        }
    }
}
