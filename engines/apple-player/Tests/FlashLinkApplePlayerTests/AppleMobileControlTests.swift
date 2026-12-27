// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import XCTest

final class AppleMobileControlTests: XCTestCase {
    private let host = AppleDiscoveredHost(id: String(repeating: "c", count: 64), name: "Computer",
                                           address: "192.168.1.4", port: 47989)
    private var target: LANControlTarget { .init(host: host, request: 8, attempt: 2) }

    @MainActor
    func testWireRequestsAndLegacyAudioMigration() throws {
        let old = AppleAudioPreference.load(Data(), legacyComputerAudio: false)
        XCTAssertEqual(old, AppleAudioPreference(route: .controller))
        XCTAssertEqual(AppleAudioPreference.load(Data(), legacyComputerAudio: true).route, .both)
        let value = AppleAudioPreference(route: .host, after: .mute)
        XCTAssertEqual(AppleAudioPreference.load(try JSONEncoder().encode(value), legacyComputerAudio: false), value)
        let sample = AppleAudioSample(value, level: 0.625)
        XCTAssertEqual(sample.volume, 63)
        XCTAssertFalse(sample.muted)
        XCTAssertTrue(AppleAudioSample(value, level: 0).muted)
        XCTAssertEqual(AppleAudioSample(value, level: 1.5).volume, 100)
        XCTAssertEqual(AppleAudioSample(value, level: .nan).volume, 0)
        let data = try AppleLANConnector.requestData(host: host, pairing: false, device: "iPad",
                                                     settings: .init(), smart: true, audio: sample)
        let request = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(request["smart"] as? Bool, true)
        XCTAssertNil(request["wan"])
        let fields = try XCTUnwrap(request["audio"] as? [String: Any])
        XCTAssertEqual(fields["volume"] as? Int, 63)
        XCTAssertEqual(fields["route"] as? String, "host")
        XCTAssertEqual(fields["after"] as? String, "mute")
        XCTAssertEqual(fields["muted"] as? Bool, false)
        XCTAssertThrowsError(try AppleLANConnector.requestData(host: host, pairing: true, device: "iPad",
                                                              settings: .init(), smart: true))
        XCTAssertThrowsError(try AppleLANConnector.requestData(host: host, pairing: false, device: "iPad",
                                                              settings: .init(), wan: true, smart: true))
        XCTAssertTrue(AppleLANPlayback.canRetryWithLegacyAudio(LANFailure.from(-23)))
        XCTAssertFalse(AppleLANPlayback.canRetryWithLegacyAudio(LANFailure.from(-22)))
        XCTAssertFalse(AppleLANPlayback.canRetryWithLegacyAudio(LANFailure.from(-27)))
        XCTAssertFalse(AppleLANPlayback.canRetryWithLegacyAudio(LANFailure.identity))
    }

    func testControlMessagesAreActionScopedAndRejectMalformedCaptures() throws {
        typealias Transport = AppleLANControlTransport
        let token = String(repeating: "b", count: 32)
        let capture = LANControlAction.shortcut(.init(verb: .start, token: token))
        let sample = AppleAudioSample(.init(), level: 0.5)
        let audio = LANControlAction.audio(.live, sample)
        let accepted = Data(#"{"status":"OK","vk":65,"modifiers":6}"#.utf8)
        let ack = Data(#"{"status":"in_use"}"#.utf8)
        XCTAssertEqual(try Transport.decode(accepted, for: capture), .shortcut(.chord(65, [.ctrl, .alt])))
        XCTAssertEqual(try Transport.decode(ack, for: audio), .audioInUse)
        XCTAssertThrowsError(try Transport.decode(accepted, for: audio))
        XCTAssertThrowsError(try Transport.decode(ack, for: .heartbeat))
        for bad in [token.uppercased(), token + "0", "", token + "\n"] {
            XCTAssertThrowsError(try Transport.request(.shortcut(.init(verb: .cancel, token: bad)), to: target))
        }
        for value in [#"{"status":"WAIT","modifiers":1}"#, #"{"status":"OK","vk":0,"modifiers":0}"#,
                      #"{"status":"OK","vk":1,"modifiers":16}"#, #"{"status":"OK","vk":256,"modifiers":0}"#,
                      #"{"status":"APPROVAL","reason":"bad"}"#, #"{"status":"unknown"}"#] {
            XCTAssertThrowsError(try Transport.decode(Data(value.utf8), for: capture))
        }
        for action in [capture, audio, .heartbeat, .leaveLock] {
            XCTAssertThrowsError(try Transport.request(action, to: .init(host: host, request: 0, attempt: 0)))
        }
        for phase in [LANAudioPhase.live, .end, .handoff] {
            let command = try Transport.request(.audio(phase, sample), to: target)
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: command) as? [String: Any])
            XCTAssertEqual(json["action"] as? String, phase.rawValue)
            XCTAssertEqual((json["sample"] as? [String: Any])?["volume"] as? Int, 50)
            XCTAssertNil(json["capture"])
        }
    }

    @MainActor
    func testModifierOnlyAndPhysicalRecordingUseTheGameplayMapping() {
        XCTAssertEqual(AppleShortcut.recorded(vk: 0, modifiers: [.shift, .ctrl])?.label, "Ctrl+Shift")
        XCTAssertNil(AppleShortcut.recorded(vk: 0, modifiers: []))
        XCTAssertNil(AppleShortcut.recorded(vk: 255, modifiers: .meta))
        XCTAssertEqual(AppleShortcut.recorded(usage: 6, modifiers: .meta, swapCommandAndControl: true)?.label, "Ctrl+C")
        XCTAssertEqual(AppleShortcut.recorded(usage: nil, modifiers: .meta, swapCommandAndControl: true)?.label, "Ctrl")
        XCTAssertEqual(AppleShortcut.recorded(usage: 6, modifiers: .meta, swapCommandAndControl: false)?.label, "Win+C")
        XCTAssertNil(AppleShortcut.recorded(usage: 0xE1, modifiers: .shift, swapCommandAndControl: false))
    }

    @MainActor
    func testComputerRecordingRetriesOneTicketAndRevokesPreviewOnHostCancellation() async {
        let capture = AppleShortcutCapture(sleep: { _ in await Task.yield() })
        let terminal = expectation(description: "PC closed the recorder")
        var requests: [ShortcutRequest] = []
        var responses: [ShortcutReply] = [.state(.notReady), .state(.starting), .state(.approval), .state(.waiting),
                                          .state(.busy), .chord(67, .ctrl), .state(.cancelled)]
        capture.bind(target) { [weak capture] action, _ in
            guard case .shortcut(let command) = action, !responses.isEmpty else {
                XCTFail("Unexpected request")
                return .legacy
            }
            requests.append(command)
            let reply = responses.removeFirst()
            if reply == .state(.cancelled) {
                XCTAssertEqual(capture?.preview?.label, "Ctrl+C")
                terminal.fulfill()
            }
            return .shortcut(reply)
        }
        capture.start()
        await fulfillment(of: [terminal], timeout: 1)
        XCTAssertEqual(Set(requests.map(\.token)).count, 1)
        XCTAssertTrue(requests.allSatisfy(\.isValid))
        XCTAssertEqual(requests.map(\.verb), [.start, .start, .poll, .poll, .poll, .poll, .poll])
        XCTAssertNil(capture.preview)
        XCTAssertFalse(capture.recording)
        XCTAssertEqual(capture.message, ShortcutReply.State.cancelled.message)
        capture.unbind()
        XCTAssertNil(capture.message)
    }

    @MainActor
    func testLateCaptureCannotLeakIntoAnotherSessionAndCancellationIsOrdered() async {
        let capture = AppleShortcutCapture()
        var messages: [(ShortcutRequest, LANControlTarget)] = []
        var release: CheckedContinuation<LANControlReply, Never>?
        let started = expectation(description: "server read the first ticket")
        let next = expectation(description: "new ticket")
        let send: AppleLANDesktopControls.Send = { action, target in
            guard case .shortcut(let command) = action else { return .legacy }
            messages.append((command, target))
            if messages.count == 1 {
                return await withCheckedContinuation { continuation in
                    release = continuation
                    started.fulfill()
                }
            }
            if command.verb == .cancel { return .shortcut(.state(.cancelled)) }
            next.fulfill()
            return .shortcut(.state(.privacy))
        }
        capture.bind(target, send: send)
        capture.start()
        await fulfillment(of: [started], timeout: 1)
        capture.unbind()
        let retry = LANControlTarget(host: host, request: 9, attempt: 1)
        capture.bind(retry, send: send)
        capture.start()
        release?.resume(returning: .shortcut(.chord(65, .ctrl)))
        await fulfillment(of: [next], timeout: 1)
        XCTAssertEqual(messages.map { $0.0.verb }, [.start, .cancel, .start])
        XCTAssertEqual(messages.map { $0.1 }, [target, target, retry])
        XCTAssertEqual(messages.first?.0.token, messages.dropFirst().first?.0.token)
        XCTAssertNotEqual(messages.first?.0.token, messages.last?.0.token)
        XCTAssertEqual(capture.message, ShortcutReply.State.privacy.message)
        XCTAssertNil(capture.preview)
        capture.unbind()
    }

    @MainActor
    func testHistoryBoundAndFailedPairingDoesNotLeaveUnknownRecords() throws {
        let suite = "flashlink.test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = AppleConnectionLog(host, pairing: true, now: 100, defaults: defaults)
        initial.mark(.authorization, at: 150)
        XCTAssertNil(AppleConnectionDiagnostics.latest(for: host.id, defaults: defaults))
        let history = AppleConnectionLog(host, pairing: false, now: 10, defaults: defaults)
        history.mark(.smart, at: 10)
        for i in 1...96 { history.mark(.retry, at: Int64(10 + i)) }
        history.mark(.classify(NSError(domain: "secret", code: 35)), at: 110)
        let saved = try XCTUnwrap(AppleConnectionDiagnostics.latest(for: host.id, defaults: defaults))
        XCTAssertEqual(saved.steps.count, 64)
        XCTAssertEqual(saved.steps.first?.event, .smart)
        XCTAssertEqual(saved.steps.last?.event, .invalid)
        XCTAssertEqual(saved.steps.last?.ms, 100)
        XCTAssertFalse(saved.text.contains("secret"))
        XCTAssertNil(AppleConnectionDiagnostics.latest(for: String(repeating: "a", count: 64), defaults: defaults))
    }
}
