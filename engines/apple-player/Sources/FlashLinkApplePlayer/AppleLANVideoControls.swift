// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation

/// Confirmed manual edits update the launch preferences. Automatic changes,
/// virtual display matching, failed writes and rollback never overwrite them.
@MainActor
public final class AppleLANVideoControls: ObservableObject {
    typealias Send = @MainActor (AppleVideoSetting, UInt32, UInt32) -> Bool
    typealias Host = @MainActor (LANControlAction) async throws -> LANControlReply
    typealias Save = @MainActor (_ active: AppleVideoPreferences, _ defaults: AppleVideoPreferences) -> Void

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
        var automatic = false
        var temporary = false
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
    @Published public private(set) var preferred = AppleVideoPreferences(profile: AppleLANQuality.balanced.video)
    @Published public private(set) var deferred: AppleVideoPreferences?
    public var profile: AppleVideoProfile { preferred.profile }
    // Opening the panel clears current readings while its GETs are pending.
    // Do not briefly restore an unconfirmed high refresh rate during a probe.
    private var lastKnownFPS: Int?
    public var streamFPS: Int { values[.frameRate].map(Int.init) ?? lastKnownFPS ?? profile.fps }
    @Published public private(set) var automaticBitrate = false
    public var ceilingKbps: Int { adaptive.ceiling }
    @Published public private(set) var window: AppleVideoWindow?
    public let cursor = AppleCursorControls()
    public private(set) var automaticCuts = 0
    public private(set) var automaticRises = 0
    public private(set) var probeReversals = 0
    private(set) var lastWindow: AppleVideoWindow?

    private var adaptive = AppleAdaptiveBitrate(ceiling: 15_000) {
        didSet {
            // Count confirmations across foreground cycles, edits and retries.
            automaticCuts += max(0, adaptive.cuts - oldValue.cuts)
            automaticRises += max(0, adaptive.rises - oldValue.rises)
            probeReversals += max(0, adaptive.reversals - oldValue.reversals)
        }
    }
    private var sampleTask: Task<Void, Never>?
    private var save: Save?
    private var applying: (live: AppleVideoPreferences, defaults: AppleVideoPreferences)?
    private var remaining: [(AppleVideoSetting, UInt32)] = []
    private var checks: [Int] = []
    private var refreshAfterEdit = false
    private var relayHealth = AppleRelayHealth()
    private var maySwitchRoute: @MainActor () -> Bool = { false }
    private var switchRoute: @MainActor () -> Bool = { false }
    private var displayBusy: @MainActor () -> Bool = { false }
    var now: @MainActor () -> Int = { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    private var send: Send?
    private var host: Host?
    private var visible = false
    private var editorVisible = false
    private var editorWindow: AppleVideoWindow?
    private var virtualAccess = false
    private var sequence: UInt32 = 0
    private var timers: [AppleVideoSetting: Task<Void, Never>] = [:]
    private var resizeTimer: Task<Void, Never>?
    private var desktopTask: Task<Void, Never>?

    deinit {
        sampleTask?.cancel()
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
        cursor.activate(send)
    }

    func suspend() {
        cursor.suspend()
        sampleTask?.cancel()
        sampleTask = nil
        window = nil
        editorWindow = nil
        checks = []
        save = nil
        applying = nil
        remaining.removeAll()
        displayBusy = { false }
        relayHealth = AppleRelayHealth()
        maySwitchRoute = { false }
        switchRoute = { false }
        refreshAfterEdit = false
        send = nil
        host = nil
        visible = false
        editorVisible = false
        clearRequests()
        resizeTimer?.cancel()
        resizeTimer = nil
        edit = nil
        lastKnownFPS = nil
        values.removeAll()
        unsupported.removeAll()
        presented = nil
        setVirtualAccess(false)
        notice = nil
        // Never rewind sequence. A delayed callback can outlive a foreground cycle.
    }

    func monitor(profile: AppleVideoProfile, automatic: Bool, fitDisplay: Bool = false,
                 codec: AppleVideoCodecPreference = .automatic,
                 sample: @escaping @MainActor () async -> AppleVideoWindow?,
                 busy: @escaping @MainActor () -> Bool,
                 maySwitchRoute: @escaping @MainActor () -> Bool = { false },
                 switchRoute: @escaping @MainActor () -> Bool = { false },
                 save: @escaping Save) {
        guard send != nil, sampleTask == nil else { return }
        self.save = save
        preferred = AppleVideoPreferences(profile: profile, fitDisplay: fitDisplay, automaticBitrate: automatic, codec: codec)
        displayBusy = busy
        self.maySwitchRoute = maySwitchRoute
        self.switchRoute = switchRoute
        automaticBitrate = automatic
        adaptive = AppleAdaptiveBitrate(ceiling: profile.bitrateKbps)
        if automatic { issue(.bitrate, .query) }
        // A host may cap a 120 FPS request. Follow its confirmed target
        // even if the user never opens the video panel.
        if profile.fps > 60 { issue(.frameRate, .query) }
        sampleTask = Task { [weak self] in
            while !Task.isCancelled {
                let window = await sample()
                guard !Task.isCancelled else { return }
                self?.observe(window)
                do { try await Task.sleep(nanoseconds: 1_000_000_000) } catch { return }
            }
        }
    }

    func startSession(recovering: Bool = false) {
        // The new attempt may use a different codec or route. Don't pair its
        // timeline with the old decoder's last sample in copied diagnostics.
        lastWindow = nil
        guard !recovering else { return }
        deferred = nil
        automaticCuts = 0
        automaticRises = 0
        probeReversals = 0
    }

    func observe(_ sample: AppleVideoWindow?) {
        guard send != nil else { return }
        if let sample { lastWindow = sample }
        // Refreshing the obscured panel can rebuild a SwiftUI picker menu
        // between touch down and touch up. Keep sampling for diagnostics
        // and the RTT floor, then publish the latest window on dismissal.
        if editorVisible { editorWindow = sample }
        else { window = sample }
        let time = now()
        let fps = streamFPS
        let adjusting = edit?.automatic == true
        let eligible = !visible && !displayBusy() && !checking && (!isBusy || adjusting) && maySwitchRoute()
        if relayHealth.shouldSwitch(at: time, window: sample, fps: fps, eligible: eligible,
                                    adjusting: adjusting), switchRoute() { return }
        guard automaticBitrate, !editorVisible, !displayBusy(), !isBusy, !checking else {
            adaptive.resetWindows(observingRTT: sample?.rttMs)
            return
        }
        if let first = checks.first, time >= first {
            checks.removeAll { $0 <= time }
            adaptive.resetWindows(observingRTT: sample?.rttMs)
            issue(.bitrate, .query)
            return
        }
        guard let sample, let current = values[.bitrate], !unsupported.contains(.bitrate) else {
            adaptive.resetWindows(observingRTT: sample?.rttMs)
            return
        }
        guard let next = adaptive.sample(sample, fps: fps, now: time) else { return }
        edit = Edit(kind: .bitrate, requested: UInt32(next), previous: current,
                    restoring: false, automatic: true)
        issue(.bitrate, .set)
    }

    func displayChanged() {
        guard send != nil else { return }
        cursor.refresh()
        relayHealth.reset()
        remaining.removeAll()
        adaptive.resetWindows()
        checks = []
        if isBusy { refreshAfterEdit = true; return }
        clearRequests()
        lastKnownFPS = nil
        values.removeAll()
        unsupported.removeAll()
        if visible { refresh() }
        else {
            if automaticBitrate { issue(.bitrate, .query) }
            if profile.fps > 60 { issue(.frameRate, .query) }
        }
    }

    public func setAutomaticBitrate(_ enabled: Bool) {
        guard visible || applying != nil, send != nil, !isBusy, !checking, !displayBusy(), enabled != automaticBitrate,
              !enabled || canSet(.bitrate) else { return }
        automaticBitrate = enabled
        checks = []
        adaptive = AppleAdaptiveBitrate(ceiling: profile.bitrateKbps)
        let previous = preferred
        preferred.automaticBitrate = enabled
        saveChanges(from: previous)
        if let current = values[.bitrate] {
            adaptive.read(Int(current), now: now())
            if !enabled || current > profile.bitrateKbps {
                begin(.bitrate, value: UInt32(profile.bitrateKbps), temporary: true)
            }
        }
    }

    /// Lower FPS before a resize. Only raise it after a matching presentation.
    /// Unrelated edits never restore a temporarily reduced bitrate.
    private func plan(_ next: AppleVideoPreferences) -> [(AppleVideoSetting, UInt32)] {
        let video = next.profile
        let fps = UInt32(video.fps)
        var changes: [(AppleVideoSetting, UInt32)] = []
        let changeFPS = video.fps != profile.fps
        let lower = fps < (values[.frameRate] ?? UInt32(profile.fps))
        if changeFPS && lower { changes.append((.frameRate, fps)) }
        if video.size != profile.size || next.fitDisplay != preferred.fitDisplay, let size = video.size.packed {
            changes.append((.resolution, size))
        }
        if changeFPS && !lower { changes.append((.frameRate, fps)) }
        if video.bitrateKbps != profile.bitrateKbps ||
            (next.automaticBitrate != automaticBitrate &&
                (!next.automaticBitrate || Int(values[.bitrate] ?? 0) > video.bitrateKbps)) {
            changes.append((.bitrate, UInt32(video.bitrateKbps)))
        }
        return changes
    }

    private func liveTarget(_ choice: AppleVideoPreferences) -> AppleVideoPreferences {
        // Reapplying an unchanged deferred profile deliberately retries it.
        guard let deferred, deferred != choice else { return choice }
        return preferred.applyingChanges(from: deferred, to: choice)
    }

    public func canApply(_ choice: AppleVideoPreferences) -> Bool {
        let next = liveTarget(choice)
        // Codec changes need a new DESCRIBE. A deferred codec must
        // never leak into live edits or an automatic network recovery.
        return next.codec == preferred.codec && visible && !isBusy && !checking && !displayBusy()
            && (next.automaticBitrate == automaticBitrate || canSet(.bitrate))
            && plan(next).allSatisfy { canSet($0.0) }
    }

    public func saveForNextConnection(_ next: AppleVideoPreferences) {
        guard visible, !isBusy, send != nil else { return }
        // The next explicit connection can use settings that this encoder
        // cannot support. The running stream and its recovery must not.
        saveDefaults(next)
        notice = "偏好已保存，下次连接生效。"
    }

    private func saveDefaults(_ next: AppleVideoPreferences) {
        deferred = next == preferred ? nil : next
        save?(preferred, next)
    }

    private func saveChanges(from previous: AppleVideoPreferences) {
        saveDefaults(deferred?.applyingChanges(from: previous, to: preferred) ?? preferred)
    }

    public func apply(_ next: AppleVideoPreferences) {
        guard canApply(next) else { return }
        let live = liveTarget(next)
        remaining = plan(live)
        applying = (live, next)
        continueApplying()
    }

    private func continueApplying() {
        guard let next = applying else { return }
        while !remaining.isEmpty {
            let (kind, value) = remaining.removeFirst()
            guard canSet(kind) else {
                applying = nil
                remaining.removeAll()
                notice = "已停止后续修改，请核对当前画质。"
                return
            }
            if values[kind] == value {
                saveConfirmed(kind, value)
            } else {
                begin(kind, value: value)
                return
            }
        }
        if automaticBitrate != next.live.automaticBitrate {
            setAutomaticBitrate(next.live.automaticBitrate)
        }
        // The user can also revert a deferred field to the current live
        // value. That needs no host write, but must cancel the saved change.
        if preferred == next.live && (deferred ?? preferred) != next.defaults {
            saveDefaults(next.defaults)
        }
        applying = nil
        if !isBusy { notice = "画面设置已应用。" }
    }

    private func clearRequests() {
        for timer in timers.values { timer.cancel() }
        timers.removeAll()
        requests.removeAll()
    }

    public func setEditorVisible(_ shown: Bool) {
        let editing = visible && shown
        guard editorVisible != editing else { return }
        editorVisible = editing
        if editing {
            editorWindow = window
            adaptive.resetWindows()
        } else {
            if window != editorWindow { window = editorWindow }
            editorWindow = nil
        }
    }

    public func setPanelVisible(_ shown: Bool) {
        guard send != nil, shown != visible else { return }
        visible = shown
        relayHealth.reset()
        if !shown { setEditorVisible(false) }
        if shown {
            if isBusy {
                if applying == nil { refreshAfterEdit = true }
                return
            }
            clearRequests()
            refresh()
        } else if !isBusy {
            // A different display can select a different encoder before we
            // reopen. Retire read-only probes without interrupting edits.
            for (kind, request) in requests where kind != .bitrate || !automaticBitrate {
                _ = take(kind, id: request.id)
            }
            cancelDesktop()
        }
    }

    public func refresh() {
        guard send != nil, visible, !isBusy, !checking else { return }
        notice = nil
        values.removeAll()
        unsupported.removeAll()
        for kind in AppleVideoSetting.allCases where kind != .cursor { issue(kind, .query) }
        queryDesktop()
    }

    public func canSet(_ kind: AppleVideoSetting) -> Bool {
        guard visible || applying != nil, !isBusy, !checking, !displayBusy(), values[kind] != nil else { return false }
        return kind != .resolution || (resolution != nil && presented == resolution)
    }

    public func setBitrate(_ kbps: UInt32) {
        if canSet(.bitrate), values[.bitrate] == kbps {
            saveConfirmed(.bitrate, kbps)
        } else {
            begin(.bitrate, value: kbps)
        }
    }
    public func setFrameRate(_ fps: UInt32) { begin(.frameRate, value: fps) }
    /// One explicit resize after moving to another window or display. Keep
    /// launch preferences, deferred edits and the host desktop untouched.
    public func fitStream(to pixels: AppleVideoSize) {
        guard pixels.width > 0, pixels.height > 0,
              let value = AppleVideoPreferences.fittedSize(in: pixels).packed else { return }
        begin(.resolution, value: value, temporary: true)
    }

    public func setResolution(_ size: AppleVideoSize) {
        if let value = size.packed { begin(.resolution, value: value) }
    }

    private func begin(_ kind: AppleVideoSetting, value: UInt32, syncVirtual: Bool = false, temporary: Bool = false) {
        guard canSet(kind), kind.accepts(value), let previous = values[kind], previous != value else { return }
        notice = nil
        edit = Edit(kind: kind, requested: value, previous: previous, restoring: false,
                    syncVirtual: syncVirtual, temporary: temporary)
        adaptive.resetWindows()
        issue(kind, .set)
    }

    private func saveConfirmed(_ kind: AppleVideoSetting, _ value: UInt32) {
        let previous = preferred
        let next: AppleVideoProfile?
        switch kind {
        case .bitrate:
            next = profile.changing(bitrateKbps: Int(value))
            automaticBitrate = applying?.live.automaticBitrate ?? false
            preferred.automaticBitrate = automaticBitrate
            adaptive = AppleAdaptiveBitrate(ceiling: Int(value))
            adaptive.read(Int(value), now: now())
            checks = []
        case .frameRate: next = profile.changing(fps: Int(value))
        case .cursor: return
        case .resolution:
            next = profile.changing(size: AppleVideoSize(packed: value))
            preferred.fitDisplay = applying?.live.fitDisplay ?? false
        }
        if let next {
            preferred.profile = next
            saveChanges(from: previous)
        }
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
                unconfirmed(kind)
            }
            // Uncertain resolution changes share the original frame deadline.
        }
    }

    private func unconfirmed(_ kind: AppleVideoSetting) {
        values[kind] = nil
        if edit?.automatic == true {
            let time = now()
            adaptive.complete(nil, now: time, uncertain: true)
            // At most two further GETs. Never retransmit an uncertain SET.
            checks = [time + 5_000, time + 15_000]
        }
        finish("未能确认设置，请刷新查看电脑当前值。")
    }

    func receive(_ feedback: AppleVideoFeedback) {
        guard send != nil else { return }
        switch feedback {
        case .presented(let size):
            guard size.isValidMode else { return }
            if presented != size {
                // A full-screen game can change the video geometry without a SET.
                // Refit the zoomed layer and its touch map together. Explicit edits
                // still wait for both the frame and the encoder reply in confirmSize.
                let refit = presented != nil && edit?.kind != .resolution
                presented = size
                if refit { viewportRevision &+= 1 }
            }
            if edit?.kind == .resolution {
                edit?.frame = size
                confirmSize()
            }
        case let .result(kind, id, status, value):
            if kind == .cursor {
                cursor.receive(id: id, status: status, value: value)
                return
            }
            guard status <= 3, status != 0 || kind.accepts(value),
                  let request = take(kind, id: id) else { return }
            if kind == .frameRate && status == 0 { lastKnownFPS = Int(value) }
            if status == 1 { unsupported.insert(kind) }
            if request.operation == .query {
                values[kind] = status == 0 ? value : nil
                if kind == .bitrate {
                    if status == 0 { adaptive.read(Int(value), now: now()) }
                    if status == 0 || status == 1 { checks = [] }
                }
                return
            }
            guard let edit, edit.kind == kind else { return }
            if kind != .resolution, request.operation == .verify, status > 1 {
                unconfirmed(kind)
                return
            }
            if status == 0 && value == edit.requested {
                if kind == .resolution {
                    self.edit?.acknowledged = true
                    confirmSize()
                } else {
                    values[kind] = value
                    if edit.automatic {
                        adaptive.complete(Int(value), now: now())
                    } else if !edit.temporary {
                        saveConfirmed(kind, value)
                    } else if kind == .bitrate {
                        adaptive.read(Int(value), now: now())
                    }
                    finish("设置已生效。", applied: true)
                }
            } else if kind != .resolution {
                values[kind] = status != 1 && kind.accepts(value) ? value : nil
                if edit.automatic {
                    // A rejection with the requested value is still not an ACK.
                    let actual = values[kind].map(Int.init)
                    adaptive.complete(value == edit.requested ? nil : actual, now: now())
                    if let actual { adaptive.read(actual, now: now()) }
                }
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
        if !edit.restoring && !edit.temporary { saveConfirmed(.resolution, edit.requested) }
        viewportRevision &+= 1
        finish(edit.restoring ? "未能确认新画面，已恢复原分辨率。" : "串流分辨率已切换。", applied: !edit.restoring)
        if edit.lostVirtualAccess { notice = "串流已调整，防窥状态变化，虚拟屏未同步。" }
        if edit.syncVirtual { resizeDesktop(frame) }
    }

    // A new frame and the encoder reply can arrive in either order. If either
    // is missing, attempt one bounded restore, never a loop of SET requests.
    func resizeTimeout() {
        guard let edit, edit.kind == .resolution else { return }
        if let pending = requests[.resolution] { _ = take(.resolution, id: pending.id) }
        if edit.restoring {
            // Input resumes even if the host stayed at an unconfirmed new size.
            if let presented, presented.packed != edit.previous { viewportRevision &+= 1 }
            values[.resolution] = nil
            finish("画面分辨率未确认，请刷新或重新连接。")
            return
        }
        self.edit = Edit(kind: .resolution, requested: edit.previous, previous: edit.previous, restoring: true)
        issue(.resolution, .set)
    }

    private func finish(_ message: String, applied: Bool = false) {
        resizeTimer?.cancel()
        resizeTimer = nil
        let automatic = edit?.automatic == true
        if automatic { relayHealth.automaticResult(at: now()) }
        edit = nil
        if !automatic { notice = message }
        if applying != nil {
            // Dismissing the panel is not a cancellation of an explicit Apply.
            // A changed display or a suspended session still retires the plan.
            if applied && !refreshAfterEdit {
                continueApplying()
            } else {
                applying = nil
                remaining.removeAll()
            }
        }
        if refreshAfterEdit {
            refreshAfterEdit = false
            displayChanged()
        }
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
            begin(.resolution, value: value, syncVirtual: desktop.size != size, temporary: true)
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
