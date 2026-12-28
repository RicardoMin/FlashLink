// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import Security
import XCTest

final class AppleLANConnectorTests: XCTestCase {
    private let hostID = String(repeating: "a", count: 64)

    private var first: AppleDiscoveredHost {
        AppleDiscoveredHost(id: hostID, name: "Studio 2", address: "192.168.1.8", port: 47989)
    }

    private var second: AppleDiscoveredHost {
        AppleDiscoveredHost(id: String(repeating: "b", count: 64), name: "Studio 10", address: "10.1.0.8", port: 51000)
    }

    /// Simulate Security.framework calls without accessing the app's actual Keychain.
    private final class MemoryStore {
        var items: [String: [String: Any]] = [:]
        var generated = 0
        var reads = 0
        var locked = false
        var failSave = false
        var storage: LANKeychain {
            LANKeychain(copyItem: read, addItem: add, deleteItem: delete, updateItem: update, generate: {
                self.generated += 1
                return Data([UInt8(self.generated)])
            })
        }

        private func read(_ query: [String: Any]) -> (OSStatus, Any?) {
            if locked { return (errSecInteractionNotAllowed, nil) }
            if query[kSecMatchLimit as String] as? String == kSecMatchLimitAll as String {
                XCTAssertEqual(query[kSecReturnAttributes as String] as? Bool, true)
                XCTAssertNil(query[kSecReturnData as String])
                XCTAssertNil(query[kSecAttrAccount as String])
                if items.isEmpty { return (errSecItemNotFound, nil) }
                let attributes = items.values.map { $0.filter { $0.key != kSecValueData as String } }
                return (errSecSuccess, attributes)
            }
            reads += 1
            guard let account = query[kSecAttrAccount as String] as? String,
                  let item = items[account] else { return (errSecItemNotFound, nil) }
            return (errSecSuccess, item[kSecValueData as String])
        }

        private func add(_ item: [String: Any]) -> OSStatus {
            XCTAssertEqual(item[kSecUseDataProtectionKeychain as String] as? Bool, true)
            XCTAssertNil(item[kSecAttrSynchronizable as String])
            XCTAssertEqual(item[kSecAttrAccessible as String] as? String,
                           kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
            guard let account = item[kSecAttrAccount as String] as? String,
                  let bytes = item[kSecValueData as String] as? Data else { return errSecParam }
            XCTAssertTrue(bytes.starts(with: Data("bplist".utf8)))
            if locked || failSave { return errSecInteractionNotAllowed }
            guard items[account] == nil else { return errSecDuplicateItem }
            items[account] = item
            return errSecSuccess
        }

        private func delete(_ query: [String: Any]) -> OSStatus {
            guard let account = query[kSecAttrAccount as String] as? String else { return errSecParam }
            items.removeValue(forKey: account)
            return errSecSuccess
        }

        private func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
            XCTAssertEqual(Array(changes.keys), [kSecAttrGeneric as String])
            guard let account = query[kSecAttrAccount as String] as? String,
                  let item = items[account] else { return errSecItemNotFound }
            XCTAssertEqual(query[kSecAttrService as String] as? String, item[kSecAttrService as String] as? String)
            items[account]?[kSecAttrGeneric as String] = changes[kSecAttrGeneric as String]
            return errSecSuccess
        }
    }

    func testIdentityIsFreshForEachHostAndAfterForgetting() throws {
        let memory = MemoryStore()
        let store = memory.storage
        let a = try store.credentials(id: first.id, pairing: true)
        let b = try store.credentials(id: second.id, pairing: true)
        XCTAssertTrue(a.identity != b.identity)
        XCTAssertTrue(memory.items.isEmpty)
        try store.save(host: first, identity: a.identity, record: Data([11]))
        try store.save(host: second, identity: b.identity, record: Data([22]))
        XCTAssertEqual(memory.items.count, 2)
        XCTAssertThrowsError(try store.credentials(id: first.id, pairing: true))
        XCTAssertThrowsError(try store.save(host: first, identity: b.identity, record: Data([33])))
        let restored = try store.credentials(id: first.id, pairing: false)
        XCTAssertTrue(restored.identity == a.identity && restored.record == Data([11]))
        XCTAssertEqual(memory.generated, 2)
        try store.forget(id: first.id)
        try store.forget(id: first.id)
        XCTAssertThrowsError(try store.credentials(id: first.id, pairing: false))
        XCTAssertEqual(memory.generated, 2)
        let replacement = try store.credentials(id: first.id, pairing: true)
        XCTAssertTrue(replacement.identity != a.identity)
        XCTAssertTrue(try store.credentials(id: second.id, pairing: false).identity == b.identity)
        XCTAssertEqual(memory.generated, 3)
    }

    func testFailedSaveAndAbandonedRequestLeaveNoReusableIdentity() throws {
        let memory = MemoryStore()
        let store = memory.storage
        let abandoned = try store.credentials(id: hostID, pairing: true)
        let attempt = try store.credentials(id: hostID, pairing: true)
        XCTAssertTrue(abandoned.identity != attempt.identity)
        memory.failSave = true
        XCTAssertThrowsError(try store.save(host: first, identity: attempt.identity, record: Data([1])))
        XCTAssertTrue(memory.items.isEmpty)
        XCTAssertThrowsError(try store.credentials(id: hostID, pairing: false))
        memory.failSave = false
        let retry = try store.credentials(id: hostID, pairing: true)
        XCTAssertTrue(retry.identity != attempt.identity)
        try store.save(host: first, identity: retry.identity, record: Data([2]))
        XCTAssertTrue(try store.credentials(id: hostID, pairing: false).identity == retry.identity)
    }

    func testRustGeneratesFreshIdentityWithoutWritingUntilCommit() throws {
        let memory = MemoryStore()
        var store = memory.storage
        store.generate = LANKeychain().generate
        let firstAttempt = try store.credentials(id: hostID, pairing: true)
        let retry = try store.credentials(id: hostID, pairing: true)
        XCTAssertFalse(firstAttempt.identity.isEmpty)
        XCTAssertTrue(firstAttempt.identity != retry.identity)
        XCTAssertTrue(firstAttempt.record.isEmpty && retry.record.isEmpty)
        XCTAssertTrue(memory.items.isEmpty)
    }

    func testLockedStoreCannotMintOrReplaceCredentials() throws {
        let memory = MemoryStore()
        let store = memory.storage
        try store.save(host: first, identity: Data([1]), record: Data([2]))
        memory.locked = true
        for pairing in [true, false] {
            XCTAssertThrowsError(try store.credentials(id: hostID, pairing: pairing)) { error in
                XCTAssertEqual(error as? LANFailure, .keychain)
            }
        }
        XCTAssertThrowsError(try store.forget(id: hostID))
        XCTAssertEqual(memory.items.count, 1)
        XCTAssertEqual(memory.generated, 0)
    }

    func testDamagedRecordCanBeListedAndForgottenButNotReplaced() throws {
        let memory = MemoryStore()
        let store = memory.storage
        let empty = try PropertyListEncoder().encode(LANKeychain.Credentials(identity: Data(), record: Data([3])))
        for corrupt in [Data(), Data([1, 2, 3]), empty] {
            try store.save(host: first, identity: Data([1]), record: Data([2]))
            memory.items[hostID]?[kSecValueData as String] = corrupt
            XCTAssertTrue(try store.contains(id: hostID))
            XCTAssertEqual(try store.savedHosts(), [first])
            XCTAssertThrowsError(try store.credentials(id: hostID, pairing: false)) { error in
                XCTAssertEqual(error as? LANFailure, .corruptRecord)
            }
            XCTAssertThrowsError(try store.credentials(id: hostID, pairing: true))
            try store.forget(id: hostID)
        }
        XCTAssertEqual(memory.generated, 0)
    }

    func testListAndAddressUpdatesTouchOnlyPublicHints() throws {
        let memory = MemoryStore()
        let store = memory.storage
        XCTAssertEqual(try store.savedHosts(), [])
        try store.save(host: second, identity: Data([3]), record: Data([4]))
        try store.save(host: first, identity: Data([1]), record: Data([2]))
        XCTAssertEqual(try store.savedHosts(), [first, second])
        let moved = AppleDiscoveredHost(id: hostID, name: first.name, address: "172.16.1.2", port: 51000)
        try store.recordAddress(host: moved)
        XCTAssertEqual(try store.savedHosts(), [moved, second])
        XCTAssertEqual(memory.reads, 0)
        let restored = try store.credentials(id: hostID, pairing: false)
        XCTAssertTrue(restored.identity == Data([1]) && restored.record == Data([2]))
        memory.items[hostID]?[kSecAttrGeneric as String] = Data([0])
        XCTAssertEqual(try store.savedHosts(), [second])
        try store.forget(id: hostID)
        XCTAssertThrowsError(try store.recordAddress(host: moved))
        XCTAssertEqual(try store.savedHosts(), [second])
    }

    func testAddressHintsRejectMalformedHosts() {
        for invalid in [
            AppleDiscoveredHost(id: "bad", name: "PC", address: "10.1.2.3", port: 47989),
            AppleDiscoveredHost(id: hostID, name: "PC\n", address: "10.1.2.3", port: 47989),
            AppleDiscoveredHost(id: hostID, name: "PC", address: "127.0.0.1", port: 47989),
            AppleDiscoveredHost(id: hostID, name: "PC", address: "10.1.2.3", port: 65535)
        ] {
            XCTAssertFalse(LANKeychain.validHint(invalid))
        }
    }

    func testInvalidHostAndCancelledPreparationNeverReachKeychain() async {
        let host = AppleDiscoveredHost(id: "", name: "PC", address: "10.0.0.10", port: 47989)
        XCTAssertThrowsError(try AppleLANConnector.isPaired(host: host))
        XCTAssertThrowsError(try AppleLANConnector.forget(host: host))
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AppleLANConnector.prepare(
                host: host, requestID: 1, attempt: 1, pairing: true, onCode: { _ in XCTFail("Unexpected code") }
            )
        }
        do {
            _ = try await task.value
            XCTFail("Unexpected result")
        } catch is CancellationError {
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testWANOnlyReusesThePairedHostAndOriginalAddress() async throws {
        let request = try AppleLANConnector.requestData(
            host: first, pairing: false, device: "iPad", settings: .init(), wan: true
        )
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: request) as? [String: Any])
        XCTAssertEqual(fields["id"] as? String, first.id)
        XCTAssertEqual(fields["address"] as? String, first.address)
        XCTAssertEqual(fields["port"] as? Int, Int(first.port))
        XCTAssertEqual(fields["pairing"] as? Bool, false)
        XCTAssertEqual(fields["wan"] as? Bool, true)
        let lan = try AppleLANConnector.requestData(host: first, pairing: false, device: "iPad", settings: .init())
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: lan) as? [String: Any])
        XCTAssertNil(original["wan"])
        XCTAssertThrowsError(try AppleLANConnector.requestData(
            host: first, pairing: true, device: "iPad", settings: .init(), wan: true
        ))
        do {
            _ = try await AppleLANConnector.prepare(
                host: first, requestID: 1, attempt: 1, pairing: true, wan: true
            ) { _ in XCTFail("WAN never pairs") }
            XCTFail("WAN pairing must be rejected before reading the Keychain")
        } catch LANFailure.invalid {}
    }

    private final class Notices: @unchecked Sendable {
        private let lock = NSLock()
        private var messages: [String?] = []

        func receive(_ code: String?) { lock.withLock { messages.append(code) } }
        var values: [String?] { lock.withLock { messages } }
    }

    private struct Grant {
        let host: AppleDiscoveredHost
        let confirmation: String
        let payload: Data

        init(name: String = "Studio", replaceCertificate: Bool = false) throws {
            let certificate: [UInt8] = [3, 5, 8]
            let id = try XCTUnwrap(AppleRustClientCore.certificateFingerprint(der: Data(certificate)))
            host = AppleDiscoveredHost(id: id, name: name, address: "", port: 47989)
            confirmation = try XCTUnwrap(AppleRustClientCore.confirmationCode(hostId: id, pin: "1234"))
            let record: [String: Any] = ["uuid": "host-a", "client_id": String(repeating: "c", count: 64),
                                         "certificate": replaceCertificate ? [UInt8(0)] : certificate]
            payload = try JSONSerialization.data(withJSONObject: [
                "name": name, "id": id, "port": 47989, "record": record
            ])
        }

        func begin(_ owner: WANPairing) {
            let session = owner.session
            XCTAssertEqual(session.normalizedTarget, "pair.invalid")
            XCTAssertEqual(session.redeemPairCode(attempt: owner.attempt), "AB23CD45")
            XCTAssertNil(session.redeemPairCode(attempt: owner.attempt))
            XCTAssertEqual(owner.notify(3, Data(host.id.utf8)), 1)
            XCTAssertTrue(session.authorizing(attempt: owner.attempt))
            XCTAssertEqual(owner.notify(1, Data(confirmation.utf8)), 1)
        }

        func commit(_ owner: WANPairing) {
            XCTAssertEqual(owner.notify(2, payload), 1)
            XCTAssertTrue(owner.session.commitPairing(attempt: owner.attempt, hostId: host.id, hostName: host.name))
        }
    }

    func testWANPairingStoresOneGrantAndUsesOnlyItsIdentityForLaunch() async throws {
        let memory = MemoryStore()
        let store = memory.storage
        let grant = try Grant()
        let notices = Notices()
        let host = try await WANPairing.pair(code: "ab23-cd45", store: store, exchange: { worker, input, key in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(key, Data([1]))
            let fields = try? JSONDecoder().decode([String: String].self, from: input)
            XCTAssertEqual(fields?.keys.sorted(), ["device_name"])
            grant.begin(worker)
            XCTAssertTrue(memory.items.isEmpty)
            grant.commit(worker)
            return 1
        }) { notices.receive($0) }
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        XCTAssertEqual(notices.values, [grant.confirmation, nil])
        XCTAssertEqual(host, grant.host)
        XCTAssertTrue(host.isWANOnly)
        XCTAssertEqual(host.endpoint, "")
        XCTAssertEqual(try store.savedHosts(), [host])
        let pair = try store.credentials(id: host.id, pairing: false)
        XCTAssertEqual(pair.identity, Data([1]))
        let record = try XCTUnwrap(JSONSerialization.jsonObject(with: pair.record) as? [String: Any])
        XCTAssertEqual(record.keys.sorted(), ["certificate", "client_id", "uuid"])
        XCTAssertEqual(record["certificate"] as? [Int], [3, 5, 8])

        XCTAssertFalse(LANKeychain.validHint(host))
        XCTAssertThrowsError(try store.recordAddress(host: host))
        let statuses = try await AppleLANReachability.check([host]) { _ in
            XCTFail("No UDP lookup for WAN-only hosts")
            return host
        }
        XCTAssertTrue(statuses.isEmpty)
        for pairing in [false, true] {
            XCTAssertThrowsError(try AppleLANConnector.requestData(
                host: host, pairing: pairing, device: "iPad", settings: .init()
            ))
        }
        XCTAssertThrowsError(try AppleLANConnector.requestData(
            host: first, pairing: false, device: "iPad", settings: .init(), justPaired: true
        ))
        for initial in [true, false] {
            let packet = try AppleLANConnector.requestData(
                host: host, pairing: false, device: "iPhone", settings: .init(), wan: true, justPaired: initial
            )
            let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: packet) as? [String: Any])
            XCTAssertEqual(fields["address"] as? String, "")
            XCTAssertEqual(fields["wan"] as? Bool, true)
            XCTAssertEqual(fields["just_paired"] as? Bool, initial ? true : nil)
            XCTAssertNil(fields["code"])
        }
        let heartbeat = try AppleLANControlTransport.request(
            .heartbeat, to: LANControlTarget(host: host, request: 1, attempt: 1)
        )
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: heartbeat) as? [String: Any])
        XCTAssertEqual(fields["address"] as? String, "")
        let local = AppleDiscoveredHost(id: host.id, name: host.name, address: "10.0.0.5", port: 48000)
        try store.recordAddress(host: local)
        XCTAssertEqual(try store.savedHosts(), [local])
        XCTAssertEqual(try store.credentials(id: host.id, pairing: false).identity, pair.identity)
    }

    func testWANPairingRustABIRejectsUnusableIdentityBeforeSignaling() async throws {
        // The injected store generates a one-byte identity that cannot sign
        // a locate. Exercise the actual C boundary without any network I/O.
        let memory = MemoryStore()
        do {
            _ = try await WANPairing.pair(code: "AB23CD45", store: memory.storage) { _ in
                XCTFail("Invalid credentials cannot request authorization")
            }
            XCTFail("Invalid credentials accepted")
        } catch LANFailure.identity {
        } catch LANFailure.wanUnavailable {
            // macOS direct-clang builds omit native ICE.
        }
        XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        XCTAssertTrue(memory.items.isEmpty)
        XCTAssertEqual(memory.generated, 1)
    }

    func testWANPairingRejectsInvalidCodeLockedStoreAndExistingGrant() async throws {
        let memory = MemoryStore()
        let store = memory.storage
        do {
            _ = try await WANPairing.pair(code: "0000-1111", store: store, exchange: { _, _, _ in
                XCTFail("Invalid code must not reach the exchange")
                return -14
            }) { _ in XCTFail("Unexpected confirmation") }
            XCTFail("Invalid code accepted")
        } catch LANFailure.invalidPairCode {}
        XCTAssertEqual(memory.generated, 0)
        let host = first
        try store.save(host: host, identity: Data([9]), record: Data([2]))
        for locked in [true, false] {
            memory.locked = locked
            do {
                _ = try await WANPairing.pair(code: "AB23CD45", store: store, exchange: { worker, _, _ in
                    XCTAssertEqual(worker.notify(3, Data(host.id.utf8)), 0)
                    return -15
                }) { _ in XCTFail("Existing records must not be reauthorized") }
                XCTFail("Duplicate accepted")
            } catch {
                XCTAssertEqual(error as? LANFailure, locked ? .keychain : .alreadyPaired)
            }
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        }
        XCTAssertEqual(try store.credentials(id: host.id, pairing: false).identity, Data([9]))
    }

    func testWANPairingRejectsCertificateSwapOrFailedPersistenceAndClearsConfirmation() async throws {
        for swap in [true, false] {
            let grant = try Grant(replaceCertificate: swap)
            let memory = MemoryStore()
            memory.failSave = !swap
            let notices = Notices()
            do {
                _ = try await WANPairing.pair(code: "AB23CD45", store: memory.storage, exchange: { worker, _, _ in
                    grant.begin(worker)
                    XCTAssertEqual(worker.notify(2, grant.payload), 0)
                    return -6
                }) { notices.receive($0) }
                XCTFail("Unverified or unsaved grant accepted")
            } catch {
                XCTAssertEqual(error as? LANFailure, swap ? .identity : .keychain)
            }
            XCTAssertEqual(notices.values, [grant.confirmation, nil])
            XCTAssertTrue(memory.items.isEmpty)
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
        }
    }

    func testWANPairingCancellationKeepsOnlyAnAlreadyCommittedGrant() async throws {
        for committed in [false, true] {
            let grant = try Grant(name: "Office\u{202E}")
            let memory = MemoryStore()
            let notices = Notices()
            let ready = expectation(description: "waiting for consent")
            let resume = DispatchSemaphore(value: 0)
            let task = Task {
                try await WANPairing.pair(code: "AB23CD45", store: memory.storage, exchange: { worker, _, _ in
                    grant.begin(worker)
                    ready.fulfill()
                    XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
                    if committed { grant.commit(worker) }
                    return committed ? 1 : -9
                }) { notices.receive($0) }
            }
            await fulfillment(of: [ready], timeout: 3)
            task.cancel()
            resume.signal()
            do {
                _ = try await task.value
                XCTFail("Cancellation should suppress launch")
            } catch is CancellationError {}
            XCTAssertEqual(AppleClientSession.currentSeatPhase, .idle)
            XCTAssertEqual(notices.values, [grant.confirmation, nil])
            let hosts = try memory.storage.savedHosts()
            XCTAssertEqual(hosts.map { $0.name }, committed ? ["Windows 电脑"] : [])
        }
    }

    @MainActor
    func testQUICCompatibilityAndSignalFailuresStayDistinctThroughDiagnostics() {
        let cases: [(Int32, LANFailure, AppleConnectionDiagnostics.Event, String)] = [
            (-28, .wanNoQUIC, .noQUIC, "1.3.0"),
            (-29, .wanSignalAuth, .signalAuth, "401"),
            (-30, .wanSignalCapabilities, .signalCapabilities, "信令服务"),
            (-31, .wanRateLimit, .rateLimit, "429")
        ]
        for (status, expected, event, hint) in cases {
            let failure = LANFailure.from(status, wan: true)
            XCTAssertEqual(failure as? LANFailure, expected)
            XCTAssertEqual(expected.recoveryKind, .setup)
            XCTAssertEqual(AppleLANConnector.suggestsManualLAN(after: failure),
                           expected == .wanNoQUIC || expected == .wanSignalCapabilities)
            let log = AppleConnectionLog(first, pairing: false, now: 10, defaults: nil)
            log.mark(.classify(failure), at: 20)
            XCTAssertEqual(log.record.steps.last?.event, event)
            XCTAssertEqual(log.record.result, failure.localizedDescription)
            XCTAssertTrue(log.record.result.contains(hint))
            XCTAssertFalse(log.record.text.contains(first.address))
            XCTAssertEqual(log.record.result.contains("时区"), expected == .wanSignalAuth)
        }
        XCTAssertFalse(AppleLANConnector.suggestsManualLAN(after: LANFailure.identity))
        XCTAssertFalse(LANFailure.wanUnavailable.localizedDescription.contains("系统时间"))
    }

    func testRustErrorMapping() {
        let failures: [LANFailure] = [.invalid, .identity, .revoked, .network, .authorization, .keychain, .desktop, .busy]
        for (index, expected) in failures.enumerated() {
            XCTAssertEqual(LANFailure.from(-Int32(index + 1)) as? LANFailure, expected)
        }
        XCTAssertTrue(LANFailure.from(-9) is CancellationError)
        XCTAssertEqual(LANFailure.from(-10) as? LANFailure, .protocolError)
        XCTAssertEqual(LANFailure.from(-4, wan: true) as? LANFailure, .wanDirect)
        XCTAssertEqual(LANFailure.from(-11) as? LANFailure, .wanUnavailable)
        XCTAssertEqual(LANFailure.from(-12) as? LANFailure, .wanDirect)
        XCTAssertEqual(LANFailure.from(-13) as? LANFailure, .wanOffline)
        XCTAssertEqual(LANFailure.from(-14) as? LANFailure, .invalidPairCode)
        XCTAssertEqual(LANFailure.from(-15) as? LANFailure, .alreadyPaired)
        XCTAssertEqual(LANFailure.from(-16) as? LANFailure, .wanRelay)
        XCTAssertEqual(LANFailure.from(-17) as? WANSettingsError, .profile)
        XCTAssertEqual(LANFailure.from(-18) as? WANSettingsError, .relay)
        XCTAssertEqual(LANFailure.from(-19) as? LANFailure, .wanBackup)
        XCTAssertEqual(LANFailure.from(-20) as? LANFailure, .wanRelaySetup)
        XCTAssertEqual(LANFailure.from(-21) as? LANFailure, .wanSignalNetwork)
        XCTAssertEqual(LANFailure.wanSignalNetwork.recoveryKind, .transport)
        XCTAssertEqual(LANFailure.wanRelay.recoveryKind, .transport)
        XCTAssertEqual(LANFailure.wanRelaySetup.recoveryKind, .setup)
        XCTAssertEqual(LANFailure.wanUnavailable.recoveryKind, .setup)
        XCTAssertEqual(LANFailure.wanDirect.recoveryKind, .transport)
        XCTAssertEqual(LANFailure.wanOffline.recoveryKind, .transport)
    }
}
