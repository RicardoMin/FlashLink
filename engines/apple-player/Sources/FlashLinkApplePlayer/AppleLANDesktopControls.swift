// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Owns the control plane of a presented, paired LAN desktop. Media and input
/// stay with the player. No timers or command results cross an attempt boundary.
@MainActor
public final class AppleLANDesktopControls: ObservableObject {
    public enum Privacy: Equatable {
        case checking, off, preparing, on, unavailable(String), legacy
    }

    public enum Displays: Equatable {
        case idle, loading, ready(current: String?, items: [AppleLANDisplay])
        case privateDisplay, legacy, unavailable
    }

    typealias Send = @MainActor (LANControlAction, LANControlTarget) async throws -> LANControlReply

    public let video = AppleLANVideoControls()
    public let audio = AppleStreamAudio()
    public let shortcutCapture = AppleShortcutCapture()

    @Published public private(set) var privacy: Privacy = .checking
    @Published public private(set) var displays: Displays = .idle
    @Published public private(set) var switchingDisplay: String?
    @Published public private(set) var displayNotice: String?
    @Published public private(set) var viewportRevision = 0 {
        didSet { video.displayChanged() }
    }
    @Published public private(set) var isLeaving = false
    @Published public private(set) var hasHeartbeat = false
    /// The current host reports a restricted desktop. This is independent of
    /// privacy mode and does not identify which Windows prompt is visible.
    public var desktopRestricted: Bool { restrictedTarget != nil }
    @Published private var restrictedTarget: LANControlTarget?
    @Published public private(set) var changingPrivacy = false
    @Published private var expected = false

    private var target: LANControlTarget?
    private let send: Send
    private var showingPanel = false
    private var heartbeatTask: Task<Void, Never>?
    private var heartbeatDelay: Task<Void, Never>?
    private var privacyTask: Task<Void, Never>?
    private var queryingPrivacy = false
    private var displayTask: Task<Void, Never>?
    private var leaveTask: Task<Void, Never>?
    private var leaveTimeout: Task<Void, Never>?
    private var previousDisplay: String?
    private var wasPrivate = false
    private var requestedOff = false

    init(send: @escaping Send) {
        self.send = send
        audio.wake = { [weak self] in self?.heartbeatDelay?.cancel() }
    }

    deinit {
        heartbeatDelay?.cancel()
        heartbeatTask?.cancel()
        privacyTask?.cancel()
        displayTask?.cancel()
        leaveTask?.cancel()
        leaveTimeout?.cancel()
    }

    public var canTogglePrivacy: Bool {
        target != nil && showingPanel && hasHeartbeat && !isLeaving && !changingPrivacy && !video.isBusy
            && switchingDisplay == nil && (privacy == .on || privacy == .off)
    }

    var videoBlocked: Bool {
        isLeaving || changingPrivacy || switchingDisplay != nil || privacy == .preparing
    }

    public var canRestoreOnExit: Bool {
        target != nil && privacy == .on && hasHeartbeat && !changingPrivacy && !isLeaving
    }

    public var needsExitConfirmation: Bool {
        expected || privacy == .on || privacy == .preparing || displays == .privateDisplay
    }

    /// Never let a stale success survive a suspended scene, a missed heartbeat
    /// or a change initiated by another controller.
    public var warning: String? {
        guard expected, !isLeaving else { return nil }
        if privacy == .off { return "防窥未开启，电脑实体屏可能显示桌面。" }
        if privacy == .on && hasHeartbeat { return nil }
        return "防窥状态待确认，电脑旁的人可能看到桌面。"
    }

    func activate(_ next: LANControlTarget, sendVideo: @escaping AppleLANVideoControls.Send = { _, _, _ in false }) {
        guard target != next else { return }
        suspend()
        // Covering the stream (e.g. Control Center) suspends the heartbeat
        // without starting a new attempt. Only READY may unlock that attempt.
        if let restrictedTarget, restrictedTarget != next { self.restrictedTarget = nil }
        target = next
        audio.resume()
        shortcutCapture.bind(next, send: send)
        video.activate(send: sendVideo) { [send] action in try await send(action, next) }
        heartbeat()
        requestPrivacy(.query)
    }

    func suspend() {
        video.suspend()
        audio.suspend()
        shortcutCapture.unbind()
        heartbeatDelay?.cancel()
        heartbeatDelay = nil
        target = nil
        showingPanel = false
        heartbeatTask?.cancel()
        privacyTask?.cancel()
        displayTask?.cancel()
        leaveTask?.cancel()
        leaveTimeout?.cancel()
        heartbeatTask = nil
        privacyTask = nil
        queryingPrivacy = false
        displayTask = nil
        leaveTask = nil
        leaveTimeout = nil
        privacy = .checking
        displays = .idle
        displayNotice = nil
        switchingDisplay = nil
        changingPrivacy = false
        hasHeartbeat = false
        isLeaving = false
        previousDisplay = nil
    }

    func end() {
        suspend()
        restrictedTarget = nil
        audio.end()
        expected = false
        wasPrivate = false
        requestedOff = false
    }

    public func setPanelVisible(_ shown: Bool) {
        guard target != nil, !isLeaving, showingPanel != shown else { return }
        showingPanel = shown
        displayNotice = nil
        if shown {
            refresh()
        } else if switchingDisplay == nil {
            displayTask?.cancel()
            displays = .idle
        }
    }

    public func refresh() {
        guard target != nil, showingPanel, !isLeaving, !changingPrivacy, switchingDisplay == nil else { return }
        // A refresh may advance the next poll, but must not starve a slow
        // in-flight reply by repeatedly cancelling it while ON is displayed.
        if !queryingPrivacy { requestPrivacy(.query) }
        if usesVirtualDisplay {
            displays = .privateDisplay
        } else {
            displays = .loading
            displayNotice = nil
            requestDisplays(.list)
        }
    }

    public func setPrivacy(_ enabled: Bool) {
        guard canTogglePrivacy, enabled != (privacy == .on) else { return }
        expected = true
        requestedOff = !enabled
        changingPrivacy = true
        video.setVirtualAccess(false)
        privacy = .preparing
        blockPhysicalDisplays()
        requestPrivacy(enabled ? .on : .off)
    }

    public func acknowledgePrivacyOff() {
        guard showingPanel, privacy == .off, hasHeartbeat else { return }
        expected = false
    }

    public func selectDisplay(_ id: String) {
        guard target != nil, showingPanel, !isLeaving, !usesVirtualDisplay, !video.isBusy, switchingDisplay == nil,
              case .ready(let current, let items) = displays,
              current != id, items.contains(where: { $0.id == id }) else { return }
        switchingDisplay = id
        displayNotice = nil
        requestDisplays(.select(id))
    }

    // A privacy status query does not renew the Windows lease. Keep the pulse
    // independent of the display RPC, which can take several seconds.
    private func heartbeat() {
        guard let target else { return }
        heartbeatTask = Task { [weak self, send] in
            while !Task.isCancelled {
                guard let beat = self?.audio.live else { return }
                let reply = try? await send(beat, target)
                guard !Task.isCancelled, self?.target == target else { return }
                self?.audio.received(reply, for: beat)
                // Committing an audio preference may synchronously end the attempt.
                guard !Task.isCancelled, self?.target == target else { return }
                self?.receivedHeartbeat(reply)
                if reply == .legacy { return }
                // A change during a TLS exchange follows the reply immediately.
                // Interrupt only the delay so live reports cannot race each other.
                if self?.audio.pending != nil { continue }
                let delay = Task { try? await Task.sleep(nanoseconds: 1_800_000_000); return () }
                self?.heartbeatDelay = delay
                await delay.value
            }
        }
    }

    private func receivedHeartbeat(_ reply: LANControlReply?) {
        // An uninterrupted lease can span both entry to and exit from a
        // restricted desktop. A missed or old-format reply cannot clear it.
        let alive: Bool
        if case let .live(status, restricted) = reply {
            if let restricted, restricted != desktopRestricted { restrictedTarget = restricted ? target : nil }
            alive = status == .ok || status == .inUse
        } else {
            alive = false
        }
        guard alive != hasHeartbeat else { return }
        hasHeartbeat = alive
        guard !isLeaving, !changingPrivacy else { return }
        if !alive && privacy == .on {
            video.setVirtualAccess(false)
            privacy = .unavailable("未能确认与电脑的连接。")
        } else if alive && expected && privacy != .on {
            requestPrivacy(.query)
        }
    }

    private var usesVirtualDisplay: Bool {
        changingPrivacy || privacy == .on || privacy == .preparing
    }

    private func blockPhysicalDisplays() {
        displayTask?.cancel()
        switchingDisplay = nil
        displayNotice = nil
        displays = showingPanel ? .privateDisplay : .idle
    }

    private func requestPrivacy(_ action: LANControlAction, delayMs: UInt64 = 0) {
        guard let target, !isLeaving else { return }
        privacyTask?.cancel()
        queryingPrivacy = false
        privacyTask = Task { [weak self, send] in
            if delayMs > 0 {
                do { try await Task.sleep(nanoseconds: delayMs * 1_000_000) } catch { return }
            }
            guard !Task.isCancelled else { return }
            self?.queryingPrivacy = action == .query
            let reply = try? await send(action, target)
            guard !Task.isCancelled, let self, self.target == target else { return }
            self.queryingPrivacy = false
            self.receivedPrivacy(reply)
        }
    }

    private func receivedPrivacy(_ reply: LANControlReply?) {
        let wasSwitching = changingPrivacy
        changingPrivacy = false
        let next: Privacy
        switch reply {
        case .on:
            requestedOff = false
            expected = true
            // STREAM/1 renews the lease but says nothing about privacy. A late
            // ON during an outage cannot authorize restore on the next pulse.
            guard hasHeartbeat else {
                next = .unavailable("未能确认与电脑的连接。")
                break
            }
            next = .on
            if !wasPrivate { viewportRevision &+= 1 }
            wasPrivate = true
        case .off:
            if requestedOff { expected = false }
            requestedOff = false
            next = .off
            if wasPrivate { viewportRevision &+= 1 }
            wasPrivate = false
        case .preparing:
            expected = true
            next = .preparing
        case .legacy:
            next = .legacy
        case .unavailable(let reason):
            next = .unavailable(reason.contains("安卓") ? "请先连接并显示桌面，稍后重试。" : reason)
        default:
            next = .unavailable("未能确认电脑的防窥状态。")
        }
        if privacy != next { privacy = next }
        video.setVirtualAccess(next == .on && hasHeartbeat)
        if usesVirtualDisplay {
            blockPhysicalDisplays()
        } else if showingPanel && (wasSwitching || displays == .privateDisplay) {
            displays = .loading
            requestDisplays(.list)
        }
        guard next != .legacy else { return }
        let delay: UInt64 = next == .preparing ? 700 : (showingPanel || expected ? 2_000 : 10_000)
        requestPrivacy(.query, delayMs: delay)
    }

    private func requestDisplays(_ action: LANControlAction, delayMs: UInt64 = 0) {
        guard showingPanel, !usesVirtualDisplay, !isLeaving, let target else { return }
        displayTask?.cancel()
        displayTask = Task { [weak self, send] in
            if delayMs > 0 {
                do { try await Task.sleep(nanoseconds: delayMs * 1_000_000) } catch { return }
            }
            guard !Task.isCancelled else { return }
            let reply = try? await send(action, target)
            guard !Task.isCancelled, let self, self.target == target else { return }
            self.receivedDisplays(reply)
        }
    }

    private func receivedDisplays(_ reply: LANControlReply?) {
        let requested = switchingDisplay
        switchingDisplay = nil
        let next: Displays
        switch reply {
        case .displays(let current, let items):
            next = .ready(current: current, items: items)
            if let current {
                if current == requested || (previousDisplay != nil && previousDisplay != current) {
                    viewportRevision &+= 1
                }
                previousDisplay = current
            }
            if requested != nil && current != requested {
                displayNotice = "电脑尚未确认切换到所选显示器。"
            } else {
                displayNotice = current == nil ? "正在确认当前显示器。" : nil
            }
        case .privateDisplay:
            expected = true
            next = .privateDisplay
            displayNotice = nil
        case .legacy:
            next = .legacy
            displayNotice = nil
        default:
            next = .unavailable
            displayNotice = requested == nil ? nil : "电脑未确认切换，请刷新查看当前显示器。"
        }
        guard showingPanel else { displays = .idle; return }
        if displays != next { displays = next }
        if next != .legacy { requestDisplays(.list, delayMs: 3_000) }
    }

    private static func report(_ action: LANControlAction?, to target: LANControlTarget, send: Send)
        async -> LANControlReply? {
        guard let action else { return nil }
        return try? await send(action, target)
    }

    /// Only a deliberate departure may request an unlocked restore. Keep the
    /// player alive for the host to identify this viewer, but bound the wait.
    func leave(lock: Bool, completion: @escaping @MainActor (Bool) -> Void) {
        guard !isLeaving else { return }
        guard let target, privacy != .legacy || audio.managed else { completion(false); return }
        let action: LANControlAction = !lock && canRestoreOnExit ? .leaveRestore : .leaveLock
        let handlePrivacy = privacy != .legacy
        let final = audio.finish(.end)
        isLeaving = true
        video.suspend()
        audio.suspend()
        shortcutCapture.unbind()
        heartbeatTask?.cancel()
        heartbeatDelay?.cancel()
        privacyTask?.cancel()
        displayTask?.cancel()
        leaveTask = Task { [weak self, send] in
            guard !Task.isCancelled else { return }
            // Bound both exchanges by the existing exit deadline. A failed
            // audio acknowledgement must not suppress a requested PC lock.
            async let report: LANControlReply? = Self.report(final, to: target, send: send)
            let reply = handlePrivacy ? try? await send(action, target) : nil
            _ = await report
            guard !Task.isCancelled, self?.target == target else { return }
            self?.leaveTimeout?.cancel()
            completion(reply == .leaving)
        }
        leaveTimeout = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 3_000_000_000) } catch { return }
            guard !Task.isCancelled, let self, self.target == target else { return }
            self.leaveTask?.cancel()
            completion(false)
        }
    }
}
