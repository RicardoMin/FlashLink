// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest

final class AppleLANDesktopControlsTests: XCTestCase {
    /// The held exchange deliberately ignores cancellation to model an old TLS
    /// call finishing after the player has already started a new attempt.
    @MainActor
    private final class Host {
        let items = [AppleLANDisplay(id: "A", name: "Monitor"), AppleLANDisplay(id: "B", name: "Monitor")]
        var privacy: LANControlReply = .off
        var heartbeat: LANControlReply? = .heartbeat
        var current: String? = "A"
        var hold: LANControlAction?
        private(set) var calls: [(action: LANControlAction, target: LANControlTarget)] = []
        private var pending: CheckedContinuation<LANControlReply, Never>?
        var waiting: Bool { pending != nil }
        private(set) var returned = false

        lazy var controls = AppleLANDesktopControls { [weak self] action, target in
            guard let self else { throw CancellationError() }
            self.calls.append((action, target))
            if self.hold == action {
                self.hold = nil
                self.returned = false
                let reply: LANControlReply = await withCheckedContinuation { self.pending = $0 }
                self.returned = true
                return reply
            }
            switch action {
            case .heartbeat:
                guard let reply = self.heartbeat else { throw LANFailure.network }
                return reply
            case .audio, .cover, .shortcut: return .legacy
            case .query: return self.privacy
            case .on: return .preparing
            case .off: return .off
            case .list, .select: return .displays(current: self.current, items: self.items)
            case .leaveLock, .leaveRestore: return .leaving
            case .desktop, .virtual: return .legacy
            }
        }

        func activate(attempt: Int64 = 1) {
            let host = AppleDiscoveredHost(id: String(repeating: "a", count: 64), name: "PC",
                                           address: "192.168.1.8", port: 47989)
            controls.activate(LANControlTarget(host: host, request: 3, attempt: attempt))
        }

        func release(_ reply: LANControlReply) {
            pending?.resume(returning: reply)
            pending = nil
        }

        func finish() {
            controls.end()
            hold = nil
            release(.legacy)
        }
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Desktop control state did not settle", file: file, line: line)
    }

    @MainActor
    func testHeartbeatDoesNotWaitForPrivacyAndDisplaysAreLazy() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.hold = .query
        host.activate()
        await waitFor { host.waiting && host.calls.contains { $0.action == .heartbeat } }
        XCTAssertFalse(controls.canTogglePrivacy)
        host.release(.off)
        await waitFor { controls.privacy == .off }
        XCTAssertFalse(host.calls.contains { $0.action == .list })
        controls.setPanelVisible(true)
        await waitFor { controls.displays == .ready(current: "A", items: host.items) }
        XCTAssertTrue(controls.canTogglePrivacy)
    }

    @MainActor
    func testRestrictionTracksTheCurrentDesktopWithoutDependingOnLeaseTransitions() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.activate()
        await waitFor { controls.hasHeartbeat && controls.privacy == .off }
        XCTAssertFalse(controls.desktopRestricted)

        // Wake the same heartbeat loop as an audio preference change, without
        // sleeping for a network poll or restarting the control session.
        @MainActor func pulse(_ reply: LANControlReply?) async {
            let count = host.calls.filter { $0.action == .heartbeat }.count
            host.heartbeat = reply
            controls.audio.wake?()
            await waitFor { host.calls.filter { $0.action == .heartbeat }.count > count }
        }
        await pulse(.live(.ok, desktopRestricted: true))
        XCTAssertTrue(controls.desktopRestricted)
        XCTAssertTrue(controls.hasHeartbeat)
        XCTAssertEqual(controls.privacy, .off)
        await pulse(nil)
        XCTAssertFalse(controls.hasHeartbeat)
        XCTAssertTrue(controls.desktopRestricted)
        await pulse(.heartbeat)
        XCTAssertTrue(controls.hasHeartbeat)
        XCTAssertTrue(controls.desktopRestricted)
        await pulse(.live(.ok, desktopRestricted: false))
        XCTAssertFalse(controls.desktopRestricted)
        XCTAssertTrue(controls.hasHeartbeat)
        await pulse(.live(.denied, desktopRestricted: true))
        XCTAssertTrue(controls.desktopRestricted)
        XCTAssertFalse(controls.hasHeartbeat)
        await pulse(.live(.ok, desktopRestricted: true))
        XCTAssertTrue(controls.hasHeartbeat)
        controls.suspend()
        XCTAssertTrue(controls.desktopRestricted)
        host.heartbeat = .heartbeat
        host.activate(attempt: 2)
        await waitFor { controls.hasHeartbeat }
        XCTAssertFalse(controls.desktopRestricted)
    }

    @MainActor
    func testInactiveSceneCannotUnlockRestrictedDesktopOnResume() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.heartbeat = .live(.ok, desktopRestricted: true)
        host.activate()
        await waitFor { controls.desktopRestricted }
        controls.suspend()
        host.hold = .heartbeat
        host.activate()
        XCTAssertTrue(controls.desktopRestricted)
        await waitFor { host.waiting }
        host.release(.heartbeat)
        await waitFor { controls.hasHeartbeat }
        XCTAssertTrue(controls.desktopRestricted)
        host.heartbeat = .live(.ok, desktopRestricted: false)
        controls.audio.wake?()
        await waitFor { !controls.desktopRestricted }
        host.heartbeat = .live(.ok, desktopRestricted: true)
        controls.audio.wake?()
        await waitFor { controls.desktopRestricted }
        controls.end()
        XCTAssertFalse(controls.desktopRestricted)
    }

    @MainActor
    func testOldHeartbeatCannotClearNewAttemptsRestrictedDesktop() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.hold = .heartbeat
        host.activate()
        await waitFor { host.waiting }
        host.heartbeat = .live(.ok, desktopRestricted: true)
        host.activate(attempt: 2)
        await waitFor { controls.hasHeartbeat && controls.desktopRestricted }
        host.release(.live(.ok, desktopRestricted: false))
        await waitFor { host.returned }
        XCTAssertTrue(controls.desktopRestricted)
    }

    @MainActor
    func testLegacyPrivacyCannotBeToggledOrAcknowledgeExit() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.privacy = .legacy
        host.activate()
        controls.setPanelVisible(true)
        await waitFor { controls.privacy == .legacy && controls.hasHeartbeat }
        XCTAssertFalse(controls.canTogglePrivacy)
        XCTAssertFalse(controls.canRestoreOnExit)
        controls.setPrivacy(true)
        var confirmed: Bool?
        controls.leave(lock: true) { confirmed = $0 }
        await waitFor { confirmed != nil }
        XCTAssertEqual(confirmed, false)
        XCTAssertFalse(host.calls.contains { $0.action == .on || $0.action == .leaveLock })
    }

    @MainActor
    func testOnlyCurrentListIDsCanBeSelectedAndOnlyHostConfirmationResetsViewport() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.activate()
        controls.setPanelVisible(true)
        await waitFor { controls.displays == .ready(current: "A", items: host.items) }
        let revision = controls.viewportRevision
        controls.selectDisplay("A")
        controls.selectDisplay("missing")
        XCTAssertNil(controls.switchingDisplay)

        host.hold = .select("B")
        controls.selectDisplay("B")
        await waitFor { host.waiting }
        XCTAssertEqual(controls.switchingDisplay, "B")
        controls.selectDisplay("B")
        host.release(.displays(current: "A", items: host.items))
        await waitFor { controls.switchingDisplay == nil }
        XCTAssertEqual(controls.viewportRevision, revision)
        XCTAssertNotNil(controls.displayNotice)
        let selections = host.calls.compactMap { call -> String? in
            guard case .select(let id) = call.action else { return nil }
            return id
        }
        XCTAssertEqual(selections, ["B"])

        host.current = "B"
        controls.selectDisplay("B")
        await waitFor { controls.displays == .ready(current: "B", items: host.items) }
        XCTAssertGreaterThan(controls.viewportRevision, revision)
    }

    @MainActor
    func testLateDisplayConfirmationDoesNotMoveTheReconnectedViewport() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.activate()
        controls.setPanelVisible(true)
        await waitFor { controls.displays == .ready(current: "A", items: host.items) }
        host.hold = .select("B")
        controls.selectDisplay("B")
        await waitFor { host.waiting }
        controls.suspend()
        XCTAssertNil(controls.switchingDisplay)
        XCTAssertEqual(controls.displays, .idle)
        host.activate(attempt: 2)
        controls.setPanelVisible(true)
        await waitFor { controls.displays == .ready(current: "A", items: host.items) }
        let revision = controls.viewportRevision
        host.release(.displays(current: "B", items: host.items))
        await waitFor { host.returned }
        XCTAssertEqual(controls.displays, .ready(current: "A", items: host.items))
        XCTAssertEqual(controls.viewportRevision, revision)
        XCTAssertNil(controls.displayNotice)
    }

    @MainActor
    func testPreparingAndConfirmedPrivacyExcludePhysicalDisplaysUntilTurnedOff() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.activate()
        controls.setPanelVisible(true)
        await waitFor { controls.canTogglePrivacy && controls.displays == .ready(current: "A", items: host.items) }
        controls.setPrivacy(true)
        await waitFor { !controls.changingPrivacy && controls.privacy == .preparing }
        XCTAssertEqual(controls.displays, .privateDisplay)
        XCTAssertFalse(controls.canRestoreOnExit)
        XCTAssertFalse(controls.canTogglePrivacy)
        controls.selectDisplay("B")
        host.privacy = .on
        controls.refresh()
        await waitFor { controls.privacy == .on }
        XCTAssertEqual(controls.displays, .privateDisplay)
        XCTAssertTrue(controls.canRestoreOnExit)
        XCTAssertNil(controls.warning)
        controls.selectDisplay("B")
        host.privacy = .off
        controls.setPrivacy(false)
        await waitFor { controls.privacy == .off && controls.displays == .ready(current: "A", items: host.items) }
        XCTAssertNil(controls.warning)
        XCTAssertTrue(host.calls.contains { $0.action == .off })
        XCTAssertFalse(host.calls.contains { $0.action == .select("B") })
    }

    @MainActor
    func testLateEnableCannotConfirmNewAttemptAndUnconfirmedPrivacyForcesLock() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.activate()
        controls.setPanelVisible(true)
        await waitFor { controls.canTogglePrivacy }
        host.hold = .on
        controls.setPrivacy(true)
        await waitFor { host.waiting }
        XCTAssertNotEqual(controls.privacy, .on)
        controls.suspend()
        XCTAssertFalse(controls.canTogglePrivacy)
        XCTAssertTrue(controls.needsExitConfirmation)
        XCTAssertNotNil(controls.warning)
        host.activate(attempt: 2)
        await waitFor {
            controls.privacy == .off && host.calls.contains { $0.action == .query && $0.target.attempt == 2 }
        }
        host.release(.on)
        await waitFor { host.returned }
        XCTAssertEqual(controls.privacy, .off)
        XCTAssertNotNil(controls.warning)
        var confirmed: Bool?
        controls.leave(lock: false) { confirmed = $0 }
        await waitFor { confirmed != nil }
        XCTAssertEqual(confirmed, true)
        XCTAssertTrue(host.calls.contains { $0.action == .leaveLock && $0.target.attempt == 2 })
        XCTAssertFalse(host.calls.contains { $0.action == .leaveRestore })
        controls.end()
        XCTAssertNil(controls.warning)
        XCTAssertFalse(controls.needsExitConfirmation)
    }

    @MainActor
    func testDelayedDisableNeedsAnOffReplyAndExternalDisableNeedsAcknowledgement() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.privacy = .on
        host.activate()
        controls.setPanelVisible(true)
        await waitFor { controls.canRestoreOnExit }
        host.hold = .off
        controls.setPrivacy(false)
        await waitFor { host.waiting }
        host.release(.preparing)
        await waitFor { !controls.changingPrivacy }
        XCTAssertTrue(controls.needsExitConfirmation)
        XCTAssertFalse(controls.canRestoreOnExit)
        host.privacy = .off
        controls.refresh()
        await waitFor { controls.privacy == .off }
        XCTAssertNil(controls.warning)

        host.privacy = .on
        controls.refresh()
        await waitFor { controls.canRestoreOnExit }
        host.privacy = .off
        controls.refresh()
        await waitFor { controls.privacy == .off }
        XCTAssertNotNil(controls.warning)
        controls.acknowledgePrivacyOff()
        XCTAssertNil(controls.warning)
    }

    @MainActor
    func testRefreshDoesNotStarvePendingPrivacyStatus() async {
        let host = Host()
        defer { host.finish() }
        host.privacy = .on
        host.activate()
        let controls = host.controls
        await waitFor { controls.canRestoreOnExit }
        host.hold = .query
        controls.setPanelVisible(true)
        await waitFor { host.waiting }
        let count = host.calls.filter { $0.action == .query }.count
        controls.refresh()
        controls.setPanelVisible(false)
        controls.setPanelVisible(true)
        host.release(.off)
        await waitFor { controls.privacy == .off }
        XCTAssertEqual(host.calls.filter { $0.action == .query }.count, count)
        XCTAssertNotNil(controls.warning)
        XCTAssertFalse(controls.canRestoreOnExit)
    }

    @MainActor
    func testPrivacyWithoutAHeartbeatCannotPermitAnUnlockedExit() async {
        let host = Host()
        defer { host.finish() }
        host.hold = .heartbeat
        host.privacy = .on
        host.activate()
        let controls = host.controls
        await waitFor { host.waiting && controls.warning != nil }
        XCTAssertFalse(controls.canRestoreOnExit)
        XCTAssertNotEqual(controls.privacy, .on)
        host.hold = .query
        host.release(.heartbeat)
        await waitFor { controls.hasHeartbeat && host.waiting }
        XCTAssertFalse(controls.canRestoreOnExit)
        XCTAssertNotNil(controls.warning)
        host.release(.on)
        await waitFor { controls.canRestoreOnExit }
        XCTAssertNil(controls.warning)
    }

    @MainActor
    func testConfirmedPrivacyPermitsRestoreButOnlyLeavingAcknowledgesExit() async {
        let host = Host()
        defer { host.finish() }
        let controls = host.controls
        host.privacy = .on
        host.activate()
        await waitFor { controls.canRestoreOnExit }
        host.hold = .leaveRestore
        var confirmed: Bool?
        controls.leave(lock: false) { confirmed = $0 }
        await waitFor { host.waiting }
        XCTAssertTrue(controls.isLeaving)
        XCTAssertNil(confirmed)
        host.release(.unavailable("离开未确认"))
        await waitFor { confirmed != nil }
        XCTAssertEqual(confirmed, false)
    }
}
