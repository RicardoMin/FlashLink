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
            (.leaveRestore, "leave_restore"), (.leaveLock, "leave_lock"), (.list, "list"), (.select("A_0-x"), "select"),
            (.desktop, "desktop"), (.virtual(AppleVideoSize(width: 2048, height: 1536)), "virtual")
        ]
        for (action, verb) in actions {
            let data = try Transport.request(action, to: target)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["id"] as? String, host.id)
            XCTAssertEqual(json["address"] as? String, host.address)
            XCTAssertEqual(json["port"] as? Int, Int(host.port))
            XCTAssertEqual(json["action"] as? String, verb)
            XCTAssertEqual(json["display_id"] as? String, verb == "select" ? "A_0-x" : nil)
            XCTAssertEqual(json["width"] as? Int, verb == "virtual" ? 2048 : nil)
            XCTAssertEqual(json["height"] as? Int, verb == "virtual" ? 1536 : nil)
            XCTAssertEqual(json.count, verb == "virtual" ? 6 : (verb == "select" ? 5 : 4))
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

    func testRestrictedDesktopIsScopedToLiveRepliesAndIndependentOfAudioStatus() throws {
        let sample = AppleAudioSample(.init(), level: 0.5)
        let restricted = #"{"status":"ok","desktop_restricted":true}"#
        let busy = #"{"status":"in_use","desktop_restricted":false}"#
        XCTAssertEqual(try reply(busy, .audio(.live, sample)), .live(.inUse, desktopRestricted: false))
        XCTAssertThrowsError(try reply(busy, .heartbeat))
        for action in [LANControlAction.heartbeat, .audio(.live, sample)] {
            XCTAssertEqual(try reply(restricted, action), .live(.ok, desktopRestricted: true))
            XCTAssertEqual(try reply(#"{"status":"denied","desktop_restricted":true}"#, action),
                           .live(.denied, desktopRestricted: true))
            XCTAssertEqual(try reply(#"{"status":"ok"}"#, action), .heartbeat)
            XCTAssertEqual(try reply(#"{"status":"legacy"}"#, action), .legacy)
            for invalid in [
                #"{"status":"legacy","desktop_restricted":true}"#,
                #"{"status":"ok","desktop_restricted":"false"}"#,
                #"{"status":"ok","desktop_restricted":1}"#,
                #"{"status":"ok","desktop_restricted":true,"vk":32}"#,
                #"{"status":"ok","desktop_restricted":false,"reason":"busy"}"#
            ] {
                XCTAssertThrowsError(try reply(invalid, action))
            }
        }
        for action in [LANControlAction.audio(.end, sample), .audio(.handoff, sample), .list, .query] {
            XCTAssertThrowsError(try reply(restricted, action))
        }
        XCTAssertThrowsError(try reply(#"{"status":"on","desktop_restricted":true}"#, .query))
    }

    func testPrimaryPixelsAndVirtualDriverHintsAreDistinctFromResizeConfirmation() throws {
        let primary = #"{"status":"ok","desktop":{"size":{"width":65535,"height":1},"isVirtual":false,"modes":[]}}"#
        XCTAssertEqual(try reply(primary, .desktop), .desktop(AppleLANDesktop(
            size: AppleVideoSize(width: 65_535, height: 1), isVirtual: false, modes: []
        )))
        let size = AppleVideoSize(width: 2048, height: 1536)
        let mode = #"{"width":2048,"height":1536}"#
        let query = #"{"status":"ok","desktop":{"size":{"width":1920,"height":1080},"isVirtual":true,"modes":[\#(mode)]}}"#
        XCTAssertEqual(try reply(query, .desktop), .desktop(AppleLANDesktop(
            size: AppleVideoSize(width: 1920, height: 1080), isVirtual: true, modes: [size]
        )))
        // A successful set need not repeat the optional driver list.
        let ack = #"{"status":"ok","desktop":{"size":\#(mode),"isVirtual":true,"modes":[]}}"#
        XCTAssertEqual(try reply(ack, .virtual(size)), .desktop(AppleLANDesktop(size: size, isVirtual: true, modes: [])))
        XCTAssertEqual(try reply(#"{"status":"legacy"}"#, .desktop), .legacy)
        XCTAssertEqual(try reply(#"{"status":"unavailable"}"#, .desktop), .unavailable(""))
        XCTAssertEqual(try reply(#"{"status":"unavailable"}"#, .virtual(size)), .unavailable(""))
        XCTAssertThrowsError(try reply(query, .virtual(size)))
        XCTAssertThrowsError(try reply(ack.replacingOccurrences(of: "true", with: "false"), .virtual(size)))
        XCTAssertThrowsError(try reply(ack, .heartbeat))
        XCTAssertThrowsError(try reply(ack, .list))
        XCTAssertThrowsError(try reply(#"{"status":"ok"}"#, .desktop))
        XCTAssertThrowsError(try reply(#"{"status":"unavailable","reason":"拒绝"}"#, .desktop))
        XCTAssertThrowsError(try reply(primary.replacingOccurrences(of: "65535", with: "65536"), .desktop))
        XCTAssertThrowsError(try reply(primary.replacingOccurrences(of: "65535", with: "0"), .desktop))
    }

    func testVirtualDimensionsAndModeListAreBoundedBeforeAndAfterFFI() throws {
        let size = #"{"width":1920,"height":1080}"#
        func desktop(_ modes: String, virtual: Bool = true) -> String {
            #"{"status":"ok","desktop":{"size":\#(size),"isVirtual":\#(virtual),"modes":[\#(modes)]}}"#
        }
        for (w, h) in [(62, 64), (66, 65), (4096, 2162), (4098, 64), (Int.max, Int.max), (-1, 100)] {
            let mode = AppleVideoSize(width: w, height: h)
            XCTAssertThrowsError(try Transport.request(.virtual(mode), to: target))
            XCTAssertThrowsError(try reply(desktop(#"{"width":\#(w),"height":\#(h)}"#), .desktop))
        }
        XCTAssertNoThrow(try Transport.request(.virtual(AppleVideoSize(width: 4096, height: 2160)), to: target))
        XCTAssertThrowsError(try reply(desktop(size, virtual: false), .desktop))
        XCTAssertThrowsError(try reply(desktop("\(size),\(size)"), .desktop))
        let oversized = (32...115).map { #"{"width":64,"height":\#(2 * $0)}"# }.joined(separator: ",")
        XCTAssertThrowsError(try reply(desktop(oversized), .desktop))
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
