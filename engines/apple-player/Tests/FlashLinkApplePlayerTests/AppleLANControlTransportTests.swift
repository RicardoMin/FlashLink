// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import Security
import XCTest

final class AppleLANControlTransportTests: XCTestCase {
    private typealias Transport = AppleLANControlTransport
    private let host = AppleDiscoveredHost(id: String(repeating: "c", count: 64),
                                           name: "工作电脑", address: "192.168.1.4", port: 47989)
    private var target: LANControlTarget { LANControlTarget(host: host, request: 17, attempt: 2) }

    func testOnlySelectionIncludesADisplayAndNoCredentialsEnterRequestJSON() throws {
        let actions: [(LANControlAction, String)] = [
            (.heartbeat, "heartbeat"), (.query, "query"), (.on, "on"), (.off, "off"),
            (.leaveRestore, "leave_restore"), (.leaveLock, "leave_lock"), (.list, "list"), (.select("A_0-x"), "select")
        ]
        for (action, verb) in actions {
            let data = try Transport.request(action, to: target)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["id"] as? String, host.id)
            XCTAssertEqual(json["address"] as? String, host.address)
            XCTAssertEqual(json["port"] as? Int, Int(host.port))
            XCTAssertEqual(json["action"] as? String, verb)
            XCTAssertEqual(json["display_id"] as? String, verb == "select" ? "A_0-x" : nil)
            XCTAssertEqual(json.count, verb == "select" ? 5 : 4)
        }
        for id in ["", "-", "a b", "screen\non", "A/B", "a.", "显示器", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try Transport.request(.select(id), to: target))
        }
        let external = AppleDiscoveredHost(id: host.id, name: host.name, address: "203.0.113.4", port: host.port)
        for invalid in [LANControlTarget(host: external, request: 1, attempt: 1),
                        LANControlTarget(host: host, request: 0, attempt: 1),
                        LANControlTarget(host: host, request: 1, attempt: -1)] {
            XCTAssertThrowsError(try Transport.request(.query, to: invalid))
        }
    }

    private func reply(_ json: String, _ action: LANControlAction) throws -> LANControlReply {
        try Transport.decode(Data(json.utf8), for: action)
    }

    func testPrivacyUsesHostStateAndRejectsMismatchedReplies() throws {
        XCTAssertEqual(try reply(#"{"status":"ok"}"#, .heartbeat), .heartbeat)
        XCTAssertEqual(try reply(#"{"status":"preparing"}"#, .on), .preparing)
        XCTAssertEqual(try reply(#"{"status":"off"}"#, .on), .off)
        XCTAssertEqual(try reply(#"{"status":"on"}"#, .off), .on)
        XCTAssertEqual(try reply(#"{"status":"legacy"}"#, .query), .legacy)
        XCTAssertEqual(try reply(#"{"status":"leaving"}"#, .leaveLock), .leaving)
        XCTAssertEqual(try reply(#"{"status":"unavailable","reason":"需要更新驱动"}"#, .query), .unavailable("需要更新驱动"))
        XCTAssertThrowsError(try reply(#"{"status":"unavailable","reason":"开\u202E关"}"#, .query))
        XCTAssertThrowsError(try reply(#"{"status":"unavailable"}"#, .on))
        XCTAssertThrowsError(try reply(#"{"status":"on"}"#, .leaveRestore))
        XCTAssertThrowsError(try reply(#"{"status":"leaving"}"#, .query))
        XCTAssertThrowsError(try reply(#"{"status":"on","current":"A"}"#, .query))
        XCTAssertThrowsError(try reply(#"{"status":"on"}"#, .heartbeat))
        XCTAssertThrowsError(try reply(#"{"status":"ok"}"#, .list))
        XCTAssertThrowsError(try reply(#"{"status":"unknown"}"#, .query))
    }

    func testDisplaySnapshotRequiresUniqueIDsAndAnExistingCurrentDisplay() throws {
        let first = #"{"id":"x","name":"同名显示器"}"#
        let second = #"{"id":"y","name":"同名显示器"}"#
        let items = [AppleLANDisplay(id: "x", name: "同名显示器"), AppleLANDisplay(id: "y", name: "同名显示器")]
        let list = #"{"status":"ok","displays":[\#(first),\#(second)]}"#
        XCTAssertEqual(try reply(list, .list), .displays(current: nil, items: items))
        let snapshot = #"{"status":"ok","current":"y","displays":[\#(first),\#(second)]}"#
        XCTAssertEqual(try reply(snapshot, .select("x")), .displays(current: "y", items: items))
        XCTAssertEqual(try reply(#"{"status":"private"}"#, .select("x")), .privateDisplay)
        XCTAssertEqual(try reply(#"{"status":"unavailable"}"#, .list), .unavailable(""))
        XCTAssertThrowsError(try reply(list, .heartbeat))
        let tooMany = (1...33).map { #"{"id":"D\#($0)","name":"屏幕"}"# }.joined(separator: ",")
        for json in [
            #"{"status":"ok","current":"y","displays":[\#(first)]}"#,
            #"{"status":"ok","displays":[\#(first),\#(first)]}"#,
            #"{"status":"ok","displays":[]}"#,
            #"{"status":"ok","displays":[\#(tooMany)]}"#,
            #"{"status":"ok","displays":[{"id":"-","name":"显示器"}]}"#,
            #"{"status":"ok","displays":[{"id":"a","name":"x\ny"}]}"#,
            #"{"status":"ok","displays":[{"id":"a","name":""}]}"#
        ] {
            XCTAssertThrowsError(try reply(json, .list)) { XCTAssertEqual($0 as? LANFailure, .protocolError) }
        }
    }

    func testFieldLimitsUseTheWireUnitsForIDsNamesAndReasons() throws {
        let id = String(repeating: "A", count: 128)
        let name = String(repeating: "屏", count: 64)
        let reason = String(repeating: "忙", count: 163)
        XCTAssertNoThrow(try Transport.request(.select(id), to: target))
        XCTAssertNoThrow(try reply(#"{"status":"ok","displays":[{"id":"\#(id)","name":"\#(name)"}]}"#, .list))
        XCTAssertThrowsError(try reply(#"{"status":"ok","displays":[{"id":"x","name":"\#(name)!"}]}"#, .list))
        XCTAssertNoThrow(try reply(#"{"status":"unavailable","reason":"\#(reason)"}"#, .query))
        XCTAssertThrowsError(try reply(#"{"status":"unavailable","reason":"\#(reason)!"}"#, .query))
    }

    private static func store(_ id: String, missing: Bool = false) -> LANKeychain {
        LANKeychain(copyItem: { query in
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertEqual(query[kSecAttrAccount as String] as? String, id)
            if missing { return (errSecItemNotFound, nil) }
            let pair = LANKeychain.Credentials(identity: Data([1]), record: Data([2]))
            return (errSecSuccess, try? PropertyListEncoder().encode(pair))
        }, generate: {
            XCTFail("Control requests must never create an identity")
            throw LANFailure.invalid
        })
    }

    func testMissingPairingStopsBeforeTransportAndFFIErrorsStayTyped() async throws {
        let id = host.id
        do {
            _ = try await Transport.send(.list, to: target, store: { Self.store(id, missing: true) }) { _, _, _, _, _ in
                XCTFail("No transport call without a pairing")
                return 0
            }
            XCTFail("Missing pairing accepted")
        } catch LANFailure.missingRecord {}
        let failures: [(Int32, LANFailure)] = [(-2, .identity), (-3, .revoked), (-4, .network), (32_769, .protocolError)]
        for (status, expected) in failures {
            do {
                _ = try await Transport.send(.query, to: target, store: { Self.store(id) }) { _, _, _, _, _ in status }
                XCTFail("Unexpected successful reply")
            } catch let failure as LANFailure {
                XCTAssertEqual(failure, expected)
            }
        }
    }

    func testCancellingOneCallSuppressesLateSuccessAndDoesNotCancelHeartbeat() async throws {
        let target = self.target
        let pending = expectation(description: "Control request in flight")
        let resume = DispatchSemaphore(value: 0)
        let task = Task {
            try await Transport.send(.on, to: target, store: { Self.store(target.host.id) }) {
                actual, _, pair, token, output in
                XCTAssertEqual(target, actual)
                XCTAssertEqual(pair.identity, Data([1]))
                XCTAssertEqual(pair.record, Data([2]))
                XCTAssertFalse(Thread.isMainThread)
                pending.fulfill()
                XCTAssertEqual(resume.wait(timeout: .now() + 3), .success)
                XCTAssertTrue(token.isCancelled)
                let bytes = Data(#"{"status":"on"}"#.utf8)
                output.replaceSubrange(0..<bytes.count, with: bytes)
                return Int32(bytes.count)
            }
        }
        await fulfillment(of: [pending], timeout: 2)
        task.cancel()
        resume.signal()
        do {
            _ = try await task.value
            XCTFail("Published a cancelled operation's reply")
        } catch is CancellationError {}
        let beat = try await Transport.send(.heartbeat, to: target, store: { Self.store(target.host.id) }) {
            _, _, _, token, output in
            XCTAssertFalse(token.isCancelled)
            let bytes = Data(#"{"status":"ok"}"#.utf8)
            output.replaceSubrange(0..<bytes.count, with: bytes)
            return Int32(bytes.count)
        }
        XCTAssertEqual(beat, .heartbeat)
    }
}
