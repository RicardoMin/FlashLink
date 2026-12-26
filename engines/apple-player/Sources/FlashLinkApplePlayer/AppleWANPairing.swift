// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import Foundation

extension AppleLANConnector {
    /// Redeem a code on an isolated, temporary bridge. The returned computer
    /// is already in Keychain. Playback must acquire a new, paired seat.
    public static func pairWAN(
        code: String, settings: AppleWANSettings = .init(), onCode: @escaping @Sendable (String?) -> Void
    ) async throws -> AppleDiscoveredHost {
        try await WANPairing.pair(code: code, settings: settings, onCode: onCode)
    }
}

/// All callbacks are synchronous on the blocking worker. Only cancel() may
/// cross threads. The one-time code belongs to the Rust seat, never to a
/// launch payload, address hint, persisted credential or recovery target.
final class WANPairing: @unchecked Sendable {
    typealias Exchange = (WANPairing, Data, Data) -> Int32
    let session: AppleClientSession
    let attempt: Int64
    private let store: LANKeychain
    private let settings: AppleWANSettings
    private let onCode: @Sendable (String?) -> Void
    private let exchange: Exchange
    private let lock = NSLock()
    private var cancelled = false
    private var identity: Data?
    private var hostID: String?
    private var showingCode = false
    private var saved: AppleDiscoveredHost?
    private var callbackError: Error?

    private init(session: AppleClientSession, attempt: Int64, store: LANKeychain, settings: AppleWANSettings,
                 exchange: @escaping Exchange, onCode: @escaping @Sendable (String?) -> Void) {
        self.session = session
        self.attempt = attempt
        self.store = store
        self.settings = settings
        self.exchange = exchange
        self.onCode = onCode
    }

    static func pair(
        code: String, settings: AppleWANSettings = .init(),
        store: LANKeychain = .init(), exchange: @escaping Exchange = WANPairing.callRust,
        onCode: @escaping @Sendable (String?) -> Void
    ) async throws -> AppleDiscoveredHost {
        try Task.checkCancellation()
        // Validate everything that will be persisted before claiming a code.
        try settings.validate()
        let device = await AppleLANConnector.deviceName()
        try Task.checkCancellation()
        let seat: AppleClientSession
        do {
            seat = try AppleClientSession.beginPairCode(rawCode: code, placeholderHost: "pair.invalid")
        } catch AppleClientBeginError.invalidPairCode {
            throw LANFailure.invalidPairCode
        }
        let clock = SystemMonotonicClock()
        func now() -> Int64 { Int64(clock.nowNanoseconds() / 1_000_000) }
        guard case let .prepared(attempt) = seat.prepare(mode: .connect, nowMs: now()) else {
            seat.releaseSeat(failed: true)
            throw AppleClientBeginError.unavailable
        }
        let worker = WANPairing(session: seat, attempt: attempt, store: store, settings: settings,
                                exchange: exchange, onCode: onCode)
        defer {
            seat.cancel(attempt: attempt, nowMs: now())
            seat.releaseSeat(failed: worker.saved == nil)
        }
        let host: AppleDiscoveredHost = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result { try worker.run(device: device) })
                }
            }
        } onCancel: {
            worker.cancel()
        }
        try Task.checkCancellation()
        return host
    }

    func cancel() {
        lock.withLock { cancelled = true }
        fl_client_lan_cancel(session.requestId, attempt)
    }

    private func checkCancellation() throws {
        if lock.withLock({ cancelled }) { throw CancellationError() }
    }

    private func run(device: String) throws -> AppleDiscoveredHost {
        try checkCancellation()
        struct Input: Encodable {
            let device_name: String
            let network: AppleWANSettings.Transport?
        }
        let network = settings.custom || settings.mode != .direct ? try settings.transport() : nil
        var input = try JSONEncoder().encode(Input(device_name: device, network: network))
        defer { input.resetBytes(in: 0..<input.count) }
        let key = try store.generate()
        identity = key
        defer {
            identity = nil
            if showingCode { onCode(nil) }
        }
        try checkCancellation()
        let result = exchange(self, input, key)
        if let callbackError { throw callbackError }
        try checkCancellation()
        if result == -4 || result == -12 {
            if settings.mode == .relay { throw LANFailure.wanRelay }
            // A second route would replay a single-use authorization.
            if settings.mode == .auto { throw WANSettingsError.pairDirect }
        }
        guard result == 1 else { throw LANFailure.from(result, wan: true) }
        guard let saved, session.committedHostId() == saved.id else { throw LANFailure.protocolError }
        return saved
    }

    static func callRust(_ owner: WANPairing, _ input: Data, _ identity: Data) -> Int32 {
        withDataBytes(input) { packet, length in
            withDataBytes(identity) { key, keyLength in
                fl_client_wan_pair(
                    owner.session.requestId, owner.attempt, packet, length, key, keyLength,
                    Unmanaged.passUnretained(owner).toOpaque()
                ) { context, kind, bytes, count in
                    guard let context, let bytes, (1...18_432).contains(count) else { return 0 }
                    let operation = Unmanaged<WANPairing>.fromOpaque(context).takeUnretainedValue()
                    return operation.notify(kind, Data(bytes: bytes, count: count))
                }
            }
        }
    }

    func notify(_ kind: Int32, _ data: Data) -> Int32 {
        guard callbackError == nil, saved == nil else { return 0 }
        do {
            switch kind {
            case 3:
                try checkCancellation()
                guard hostID == nil, let id = String(data: data, encoding: .ascii),
                      LANKeychain.validID(id) else { throw LANFailure.identity }
                guard try !store.contains(id: id) else { throw LANFailure.alreadyPaired }
                hostID = id
                try checkCancellation()
            case 1:
                guard let hostID, !showingCode, data.count == 19,
                      let code = String(data: data, encoding: .ascii),
                      AppleRustClientCore.confirmationCode(hostId: hostID, pin: String(code.suffix(4))) == code
                else { throw LANFailure.identity }
                try checkCancellation()
                showingCode = true
                onCode(code)
            case 2:
                // A late cancellation must not lose an already committed grant.
                try save(data)
                showingCode = false
                onCode(nil)
            default: throw LANFailure.protocolError
            }
            return 1
        } catch {
            callbackError = error
            return 0
        }
    }

    private struct Grant: Decodable {
        let id: String
        let name: String
        let port: UInt16
        let record: Record

        struct Record: Codable {
            let uuid: String
            let certificate: [UInt8]
            let client_id: String
        }
    }

    private func save(_ data: Data) throws {
        guard let identity, let hostID, let grant = try? JSONDecoder().decode(Grant.self, from: data),
              grant.id == hostID, (1032...65514).contains(grant.port),
              !grant.record.uuid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              LANKeychain.validID(grant.record.client_id),
              AppleRustClientCore.verifyCertificate(expectedHostId: hostID, der: Data(grant.record.certificate))
        else { throw LANFailure.identity }
        var host = AppleDiscoveredHost(id: hostID, name: grant.name, address: "", port: grant.port)
        if !LANKeychain.validHint(host, allowWANOnly: true) {
            host = AppleDiscoveredHost(id: hostID, name: "Windows 电脑", address: "", port: grant.port)
        }
        try store.save(host: host, identity: identity, record: JSONEncoder().encode(grant.record), settings: settings)
        saved = host
    }
}
