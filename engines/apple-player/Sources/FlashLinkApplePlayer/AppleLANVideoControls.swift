// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Session-only edits. The next launch (including recovery) always starts from
/// the device page settings. Probing never replays a write.
@MainActor
public final class AppleLANVideoControls: ObservableObject {
    typealias Send = @MainActor (AppleVideoSetting, UInt32, UInt32) -> Bool
    typealias Host = @MainActor (LANControlAction) async throws -> LANControlReply

    private enum Operation { case query, set, verify }
    private struct Request {
        let id: UInt32
        let operation: Operation
    }
    private struct Edit {
        let kind: AppleVideoSetting
        let requested: UInt32
        let previous: UInt32
        let restoring: Bool
        var acknowledged = false
        var frame: AppleVideoSize?
        var syncVirtual = false
        var lostVirtualAccess = false
    }

    @Published public private(set) var values: [AppleVideoSetting: UInt32] = [:]
    @Published public private(set) var unsupported: Set<AppleVideoSetting> = []
    @Published public private(set) var notice: String?
    @Published public private(set) var presented: AppleVideoSize?
    @Published public private(set) var virtualDesktop: AppleLANDesktop?
    @Published public private(set) var loadingDesktop = false
    @Published public private(set) var changingVirtual = false
    @Published public private(set) var viewportRevision = 0
    @Published private var requests: [AppleVideoSetting: Request] = [:]
    @Published private var edit: Edit?

    private var send: Send?
    private var host: Host?
    private var visible = false
    private var virtualAccess = false
    private var sequence: UInt32 = 0
    private var timers: [AppleVideoSetting: Task<Void, Never>] = [:]
    private var resizeTimer: Task<Void, Never>?
    private var desktopTask: Task<Void, Never>?

    deinit {
        for timer in timers.values { timer.cancel() }
        resizeTimer?.cancel()
        desktopTask?.cancel()
    }

    public var resolution: AppleVideoSize? { values[.resolution].flatMap(AppleVideoSize.init(packed:)) }
    public var matchedVirtualSize: AppleVideoSize? {
        guard !resizing, let size = virtualDesktop?.size, size == resolution, size == presented else { return nil }
        return size
    }
    public var isBusy: Bool { edit != nil || changingVirtual }
    public var resizing: Bool { edit?.kind == .resolution || changingVirtual }
    public var checking: Bool { !requests.isEmpty && edit == nil }
    public var progress: String? {
        if changingVirtual { return "正在同步防窥虚拟屏" }
        guard let edit else { return nil }
        if edit.restoring { return "正在恢复原分辨率" }
        if edit.kind == .resolution && edit.acknowledged { return "正在等待新画面" }
        return "正在等待电脑确认"
    }

    func activate(send: @escaping Send, host: @escaping Host) {
        suspend()
        self.send = send
        self.host = host
    }

    func suspend() {
        send = nil
        host = nil
        visible = false
        clearRequests()
        resizeTimer?.cancel()
        resizeTimer = nil
        edit = nil
        values.removeAll()
        unsupported.removeAll()
        presented = nil
        setVirtualAccess(false)
        notice = nil
        // Never rewind sequence. A delayed callback can outlive a foreground cycle.
    }

    private func clearRequests() {
        for timer in timers.values { timer.cancel() }
        timers.removeAll()
        requests.removeAll()
    }

    public func setPanelVisible(_ shown: Bool) {
        guard send != nil, shown != visible else { return }
        visible = shown
        if shown {
            refresh()
        } else if !isBusy {
            // A different display can select a different encoder before we
            // reopen. Retire read-only probes without interrupting edits.
            clearRequests()
            cancelDesktop()
        }
    }

    public func refresh() {
        guard send != nil, visible, !isBusy, !checking else { return }
        notice = nil
        values.removeAll()
        unsupported.removeAll()
        for kind in AppleVideoSetting.allCases { issue(kind, .query) }
        queryDesktop()
    }

    public func canSet(_ kind: AppleVideoSetting) -> Bool {
        guard visible, !isBusy, !checking, values[kind] != nil else { return false }
        return kind != .resolution || (resolution != nil && presented == resolution)
    }

    public func setBitrate(_ kbps: UInt32) { begin(.bitrate, value: kbps) }
    public func setFrameRate(_ fps: UInt32) { begin(.frameRate, value: fps) }
    public func setResolution(_ size: AppleVideoSize) {
        if let value = size.packed { begin(.resolution, value: value) }
    }

    private func begin(_ kind: AppleVideoSetting, value: UInt32, syncVirtual: Bool = false) {
        guard canSet(kind), kind.accepts(value), let previous = values[kind], previous != value else { return }
        notice = nil
        edit = Edit(kind: kind, requested: value, previous: previous, restoring: false, syncVirtual: syncVirtual)
        issue(kind, .set)
    }

    // One request per channel. A SET timeout gets one readback under a new ID.
    private func issue(_ kind: AppleVideoSetting, _ operation: Operation) {
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        let id = sequence
        let value = operation == .set ? (edit?.requested ?? 0) : 0
        requests[kind] = Request(id: id, operation: operation)
        timers[kind] = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
            guard !Task.isCancelled else { return }
            self?.timeout(kind, id: id)
        }
        if kind == .resolution && operation == .set {
            resizeTimer?.cancel()
            resizeTimer = Task { [weak self] in
                do { try await Task.sleep(nanoseconds: 6_500_000_000) } catch { return }
                guard !Task.isCancelled else { return }
                self?.resizeTimeout()
            }
        }
        if send?(kind, id, value) != true {
            receive(.result(kind, id: id, status: 3, value: 0))
        }
    }

    private func take(_ kind: AppleVideoSetting, id: UInt32) -> Request? {
        guard let request = requests[kind], request.id == id else { return nil }
        timers.removeValue(forKey: kind)?.cancel()
        requests[kind] = nil
        return request
    }

    func timeout(_ kind: AppleVideoSetting, id: UInt32) {
        guard let request = take(kind, id: id) else { return }
        switch request.operation {
        case .query: values[kind] = nil
        case .set: issue(kind, .verify)
        case .verify:
            if kind != .resolution {
                values[kind] = nil
                finish("未能确认设置，请刷新查看电脑当前值。")
            }
            // Uncertain resolution changes share the original frame deadline.
        }
    }

    func receive(_ feedback: AppleVideoFeedback) {
        guard send != nil else { return }
        switch feedback {
        case .presented(let size):
            guard size.isValidMode else { return }
            if presented != size { presented = size }
            if edit?.kind == .resolution {
                edit?.frame = size
                confirmSize()
            }
        case let .result(kind, id, status, value):
            guard status <= 3, status != 0 || kind.accepts(value),
                  let request = take(kind, id: id) else { return }
            if status == 1 { unsupported.insert(kind) }
            if request.operation == .query {
                values[kind] = status == 0 ? value : nil
                return
            }
            guard let edit, edit.kind == kind else { return }
            if status == 0 && value == edit.requested {
                if kind == .resolution {
                    self.edit?.acknowledged = true
                    confirmSize()
                } else {
                    values[kind] = value
                    finish("设置已生效。")
                }
            } else if kind != .resolution {
                values[kind] = status != 1 && kind.accepts(value) ? value : nil
                finish("电脑未应用所选设置，请查看当前值或刷新。")
            } else if !edit.restoring, request.operation == .set, status != 0,
                      (value == 0 || value == edit.previous), presented?.packed == edit.previous {
                if status == 1 { values[kind] = nil }
                finish("电脑未接受此分辨率。")
            }
        }
    }

    private func confirmSize() {
        guard let edit, edit.acknowledged, let frame = edit.frame, frame.packed == edit.requested else { return }
        values[.resolution] = edit.requested
        viewportRevision &+= 1
        finish(edit.restoring ? "未能确认新画面，已恢复原分辨率。" : "串流分辨率已切换。")
        if edit.lostVirtualAccess { notice = "串流已调整，防窥状态变化，虚拟屏未同步。" }
        if edit.syncVirtual { resizeDesktop(frame) }
    }

    // A new frame and the encoder reply can arrive in either order. If either
    // is missing, attempt one bounded restore, never a loop of SET requests.
    func resizeTimeout() {
        guard let edit, edit.kind == .resolution else { return }
        if let pending = requests[.resolution] { _ = take(.resolution, id: pending.id) }
        if edit.restoring {
            values[.resolution] = nil
            finish("画面分辨率未确认，请刷新或重新连接。")
            return
        }
        self.edit = Edit(kind: .resolution, requested: edit.previous, previous: edit.previous, restoring: true)
        issue(.resolution, .set)
    }

    private func finish(_ message: String) {
        resizeTimer?.cancel()
        resizeTimer = nil
        edit = nil
        notice = message
    }

    // DESKTOP/1 PRIMARY names the Windows primary, which may differ from the
    // captured monitor. Only a confirmed private desktop can be resized.
    func setVirtualAccess(_ allowed: Bool) {
        guard virtualAccess != allowed else { return }
        virtualAccess = allowed
        if allowed {
            queryDesktop()
        } else {
            if edit?.syncVirtual == true || changingVirtual {
                notice = "防窥状态已变化，虚拟屏同步未确认。"
                edit?.syncVirtual = false
                edit?.lostVirtualAccess = true
            }
            cancelDesktop()
        }
    }

    private func cancelDesktop() {
        desktopTask?.cancel()
        desktopTask = nil
        loadingDesktop = false
        changingVirtual = false
        virtualDesktop = nil
    }

    private func queryDesktop() {
        guard visible, virtualAccess, !loadingDesktop, !changingVirtual, let host else { return }
        loadingDesktop = true
        virtualDesktop = nil
        desktopTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = try? await host(.desktop)
            guard !Task.isCancelled, let self, self.virtualAccess else { return }
            self.loadingDesktop = false
            if case .desktop(let desktop) = result, desktop.isVirtual { self.virtualDesktop = desktop }
        }
    }

    public func matchVirtual(_ size: AppleVideoSize) {
        guard canSet(.resolution), virtualAccess, let value = size.packed,
              let desktop = virtualDesktop, desktop.modes.contains(size) else { return }
        if resolution == size {
            if desktop.size != size { resizeDesktop(size) }
        } else {
            begin(.resolution, value: value, syncVirtual: desktop.size != size)
        }
    }

    private func resizeDesktop(_ size: AppleVideoSize) {
        guard virtualAccess, let desktop = virtualDesktop, desktop.modes.contains(size), let host else {
            notice = "串流已调整，防窥状态变化，虚拟屏未同步。"
            return
        }
        notice = nil
        changingVirtual = true
        desktopTask = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = try? await host(.virtual(size))
            guard !Task.isCancelled, let self, self.virtualAccess else { return }
            self.changingVirtual = false
            if case .desktop(let confirmed) = result, confirmed.isVirtual, confirmed.size == size {
                // Windows omits its mode list from the successful SET reply.
                self.virtualDesktop = AppleLANDesktop(size: size, isVirtual: true, modes: desktop.modes)
                self.viewportRevision &+= 1
                // The encoder can change again before or after this reply.
                // Derive the match indicator from both live sizes instead of
                // leaving a success string behind on privacy loss or a resize.
            } else {
                self.virtualDesktop = nil
                self.notice = "串流已设置，虚拟屏未确认。请检查是否还有其他观看者，再刷新。"
                self.queryDesktop()
            }
        }
    }
}
