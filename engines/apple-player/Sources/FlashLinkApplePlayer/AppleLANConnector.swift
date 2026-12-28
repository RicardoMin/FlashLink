// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import Foundation
import Security
#if os(iOS)
import UIKit
#endif

/// Each computer has an independent client identity and verified pairing in one Keychain item.
/// The discovery response alone never creates or changes a trusted record.
public enum AppleLANConnector {
    /// A missing QUIC capability allows offering a separate, user-initiated LAN
    /// lookup. Never retry a pairing code or trust a WAN address as a LAN hint.
    public static func suggestsManualLAN(after error: Error) -> Bool {
        guard let failure = error as? LANFailure else { return false }
        return failure == .wanNoQUIC || failure == .wanSignalCapabilities
    }

    public static func isPaired(host: AppleDiscoveredHost) throws -> Bool {
        try LANKeychain().contains(id: checkedID(host))
    }

    /// Public address hints only. Reading the list never fetches credential bytes.
    public static func savedHosts() throws -> [AppleDiscoveredHost] {
        try LANKeychain().savedHosts()
    }

    /// Call only after the first frame has been presented for this verified host.
    public static func recordAddress(host: AppleDiscoveredHost) throws {
        try LANKeychain().recordAddress(host: host)
    }

    /// Forget only this computer's local record. Windows manages its own authorization.
    public static func forget(host: AppleDiscoveredHost) throws {
        try LANKeychain().forget(id: checkedID(host))
        AppleManagedAudio.forget(host.id)
    }

    static func deviceName() async -> String {
        #if os(iOS)
        return await MainActor.run { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }
        #else
        return "Mac"
        #endif
    }

    static func validate(_ host: AppleDiscoveredHost, pairing: Bool, wan: Bool, justPaired: Bool) throws {
        guard LANKeychain.validHint(host, allowWANOnly: wan), !(pairing && wan), !justPaired || wan else {
            throw LANFailure.invalid
        }
    }

    /// A non-nil code requires comparison on the host. Clear it immediately
    /// after the grant is stored, even if starting the desktop takes longer.
    public static func prepare(
        host: AppleDiscoveredHost, requestID: Int64, attempt: Int64, pairing: Bool,
        settings: AppleLANStreamSettings = .init(), wan: Bool = false, justPaired: Bool = false,
        forceRelay: Bool = false, smart: Bool = false, audio: AppleAudioSample? = nil,
        bridgeOnly: Bool = false,
        onCode: @escaping @Sendable (String?) -> Void
    ) async throws -> AppleLANLaunch {
        try Task.checkCancellation()
        guard requestID > 0, attempt > 0 else { throw LANFailure.invalid }
        try validate(host, pairing: pairing, wan: wan, justPaired: justPaired)
        let device = await deviceName()
        let operation = LANPreparation(
            host: host, request: requestID, attempt: attempt, pairing: pairing,
            settings: settings, wan: wan, justPaired: justPaired, forceRelay: forceRelay,
            smart: smart, audio: audio, bridgeOnly: bridgeOnly, onCode: onCode
        )
        // Blocking GameStream I/O must not occupy the main actor or a cooperative executor.
        let launch: AppleLANLaunch = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try operation.run(device: device) })
                }
            }
        } onCancel: {
            operation.cancel()
        }
        try Task.checkCancellation()
        return launch
    }

    private static func checkedID(_ host: AppleDiscoveredHost) throws -> String {
        guard LANKeychain.validID(host.id) else { throw LANFailure.invalid }
        return host.id
    }

    static func requestData(
        host: AppleDiscoveredHost, pairing: Bool, device: String, settings: AppleLANStreamSettings,
        wan: Bool = false, justPaired: Bool = false, network: AppleWANSettings = .init(), forceRelay: Bool = false,
        smart: Bool = false, audio: AppleAudioSample? = nil
    ) throws -> Data {
        try validate(host, pairing: pairing, wan: wan, justPaired: justPaired)
        guard !smart || (!wan && !pairing) else { throw LANFailure.invalid }
        guard !forceRelay || (wan && !justPaired && network.mode != .direct && network.fixedEndpoint == nil) else {
            throw LANFailure.wanRelaySetup
        }
        struct Request: Encodable {
            let id: String
            let address: String
            let port: UInt16
            let pairing: Bool
            let device_name: String
            let settings: AppleLANStreamSettings
            let wan: Bool?
            let just_paired: Bool?
            let network: AppleWANSettings.Transport?
            let force_relay: Bool?
            let smart: Bool?
            let audio: AppleAudioSample?
        }
        let transport = wan ? try network.transport() : nil
        return try JSONEncoder().encode(Request(
            id: host.id, address: host.address, port: host.port, pairing: pairing,
            device_name: device, settings: settings, wan: wan ? true : nil, just_paired: justPaired ? true : nil,
            network: transport, force_relay: forceRelay ? true : nil, smart: smart ? true : nil, audio: audio
        ))
    }

    static func verifiedLaunch(
        data: Data, host: AppleDiscoveredHost, settings: AppleLANStreamSettings, wan: Bool = false,
        allowNative: Bool = false
    ) throws -> AppleLANLaunch {
        guard let launch = try? AppleLANLaunch(data: data, expectedSettings: settings, wan: wan, allowNative: allowNative),
              wan || launch.address == host.address else {
            throw LANFailure.protocolError
        }
        return launch
    }
}

enum LANFailure: LocalizedError, Equatable {
    case invalid, identity, revoked, network, authorization, keychain, corruptRecord
    case lanUnreachable, audioInUse, audioUnavailable, audioUnconfirmed
    case missingRecord, alreadyPaired, desktop, busy, protocolError
    case wanUnavailable, wanDirect, wanOffline, invalidPairCode
    case wanRelay, wanRelaySetup, wanBackup, wanSignalNetwork
    case wanNoQUIC, wanSignalAuth, wanSignalCapabilities, wanRateLimit

    var errorDescription: String? {
        switch self {
        case .invalid: return "连接参数无效，请重新查找电脑。"
        case .identity: return "电脑身份与记录不符，已停止连接。请在电脑上核对身份。"
        case .revoked: return "电脑已撤销授权，请忘记本机记录后重新配对。"
        case .audioInUse: return "其他观看者正在控制电脑声音。请稍后再试，或在声音设置中选择相同的播放位置。"
        case .audioUnavailable: return "电脑未确认声音控制。请重试，或仅本次以兼容模式连接局域网。兼容模式不支持串流中切换播放位置和断开后的音量同步。"
        case .audioUnconfirmed: return "未能确认电脑声音状态，已停止连接。请检查电脑端的声音控制和网络后重试。"
        case .lanUnreachable, .network: return "无法连接电脑，请检查本地网络和 Windows 被控端。"
        case .wanUnavailable: return "未能建立跨网连接，请检查信令服务是否正常，并核对两端的信令设置。"
        case .wanNoQUIC: return "电脑端尚未支持所需的 QUIC 跨网协议。Windows 1.3.0 请升级到 1.4.0 或更新版本。"
        case .wanSignalAuth: return "信令服务拒绝了请求（401）。请开启自动设置日期与时间，并核对信令配置。两端可以使用不同时区。"
        case .wanSignalCapabilities: return "当前信令服务尚未支持所需的 QUIC 跨网协议。请等待服务升级，或在两端选择相同的新版自建服务。Windows 端需使用 1.4.0 或更新版本。"
        case .wanRateLimit: return "信令请求过于频繁（429），请稍后再试。"
        case .wanDirect, .wanBackup: return "跨网直连失败，请检查网络或在跨网设置中配置个人中继。"
        case .wanRelay: return "个人中继连接失败，请检查网络和 TURN 服务器后重试。"
        case .wanRelaySetup: return "无法使用个人中继，请检查中继设置及两端版本。"
        case .wanSignalNetwork: return "无法连接信令服务器，请检查网络和所选的信令服务。"
        case .wanOffline: return "暂时找不到这台电脑。若刚完成配对，请稍后重试，或检查 Windows 被控端的网络和信令设置。"
        case .invalidPairCode: return "配对码无效、已使用或已过期，请在 Windows 上生成新的配对码。"
        case .authorization: return "电脑拒绝了请求或确认超时，请重新发起配对。"
        case .keychain: return "无法访问本机钥匙串。请解锁设备后重试。"
        case .corruptRecord: return "此电脑的配对记录不完整，请先忘记这台电脑，再重新配对。"
        case .missingRecord: return "未找到此电脑的配对记录，请先配对。"
        case .alreadyPaired: return "此电脑已有配对记录，请直接连接。"
        case .desktop: return "电脑未提供 Desktop，请检查 Windows 被控端的桌面设置。"
        case .busy: return "电脑上已有其他应用正在串流，请结束后重试。"
        case .protocolError: return "无法启动桌面，请检查电脑上的 FlashLink 版本后重试。"
        }
    }

    static func from(_ status: Int32, wan: Bool = false) -> Error {
        switch status {
        case -1: return LANFailure.invalid
        case -2: return LANFailure.identity
        case -3: return LANFailure.revoked
        case -4: return wan ? LANFailure.wanDirect : LANFailure.network
        case -5: return LANFailure.authorization
        case -6: return LANFailure.keychain
        case -7: return LANFailure.desktop
        case -8: return LANFailure.busy
        case -9: return CancellationError()
        case -11: return LANFailure.wanUnavailable
        case -12: return LANFailure.wanDirect
        case -13: return LANFailure.wanOffline
        case -14: return LANFailure.invalidPairCode
        case -15: return LANFailure.alreadyPaired
        case -16: return LANFailure.wanRelay
        case -17: return WANSettingsError.profile
        case -18: return WANSettingsError.relay
        case -19: return LANFailure.wanBackup
        case -20: return LANFailure.wanRelaySetup
        case -21: return LANFailure.wanSignalNetwork
        case -22: return LANFailure.audioInUse
        case -23: return LANFailure.audioUnavailable
        case -24: return LANFailure.lanUnreachable
        case -25: return WANSettingsError.endpoint
        case -26: return WANSettingsError.native
        case -27: return LANFailure.audioUnconfirmed
        case -28: return LANFailure.wanNoQUIC
        case -29: return LANFailure.wanSignalAuth
        case -30: return LANFailure.wanSignalCapabilities
        case -31: return LANFailure.wanRateLimit
        default: return LANFailure.protocolError
        }
    }
}

struct LANKeychain {
    // Serialize settings read/modify/write with forget and fresh grants across
    // windows so stale credential bytes cannot replace a newly paired identity.
    private static let mutation = NSLock()
    private static let maxItemBytes = 72 * 1024

    // Tests inject an isolated store. They never read or modify the user's Keychain.
    var copyItem: ([String: Any]) -> (OSStatus, Any?) = { request in
        var result: CFTypeRef?
        let status = SecItemCopyMatching(request as CFDictionary, &result)
        return (status, result)
    }
    var addItem: ([String: Any]) -> OSStatus = { SecItemAdd($0 as CFDictionary, nil) }
    var deleteItem: ([String: Any]) -> OSStatus = { SecItemDelete($0 as CFDictionary) }
    var updateItem: ([String: Any], [String: Any]) -> OSStatus = {
        SecItemUpdate($0 as CFDictionary, $1 as CFDictionary)
    }
    var generate: () throws -> Data = LANKeychain.newIdentity

    struct Credentials: Codable, CustomStringConvertible, CustomReflectable {
        let identity: Data
        let record: Data
        let wan: AppleWANSettings

        init(identity: Data, record: Data, wan: AppleWANSettings = .init()) {
            self.identity = identity
            self.record = record
            self.wan = wan
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            identity = try c.decode(Data.self, forKey: .identity)
            record = try c.decode(Data.self, forKey: .record)
            // Only legacy grants lack this key. Never silently switch a
            // damaged custom profile or relay-only grant to default direct.
            wan = c.contains(.wan) ? try c.decode(AppleWANSettings.self, forKey: .wan) : .init()
        }

        var description: String { "Credentials(<redacted>)" }
        var customMirror: Mirror { Mirror(self, unlabeledChildren: EmptyCollection<Any>()) }
    }

    private struct Hint: Codable {
        let name: String
        let address: String
        let port: UInt16
    }

    private func query(id: String? = nil) -> [String: Any] {
        // Omit kSecAttrSynchronizable: only non-synchronizing items are added/matched.
        var attributes: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecUseDataProtectionKeychain as String: true,
            kSecAttrService as String: "io.github.ricardomin.flashlink.host.v1"
        ]
        if let id { attributes[kSecAttrAccount as String] = id }
        return attributes
    }

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    // Empty addresses are valid only on stored WAN grants and their tunneled
    // operations. Discovery, reachability and address updates remain LAN-only.
    static func validHint(_ host: AppleDiscoveredHost, allowWANOnly: Bool = false) -> Bool {
        validID(host.id) && (host.isWANOnly ? allowWANOnly : AppleLANDiscovery.isPrivateIPv4(host.address))
            && (1032...65514).contains(host.port)
            && (1...100).contains(host.name.unicodeScalars.count)
            && host.name == host.name.trimmingCharacters(in: .whitespacesAndNewlines)
            && !host.name.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                    || $0.properties.generalCategory == .format || $0.value == 0xFFFD
            }
    }

    func savedHosts() throws -> [AppleDiscoveredHost] {
        var request = query()
        request[kSecMatchLimit as String] = kSecMatchLimitAll
        request[kSecReturnAttributes as String] = true
        let (status, result) = copyItem(request)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let items = result as? [[String: Any]] else { throw LANFailure.keychain }
        return items.compactMap { item -> AppleDiscoveredHost? in
            guard let id = item[kSecAttrAccount as String] as? String,
                  let bytes = item[kSecAttrGeneric as String] as? Data, bytes.count <= 1024,
                  let hint = try? PropertyListDecoder().decode(Hint.self, from: bytes) else { return nil }
            let host = AppleDiscoveredHost(id: id, name: hint.name, address: hint.address, port: hint.port)
            return Self.validHint(host, allowWANOnly: true) ? host : nil
        }.sorted { a, b in
            let order = a.name.localizedStandardCompare(b.name)
            return order == .orderedSame ? a.id < b.id : order == .orderedAscending
        }
    }

    private func encodeHint(_ host: AppleDiscoveredHost, allowWANOnly: Bool = false) throws -> Data {
        guard Self.validHint(host, allowWANOnly: allowWANOnly) else { throw LANFailure.invalid }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let hint = Hint(name: host.name, address: host.address, port: host.port)
        guard let data = try? encoder.encode(hint), data.count <= 1024 else { throw LANFailure.invalid }
        return data
    }

    func recordAddress(host: AppleDiscoveredHost) throws {
        // Update metadata only after first presentation. Never resurrect a forgotten item.
        let attributes: [String: Any] = [kSecAttrGeneric as String: try encodeHint(host)]
        switch updateItem(query(id: host.id), attributes) {
        case errSecSuccess: return
        case errSecItemNotFound: throw LANFailure.missingRecord
        default: throw LANFailure.keychain
        }
    }

    private func read(id: String) throws -> Data? {
        guard Self.validID(id) else { throw LANFailure.invalid }
        var request = query(id: id)
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        request[kSecReturnData as String] = true
        let (status, result) = copyItem(request)
        if status == errSecItemNotFound { return nil }
        if status == errSecDecode { throw LANFailure.corruptRecord }
        guard status == errSecSuccess else { throw LANFailure.keychain }
        guard let data = result as? Data else { throw LANFailure.corruptRecord }
        return data
    }

    func contains(id: String) throws -> Bool {
        // An unreadable record still occupies the account and can be explicitly forgotten.
        do { return try read(id: id) != nil }
        catch LANFailure.corruptRecord { return true }
    }

    private static func newIdentity() throws -> Data {
        var data = Data(count: 16_384)
        let size = data.withUnsafeMutableBytes { raw in
            fl_client_lan_identity(raw.bindMemory(to: UInt8.self).baseAddress, raw.count)
        }
        guard size > 0, Int(size) <= data.count else { throw LANFailure.protocolError }
        data.count = Int(size)
        return data
    }

    func credentials(id: String, pairing: Bool) throws -> Credentials {
        if let data = try read(id: id) {
            guard !pairing else { throw LANFailure.alreadyPaired }
            guard data.count <= Self.maxItemBytes,
                  let pair = try? PropertyListDecoder().decode(Credentials.self, from: data),
                  (1...16_384).contains(pair.identity.count), (1...16_384).contains(pair.record.count)
            else { throw LANFailure.corruptRecord }
            return pair
        }
        guard pairing else { throw LANFailure.missingRecord }
        // A disabled or duplicate certificate is rejected by the Windows host. Every
        // explicit new pairing gets a fresh identity, held only in memory until commit.
        return Credentials(identity: try generate(), record: Data())
    }

    private func encoded(_ credentials: Credentials) throws -> Data {
        guard (1...16_384).contains(credentials.identity.count), (1...16_384).contains(credentials.record.count) else {
            throw LANFailure.corruptRecord
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        guard let data = try? encoder.encode(credentials), data.count <= Self.maxItemBytes else {
            throw LANFailure.keychain
        }
        return data
    }

    func save(host: AppleDiscoveredHost, identity: Data, record: Data, settings: AppleWANSettings = .init()) throws {
        try settings.validate()
        let data = try encoded(Credentials(identity: identity, record: record, wan: settings))
        var request = query(id: host.id)
        request[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        request[kSecAttrGeneric as String] = try encodeHint(host, allowWANOnly: true)
        request[kSecValueData as String] = data
        // One insertion commits the entire pair. Never overwrite another grant.
        switch Self.mutation.withLock({ addItem(request) }) {
        case errSecSuccess: return
        case errSecDuplicateItem: throw LANFailure.alreadyPaired
        default: throw LANFailure.keychain
        }
    }

    func updateWAN(id: String, settings: AppleWANSettings) throws {
        try settings.validate()
        try Self.mutation.withLock {
            let pair = try credentials(id: id, pairing: false)
            let data = try encoded(Credentials(identity: pair.identity, record: pair.record, wan: settings))
            // Never replace the public hint, create a missing item, or delete
            // an existing grant if a locked Keychain refuses the update.
            switch updateItem(query(id: id), [kSecValueData as String: data]) {
            case errSecSuccess: return
            case errSecItemNotFound: throw LANFailure.missingRecord
            default: throw LANFailure.keychain
            }
        }
    }

    func forget(id: String) throws {
        try Self.mutation.withLock {
            guard try contains(id: id) else { return }
            let status = deleteItem(query(id: id))
            guard status == errSecSuccess || status == errSecItemNotFound else { throw LANFailure.keychain }
        }
    }
}

/// Rust invokes the callback synchronously during fl_client_lan_launch. Only cancellation
/// crosses threads, and no lock is held over a system call, C call or application callback.
private final class LANPreparation: @unchecked Sendable {
    let host: AppleDiscoveredHost
    let request: Int64
    let attempt: Int64
    let pairing: Bool
    let settings: AppleLANStreamSettings
    let wan: Bool
    let justPaired: Bool
    let forceRelay: Bool
    let smart: Bool
    let bridgeOnly: Bool
    let audio: AppleAudioSample?
    let onCode: @Sendable (String?) -> Void
    private let store = LANKeychain()
    private let lock = NSLock()
    private var cancelled = false
    // Accessible only to run() and the synchronous notification on its worker.
    private var pendingIdentity: Data?

    init(host: AppleDiscoveredHost, request: Int64, attempt: Int64, pairing: Bool,
         settings: AppleLANStreamSettings, wan: Bool, justPaired: Bool, forceRelay: Bool,
         smart: Bool, audio: AppleAudioSample?, bridgeOnly: Bool, onCode: @escaping @Sendable (String?) -> Void) {
        self.host = host
        self.request = request
        self.attempt = attempt
        self.pairing = pairing
        self.settings = settings
        self.wan = wan
        self.justPaired = justPaired
        self.forceRelay = forceRelay
        self.smart = smart
        self.bridgeOnly = bridgeOnly
        self.audio = audio
        self.onCode = onCode
    }

    func cancel() {
        lock.withLock { cancelled = true }
        fl_client_lan_cancel(request, attempt)
    }

    private func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }

    func run(device: String) throws -> AppleLANLaunch {
        try checkCancellation()
        let credentials = try store.credentials(id: host.id, pairing: pairing)
        var network = credentials.wan
        if forceRelay || bridgeOnly || justPaired { network.nativeAddress = nil }
        if pairing { pendingIdentity = credentials.identity }
        defer { pendingIdentity = nil }
        var input = try AppleLANConnector.requestData(
            host: host, pairing: pairing, device: device, settings: settings, wan: wan, justPaired: justPaired,
            network: network, forceRelay: forceRelay, smart: smart, audio: audio
        )
        defer { input.resetBytes(in: 0..<input.count) }
        try checkCancellation()
        var output = Data(count: 8192)
        defer { output.resetBytes(in: 0..<8192) }
        let size = withDataBytes(input) { packet, packetLen in
            withDataBytes(credentials.identity) { key, keyLen in
                withDataBytes(credentials.record) { saved, savedLen in
                    output.withUnsafeMutableBytes { raw in
                        fl_client_lan_launch(
                            request, attempt, packet, packetLen, key, keyLen,
                            savedLen == 0 ? nil : saved, savedLen,
                            Unmanaged.passUnretained(self).toOpaque(), { context, kind, bytes, count in
                                guard let context, let bytes, count > 0, count <= 16_384 else { return 0 }
                                let owner = Unmanaged<LANPreparation>.fromOpaque(context).takeUnretainedValue()
                                return owner.notify(kind, Data(bytes: bytes, count: count))
                            }, raw.bindMemory(to: UInt8.self).baseAddress, raw.count
                        )
                    }
                }
            }
        }
        try checkCancellation()
        guard size > 0 else { throw LANFailure.from(size, wan: wan) }
        guard Int(size) <= output.count else { throw LANFailure.protocolError }
        let launch = try AppleLANConnector.verifiedLaunch(
            data: output.prefix(Int(size)), host: host, settings: settings, wan: wan,
            allowNative: wan && network.gameStreamEndpoint != nil
        )
        guard (audio == nil) == (launch.audioCapability == nil) else { throw LANFailure.protocolError }
        if wan {
            try launch.validateRoute(mode: credentials.wan.mode, forceRelay: forceRelay,
                                     expectedFixed: credentials.wan.fixedEndpoint != nil)
        }
        return launch
    }

    private func notify(_ kind: Int32, _ data: Data) -> Int32 {
        guard pairing else { return 0 }
        do {
            switch kind {
            case 1:
                try checkCancellation()
                guard data.count == 19, let code = String(data: data, encoding: .ascii),
                      AppleRustClientCore.confirmationCode(hostId: host.id, pin: String(code.suffix(4))) == code else {
                    return 0
                }
                onCode(code)
            case 2:
                // Windows has already committed the pairing. Save even if the user
                // just cancelled playback, so the next attempt can reconnect.
                guard let pendingIdentity else { return 0 }
                try store.save(host: host, identity: pendingIdentity, record: data)
                onCode(nil)
            default: return 0
            }
            return 1
        } catch { return 0 }
    }
}
