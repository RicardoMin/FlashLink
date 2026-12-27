// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import Security
import XCTest

final class AppleWANSettingsTests: XCTestCase {
    private let host = AppleDiscoveredHost(id: String(repeating: "a", count: 64), name: "Studio",
                                           address: "192.168.1.8", port: 47989)

    private final class Memory {
        var items: [String: [String: Any]] = [:]
        var updateStatus = errSecSuccess
        var inserts = 0
        var updates = 0
        var store: LANKeychain {
            LANKeychain(copyItem: { query in
                guard let id = query[kSecAttrAccount as String] as? String,
                      let value = self.items[id]?[kSecValueData as String] else { return (errSecItemNotFound, nil) }
                return (errSecSuccess, value)
            }, addItem: { item in
                guard let id = item[kSecAttrAccount as String] as? String else { return errSecParam }
                guard self.items[id] == nil else { return errSecDuplicateItem }
                self.inserts += 1
                self.items[id] = item
                return errSecSuccess
            }, deleteItem: { query in
                guard let id = query[kSecAttrAccount as String] as? String else { return errSecParam }
                self.items.removeValue(forKey: id)
                return errSecSuccess
            }, updateItem: { query, changes in
                XCTAssertEqual(Array(changes.keys), [kSecValueData as String])
                guard let id = query[kSecAttrAccount as String] as? String,
                      self.items[id] != nil else { return errSecItemNotFound }
                guard self.updateStatus == errSecSuccess else { return self.updateStatus }
                self.updates += 1
                self.items[id]?[kSecValueData as String] = changes[kSecValueData as String]
                return errSecSuccess
            }, generate: { Data([1]) })
        }
    }

    /// Exercise the same public certificate fixture as the Android profile tests.
    private func signalProfile() throws -> String {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../../crates/wan-signaling/tests/offer.json").standardizedFileURL
        let offer = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let cert = try XCTUnwrap(offer["cert"] as? String)
        let der = try XCTUnwrap(Data(base64Encoded: cert))
        let pin = try XCTUnwrap(AppleRustClientCore.certificateFingerprint(der: der))
        let profile = ["url": "https://signal.example:8443", "stun": "stun:stun.example:3478",
                       "caPem": "-----BEGIN CERTIFICATE-----\n\(cert)\n-----END CERTIFICATE-----\n",
                       "certSha256": pin]
        return String(decoding: try JSONEncoder().encode(profile), as: UTF8.self)
    }

    private func configured() throws -> AppleWANSettings {
        var result = AppleWANSettings()
        result.mode = .auto
        result.address = " turn:[2001:db8::1]:3478?transport=udp "
        result.username = " user "
        result.password = " secret "
        do { try result.validate() }
        catch LANFailure.wanUnavailable {
            throw XCTSkip("A local build without native ICE cannot validate personal TURN.")
        }
        result.custom = true
        result.profile = try signalProfile()
        try result.validate()
        return result
    }

    func testOptionalGameStreamAddressAndQUICAddressAreIndependent() throws {
        var settings = AppleWANSettings()
        settings.nativeAddress = " desktop.example.net:50000 "
        do { try settings.validate() }
        catch LANFailure.wanUnavailable { throw XCTSkip("An Apple WAN build is required.") }
        XCTAssertEqual(try settings.transport().native, "desktop.example.net:50000")
        XCTAssertNil(try settings.transport().endpoint)
        settings.endpoint = "192.0.2.8:6000"
        settings.mode = .relay
        settings.address = "192.0.2.3"
        settings.username = "user"
        settings.password = "test"
        try settings.validate()
        XCTAssertNil(try settings.transport().native)
        XCTAssertNil(try settings.transport().endpoint)
        for bad in ["localhost", "127.0.0.1:50000", "https://pc.example.com", "[::1]",
                    "pc.example.com:80", "10.0.0.1/other", "::", "user@pc.example.com"] {
            settings.nativeAddress = bad
            XCTAssertThrowsError(try settings.validate()) { XCTAssertEqual($0 as? WANSettingsError, .native) }
        }
    }

    func testFixedEndpointIsVerifiedOfflineAndNeverEntersPairHintsOrRelayTraffic() throws {
        var settings = AppleWANSettings()
        settings.endpoint = " 192.0.2.44:54321 "
        do { try settings.validate() }
        catch LANFailure.wanUnavailable { throw XCTSkip("An Apple WAN build is required.") }
        XCTAssertEqual(try settings.transport().endpoint, "192.0.2.44:54321")
        XCTAssertFalse(String(reflecting: settings).contains("54321"))
        let store = Memory()
        try store.store.save(host: host, identity: Data([1]), record: Data([2]), settings: settings)
        let read = try store.store.credentials(id: host.id, pairing: false)
        XCTAssertEqual(read.wan.endpoint, settings.endpoint)
        let hint = try XCTUnwrap(store.items[host.id]?[kSecAttrGeneric as String] as? Data)
        XCTAssertNil(hint.range(of: Data("54321".utf8)))
        let lan = try AppleLANConnector.requestData(host: host, pairing: false, device: "iPad",
                                                   settings: .init(), network: settings, smart: true)
        XCTAssertNil(lan.range(of: Data("54321".utf8)))
        XCTAssertThrowsError(try AppleLANConnector.requestData(
            host: host, pairing: false, device: "iPad", settings: .init(), wan: true, network: settings, forceRelay: true
        ))
        settings.mode = .relay
        settings.address = "turn:192.0.2.1:3478"
        settings.username = "viewer"
        settings.password = "pass"
        try settings.validate()
        XCTAssertNil(try settings.transport().endpoint)
        for invalid in ["127.0.0.1:42", "private.example:443", "192.0.2.1", "[::]:42",
                        "192.0.2.1:1\nhost", "192.0.2.1:0"] {
            settings.endpoint = invalid
            XCTAssertThrowsError(try settings.validate()) { XCTAssertEqual($0 as? WANSettingsError, .endpoint) }
        }
    }

    func testLegacyGrantDefaultsToDirectButMalformedSettingsCannotDowngrade() throws {
        let memory = Memory()
        let store = memory.store
        let old = ["identity": Data([1]), "record": Data([2])]
        memory.items[host.id] = [kSecValueData as String: try PropertyListEncoder().encode(old)]
        let legacy = try store.credentials(id: host.id, pairing: false)
        XCTAssertEqual(legacy.wan, AppleWANSettings())
        XCTAssertEqual(memory.updates, 0)
        let broken = ["identity": Data([1]), "record": Data([2]), "wan": Data([0])]
        memory.items[host.id]?[kSecValueData as String] = try PropertyListEncoder().encode(broken)
        XCTAssertThrowsError(try store.updateWAN(id: host.id, settings: .init())) { error in
            XCTAssertEqual(error as? LANFailure, .corruptRecord)
        }
        XCTAssertEqual(memory.updates, 0)
        try store.forget(id: host.id)
        XCTAssertThrowsError(try store.updateWAN(id: host.id, settings: .init()))
        XCTAssertTrue(memory.items.isEmpty)
    }

    func testInvalidSettingsRejectBeforeSavingOrClaimingACode() async throws {
        var settings = AppleWANSettings()
        settings.custom = true
        settings.profile = String(repeating: "错", count: 5_462)
        XCTAssertThrowsError(try settings.validate()) { XCTAssertEqual($0 as? WANSettingsError, .profile) }
        settings = .init()
        settings.address = "turn.example:3478"
        let memory = Memory()
        let store = memory.store
        XCTAssertThrowsError(try store.save(host: host, identity: Data([1]), record: Data([2]), settings: settings))
        do {
            _ = try await WANPairing.pair(code: "AB23CD45", settings: settings, store: store,
                                           exchange: { _, _, _ in XCTFail("unexpected exchange"); return -12 }) { _ in }
            XCTFail("Incomplete disabled settings must be fixed or cleared")
        } catch WANSettingsError.incomplete {}
        XCTAssertTrue(memory.items.isEmpty)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
    }

    func testPinnedProfileAndTurnUseNativeValidationAndRedactedDescription() throws {
        var settings = try configured()
        let wire = try settings.transport()
        XCTAssertEqual(wire.mode, .auto)
        XCTAssertEqual(wire.address, "turn:[2001:db8::1]:3478?transport=udp")
        XCTAssertEqual(wire.username, "user")
        XCTAssertTrue(wire.password == " secret " && wire.profile == settings.profile)
        for value in [String(reflecting: settings), String(reflecting: wire)] {
            XCTAssertFalse(value.contains("secret") || value.contains("signal.example"))
        }
        let profile = settings.profile
        settings.profile = profile.replacingOccurrences(of: "certSha256", with: "untrusted")
        XCTAssertThrowsError(try settings.validate()) { XCTAssertEqual($0 as? WANSettingsError, .profile) }
        settings.profile = profile
        settings.address = "turn.example:3478?transport=tcp"
        XCTAssertThrowsError(try settings.validate()) { XCTAssertEqual($0 as? WANSettingsError, .relay) }
    }

    func testDisabledFieldsStayPrivateAndUpdatesKeepGrantAndHintIntact() throws {
        let memory = Memory()
        let store = memory.store
        try store.save(host: host, identity: Data([1]), record: Data([2]))
        let hint = try XCTUnwrap(memory.items[host.id]?[kSecAttrGeneric as String] as? Data)
        var settings = try configured()
        settings.custom = false
        settings.mode = .direct
        try store.updateWAN(id: host.id, settings: settings)
        XCTAssertEqual(memory.items[host.id]?[kSecAttrGeneric as String] as? Data, hint)
        let pair = try store.credentials(id: host.id, pairing: false)
        XCTAssertEqual(pair.identity, Data([1]))
        XCTAssertEqual(pair.record, Data([2]))
        XCTAssertEqual(pair.wan, settings)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: pair.wan.wireData()) as? [String: String])
        XCTAssertEqual(fields, ["mode": "direct", "address": "", "username": "", "password": ""])
        memory.updateStatus = errSecInteractionNotAllowed
        XCTAssertThrowsError(try store.updateWAN(id: host.id, settings: .init()))
        XCTAssertEqual(try store.credentials(id: host.id, pairing: false).wan, settings)
        memory.updateStatus = errSecSuccess
        try store.updateWAN(id: host.id, settings: .init())
        XCTAssertEqual(try store.credentials(id: host.id, pairing: false).wan, .init())
        XCTAssertEqual(memory.updates, 2)
        XCTAssertEqual(memory.inserts, 1)
        try store.forget(id: host.id)
        XCTAssertTrue(memory.items.isEmpty)
    }

    func testAutomaticPairingNeverReplaysTheCodeOnDirectFailure() async throws {
        let settings = try configured()
        let memory = Memory()
        var exchanges = 0
        do {
            _ = try await WANPairing.pair(code: "AB23CD45", settings: settings, store: memory.store,
                                           exchange: { owner, _, _ in
                exchanges += 1
                XCTAssertEqual(owner.session.redeemPairCode(attempt: owner.attempt), "AB23CD45")
                return -12
            }) { _ in }
            XCTFail("Expected a direct failure")
        } catch WANSettingsError.pairDirect {}
        XCTAssertEqual(exchanges, 1)
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        XCTAssertTrue(memory.items.isEmpty)
    }

    func testSettingsStayWithOneComputerAndOnlyEnterWANRequests() throws {
        let settings = try configured()
        let other = AppleDiscoveredHost(id: String(repeating: "b", count: 64), name: "Second",
                                        address: "10.0.0.5", port: 47989)
        let memory = Memory()
        let store = memory.store
        try store.save(host: host, identity: Data([1]), record: Data([2]))
        try store.save(host: other, identity: Data([3]), record: Data([4]))
        try store.updateWAN(id: host.id, settings: settings)
        let selected = try store.credentials(id: host.id, pairing: false).wan
        XCTAssertEqual(try store.credentials(id: other.id, pairing: false).wan, .init())
        let local = try AppleLANConnector.requestData(host: host, pairing: false, device: "iPad",
                                                       settings: .init(), network: selected)
        let localFields = try XCTUnwrap(JSONSerialization.jsonObject(with: local) as? [String: Any])
        XCTAssertNil(localFields["network"])
        XCTAssertNil(localFields["force_relay"])
        let remote = try AppleLANConnector.requestData(host: host, pairing: false, device: "iPad",
                                                        settings: .init(), wan: true, network: selected, forceRelay: true)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: remote) as? [String: Any])
        let network = try XCTUnwrap(fields["network"] as? [String: String])
        XCTAssertEqual(fields["force_relay"] as? Bool, true)
        XCTAssertTrue(network["password"] == selected.password && network["profile"] == selected.profile)
        try store.forget(id: host.id)
        XCTAssertEqual(try store.credentials(id: other.id, pairing: false).identity, Data([3]))
        XCTAssertEqual(memory.items.count, 1)
    }

    func testRelayPairingCommitsGrantAndSettingsTogether() async throws {
        var settings = try configured()
        settings.mode = .relay
        let memory = Memory()
        let certificate: [UInt8] = [3, 5, 8]
        let id = try XCTUnwrap(AppleRustClientCore.certificateFingerprint(der: Data(certificate)))
        let confirmation = try XCTUnwrap(AppleRustClientCore.confirmationCode(hostId: id, pin: "1234"))
        let record: [String: Any] = ["uuid": "host", "client_id": String(repeating: "c", count: 64),
                                     "certificate": certificate]
        let grant = try JSONSerialization.data(withJSONObject: [
            "name": "Office", "id": id, "port": 47989, "record": record
        ])
        let paired = try await WANPairing.pair(code: "AB23CD45", settings: settings, store: memory.store,
                                                exchange: { owner, input, _ in
            let fields = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any]
            let network = fields?["network"] as? [String: String]
            XCTAssertEqual(fields?.keys.sorted(), ["device_name", "network"])
            XCTAssertEqual(network?["mode"], "relay")
            XCTAssertTrue(network?["profile"] == settings.profile && network?["password"] == settings.password)
            XCTAssertEqual(owner.session.redeemPairCode(attempt: owner.attempt), "AB23CD45")
            XCTAssertEqual(owner.notify(3, Data(id.utf8)), 1)
            XCTAssertTrue(owner.session.authorizing(attempt: owner.attempt))
            XCTAssertEqual(owner.notify(1, Data(confirmation.utf8)), 1)
            XCTAssertTrue(memory.items.isEmpty)
            XCTAssertEqual(owner.notify(2, grant), 1)
            XCTAssertTrue(owner.session.commitPairing(attempt: owner.attempt, hostId: id, hostName: "Office"))
            return 1
        }) { _ in }
        XCTAssertEqual(paired.id, id)
        XCTAssertEqual(memory.inserts, 1)
        XCTAssertEqual(memory.updates, 0)
        let pair = try memory.store.credentials(id: id, pairing: false)
        XCTAssertEqual(pair.wan, settings)
        XCTAssertEqual(pair.identity, Data([1]))
        let hint = try XCTUnwrap(memory.items[id]?[kSecAttrGeneric as String] as? Data)
        XCTAssertNil(hint.range(of: Data("secret".utf8)))
        XCTAssertNil(hint.range(of: Data("signal.example".utf8)))
    }
}
