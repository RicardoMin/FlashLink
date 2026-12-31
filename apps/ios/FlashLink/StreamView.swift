// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import Foundation
import Network
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct StreamView: View {
    @ObservedObject var playback: AppleLANPlayback
    let presenter: AVSampleBufferDisplayLayerPresenter
    private let openDevices: (() -> Void)?
    private let requestPointerLock: ((Bool) -> Void)?

    @ObservedObject private var external = ExternalDisplay.shared
    @ObservedObject private var desktop: AppleLANDesktopControls
    private enum Page: String {
        case input = "控制中心", desktop = "显示器与防窥", quality = "画面设置"
        case gamepad = "虚拟操控", sound = "声音"
        case shortcuts = "组合键", options = "操作设置", diagnostics = "串流诊断"
    }
    @StateObject private var shortcuts: StreamShortcuts
    @ObservedObject private var video: AppleLANVideoControls
    @ObservedObject private var cursor: AppleCursorControls
    @State private var page = Page.input
    @State private var windowSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale
    @State private var confirmExit = false

    init(playback: AppleLANPlayback, presenter: AVSampleBufferDisplayLayerPresenter,
         openDevices: (() -> Void)? = nil, requestPointerLock: ((Bool) -> Void)? = nil) {
        self.playback = playback
        self.presenter = presenter
        self.openDevices = openDevices
        self.requestPointerLock = requestPointerLock
        desktop = playback.desktopControls
        sound = playback.desktopControls.audio
        video = playback.desktopControls.video
        cursor = playback.desktopControls.video.cursor
        _pad = State(initialValue: AppleGamepad(input: playback.player.inputController))
        _shortcuts = StateObject(wrappedValue: StreamShortcuts(input: playback.player.inputController))
    }

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("flashlink.mobile.pointerMode") private var mode = ApplePointerInteractionMode.directTouch
    @AppStorage("flashlink.mobile.directCursor") private var directCursor = true
    @AppStorage("flashlink.mobile.mouseDrag") private var mouseDrag = false
    @AppStorage("flashlink.mobile.trackpadSensitivityTenths") private var speed = 10
    @AppStorage("flashlink.mobile.hardwareKeyboard") private var forwardHardwareKeyboard = true
    @AppStorage("flashlink.mobile.priorityShortcuts") private var prioritizeShortcuts = true
    @AppStorage("flashlink.mobile.swapCommandControl") private var swapCommandAndControl = false
    @AppStorage("flashlink.mobile.controlsShortcut") private var controlsShortcut = true
    @AppStorage("flashlink.mobile.mouse.relative") private var relativeMouse = false
    @AppStorage("flashlink.mobile.mouse.speed") private var mouseSpeed = 1.0
    @AppStorage("flashlink.mobile.mouse.reverseScroll") private var reverseScroll = false
    @AppStorage("flashlink.mobile.mouse.trackpadGestures") private var trackpadGestures = true
    // A new stream must never capture the pointer just because the previous one did.
    @State private var lockPointer = false
    @State private var pointerLocked = false
    @State private var controlsOpen = false
    @State private var refreshRequested: Date?
    @AppStorage("flashlink.mobile.streamHUD") private var showHUD = false
    @AppStorage("flashlink.mobile.orb.opacity") private var idleOpacity = 0.46
    @AppStorage("flashlink.mobile.overlay.haptics") private var overlayHaptics = true
    @State private var pcKeyboard = false
    @State private var arranging = false
    @State private var arrangingPad = false
    @State private var pad: AppleGamepad
    @AppStorage("flashlink.mobile.pad.mode") private var padMode = ApplePadMode.off
    @AppStorage("flashlink.mobile.pad.physical") private var physicalPad = true
    @AppStorage("flashlink.mobile.pad.opacity") private var padOpacity = 0.76
    @AppStorage("flashlink.mobile.pad.scale") private var padScale = 1.0
    @AppStorage("flashlink.mobile.pad.deadZone") private var deadZone = 0.14
    @State private var keyboardVisible = false
    @State private var keyboardHeight: CGFloat = 0
    @State private var resetTrigger = 0
    @ObservedObject private var sound: AppleStreamAudio
    @AppStorage("flashlink.mobile.playbackVolume") private var volume = 1.0

    private var allowsInput: Bool {
        playback.desktopReady && scenePhase == .active && !controlsOpen && !arranging && !arrangingPad && !desktop.isLeaving
            && desktop.switchingDisplay == nil && !desktop.changingPrivacy && !video.resizing && !desktop.desktopRestricted
    }

    private var mouseSettings: ApplePointerSettings {
        ApplePointerSettings(relative: relativeMouse, sensitivity: CGFloat(mouseSpeed), reverseScroll: reverseScroll,
                             lockPointer: lockPointer && !pcKeyboard && !keyboardVisible,
                             trackpadGestures: trackpadGestures)
    }

    private var speedTenths: Int { max(3, min(60, speed)) }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Keep the display layer mounted while waiting for the first presentation.
            AppleIOSStreamContainerView(
                presenter: presenter,
                inputController: playback.player.inputController,
                configuration: AppleStreamHostingConfiguration(
                    prefersLandscapeOnPhone: true,
                    keepScreenAwake: scenePhase == .active && playback.phase != .stopping && playback.phase != .idle,
                    respectSafeAreaForVideo: true,
                    gestureConfiguration: MobileGestureConfiguration(trackpadSensitivity: CGFloat(speedTenths) / 10),
                    forwardHardwareKeyboard: forwardHardwareKeyboard,
                    prioritizeShortcuts: prioritizeShortcuts,
                    swapCommandAndControl: swapCommandAndControl, pointerSettings: mouseSettings
                ),
                interactionMode: $mode,
                isKeyboardPresented: $keyboardVisible,
                zoomResetTrigger: resetTrigger,
                onKeyboardHeightChanged: { keyboardHeight = $0 },
                onOpenControls: controlsShortcut ? { openControls() } : nil,
                onPointerLockChanged: { requested, locked in
                    requestPointerLock?(requested)
                    DispatchQueue.main.async { pointerLocked = locked }
                },
                allowsRemoteInput: allowsInput
            )
            .background {
                AppleStreamDisplayMonitor(
                    playback: playback, presenter: presenter,
                    streamFPS: playback.desktopReady && scenePhase == .active ? video.streamFPS : nil
                )
            }
            .allowsHitTesting(allowsInput)
            .accessibilityHidden(!allowsInput)

            if scenePhase != .active {
                Color.black.ignoresSafeArea()
            } else if let recovery = playback.recovery,
                      playback.phase != .stopping && playback.phase != .idle && playback.phase != .suspended {
                // Keep covering the old desktop through reconnect and first-frame wait.
                StreamRecoveryView(stage: recovery.stage, attempt: recovery.attempt,
                                   remainingSeconds: recovery.remainingSeconds,
                                   switchingToRelay: playback.lastFailure == .directPathDegraded) {
                    playback.stop()
                }
                .transition(.identity)
            } else if !playback.desktopReady {
                waitingOverlay
            } else if desktop.isLeaving {
                ProgressView("正在退出串流")
                    .tint(.white).foregroundStyle(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.black.ignoresSafeArea())
            } else if desktop.desktopRestricted {
                restrictedDesktop
            } else if controlsOpen {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture { closeControls() }
                    .accessibilityHidden(true)
                controls
            } else {
                streamOverlays
                streamStatus
            }
        }
        .background {
            #if compiler(>=6.4) && !targetEnvironment(macCatalyst)
            if #available(iOS 27.0, *) {
                ExternalDisplayAccessory().allowsHitTesting(false)
            }
            #endif
        }
        .ignoresSafeArea(.keyboard)
        .statusBarHidden()
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { windowSize = geometry.size }
                .onChange(of: geometry.size) { windowSize = $0 }
        })
        .onAppear {
            updateCursor()
            updateTouchMode()
            playback.player.setAudioVolume(Float(volume))
        }
        .onChange(of: volume) { playback.player.setAudioVolume(Float($0)) }
        .onChange(of: mode) { _ in updateCursor() }
        .onChange(of: directCursor) { _ in updateCursor() }
        .onChange(of: mouseDrag) { _ in updateTouchMode() }
        .onChange(of: relativeMouse) { enabled in
            if !enabled { lockPointer = false }
            updateCursor()
        }
        .onDisappear {
            external.stop(ifSource: presenter)
            pad.disconnect()
        }
        .task(id: playback.isWAN) {
            guard playback.isWAN else { return }
            let monitor = NWPathMonitor()
            let updates = AsyncStream<Bool>(bufferingPolicy: .bufferingNewest(1)) { continuation in
                monitor.pathUpdateHandler = { path in
                    continuation.yield(path.status == .unsatisfied)
                }
                monitor.start(queue: DispatchQueue(label: "FlashLink.Stream.NetworkPath"))
            }
            defer { monitor.cancel() }
            for await unavailable in updates {
                guard !Task.isCancelled else { break }
                playback.setNetworkUnavailable(unavailable)
            }
        }
        .onChange(of: keyboardVisible) { shown in
            if shown { pcKeyboard = false }
        }
        .onChange(of: page) { next in
            desktop.setPanelVisible(next == .desktop)
            video.setPanelVisible(next == .quality)
            if next == .options { cursor.refresh() }
        }
        .onChange(of: video.viewportRevision) { _ in resetTrigger &+= 1 }
        .onChange(of: desktop.viewportRevision) { _ in resetTrigger &+= 1 }
        .onChange(of: scenePhase) { phase in
            if phase != .active {
                external.stop(ifSource: presenter)
                suspendInput()
            }
        }
        .onChange(of: playback.desktopReady) { ready in
            if !ready {
                external.stop(ifSource: presenter)
                suspendInput()
            }
        }
        .onChange(of: desktop.isLeaving) { leaving in
            if leaving { external.stop(ifSource: presenter) }
        }
        .onChange(of: desktop.desktopRestricted) { restricted in
            if restricted {
                suspendInput()
            } else if playback.desktopReady && scenePhase == .active && !desktop.isLeaving {
                _ = playback.refreshVideo()
            }
        }
    }

    // Keep the stream and its heartbeat alive while the host cannot show
    // its input desktop. Never forward a tap against the last visible frame.
    private var restrictedDesktop: some View {
        ScrollView {
            VStack(spacing: 12) {
                Label("Windows 已切换桌面", systemImage: "lock.shield")
                    .font(.headline)
                Text("远程输入已暂停。如果电脑上出现管理员授权提示（UAC），请在电脑上确认或取消。返回原桌面后会自动恢复。")
                    .font(.callout)
                if let warning = desktop.warning { Text(warning).font(.footnote.bold()) }
                if external.sharing { stopExternalOutput }
                exitButton
            }
            .multilineTextAlignment(.center)
            .padding()
            .frame(maxWidth: 430)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
            .padding()
            .frame(maxWidth: .infinity)
        }
        .background(Color.black.opacity(0.8).ignoresSafeArea())
        .accessibilityIdentifier("stream.restrictedDesktop")
    }

    private func updateTouchMode() {
        playback.player.inputController.touchInputMode = mouseDrag ? .directMouse : .nativeMultiTouchWithFallback
    }

    private func updateCursor() {
        cursor.update(directVisible: directCursor, trackpad: mode == .trackpad || relativeMouse)
    }

    private var padInset: CGFloat {
        guard padMode == .gamepad && !pcKeyboard else { return 0 }
        // Keep the orb and pinned keys clear of the shoulder and face buttons.
        return min(windowSize.width * 0.30, min(185, windowSize.height * 0.36 + 22))
    }

    @ViewBuilder
    private var streamOverlays: some View {
        if arranging || arrangingPad {
            Color.black.opacity(0.42).ignoresSafeArea()
            if arrangingPad { padOverlay }
            else { PinnedShortcuts(shortcuts: shortcuts, arranging: true).padding(.horizontal, padInset) }
            Button("完成调整") { arranging = false; arrangingPad = false }
                .buttonStyle(.borderedProminent).buttonBorderShape(.capsule)
                .frame(maxHeight: .infinity, alignment: arrangingPad ? .center : .bottom).padding(.bottom, 6)
        } else {
            if allowsInput && !keyboardVisible {
                GameControllerBridge(pad: pad, mode: pcKeyboard ? .off : padMode,
                                     physicalEnabled: physicalPad, deadZone: deadZone)
                    .frame(width: 1, height: 1).allowsHitTesting(false)
                if pcKeyboard {
                    DesktopKeyboardView(input: playback.player.inputController, useIME: {
                        pcKeyboard = false
                        keyboardVisible = true
                    }, hide: { pcKeyboard = false })
                } else {
                    if padMode != .off { padOverlay }
                    if shortcuts.pinnedCount > 0 {
                        PinnedShortcuts(shortcuts: shortcuts, arranging: false).padding(.horizontal, padInset)
                    }
                }
            }
            StreamControlButton { openControls() }
                .padding(.horizontal, padInset)
                .padding(.bottom, pcKeyboard ? min(400, windowSize.height * 0.68 + 8) : 0)
        }
    }

    private var streamStatus: some View {
        VStack(spacing: 4) {
            if desktop.warning == nil, !keyboardVisible, !arranging, !arrangingPad,
               showHUD, let window = video.window {
                StreamStatusHUD(window: window)
            }
            if external.sharing { stopExternalOutput }
            if allowsInput && mouseSettings.lockPointer {
                Button { lockPointer = false } label: {
                    Label(pointerLocked ? "指针已锁定 · 点按解锁" : "窗口内移动 · 取消锁定请求",
                          systemImage: pointerLocked ? "lock.fill" : "lock.open")
                        .font(.caption.bold()).padding(.horizontal, 12).padding(.vertical, 8)
                        .foregroundStyle(.white).background(.black.opacity(0.72), in: Capsule())
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("input.unlock")
            }
            if let warning = desktop.warning {
                Button { openControls(showDesktop: true) } label: {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .frame(minHeight: 44)
                        .background(.black.opacity(0.85), in: RoundedRectangle(cornerRadius: 14))
                }
                .padding(.horizontal, 12)
            }
            // iPad can keep the IME active without a visible software keyboard or dismiss key.
            if keyboardVisible && keyboardHeight < 100 {
                Button { keyboardVisible = false } label: {
                    Label("结束文字输入", systemImage: "keyboard.chevron.compact.down")
                        .font(.subheadline)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .background(.regularMaterial, in: Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 6)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    private var stopExternalOutput: some View {
        Button { external.stop(ifSource: presenter) } label: {
            Label("停止外接输出", systemImage: "stop.circle.fill")
                .font(.caption.bold()).padding(.horizontal, 12).padding(.vertical, 8)
                .foregroundStyle(.white).background(.black.opacity(0.72), in: Capsule())
                .frame(minHeight: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("output.stop")
    }

    private var padOverlay: some View {
        VirtualGamepad(pad: pad, mode: padMode, scale: padScale, opacity: padOpacity,
                       deadZone: deadZone, haptics: overlayHaptics, arranging: arrangingPad)
    }

    private var waitingOverlay: some View {
        VStack(spacing: 18) {
            ProgressView().tint(.white)
            Text(status).font(.headline)
            if playback.phase != .stopping && playback.phase != .idle {
                Button("退出串流") { playback.stop() }
                    .buttonStyle(.bordered)
                    .tint(.white)
            }
        }
        .foregroundStyle(.white)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }

    private var status: String {
        switch playback.phase {
        case .connecting: return "正在连接电脑"
        case .recovering: return "正在尝试重新连接"
        case .waitingForFrame: return "正在等待桌面画面"
        case .suspended: return "串流已暂停"
        case .resuming: return "正在恢复桌面画面"
        case .idle, .stopping: return "正在退出串流"
        case .playing: return "播放中"
        }
    }

    private var controls: some View {
        VStack(spacing: 0) {
            HStack {
                if page != .input {
                    Button { page = .input } label: {
                        Image(systemName: "chevron.left").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("返回串流控制")
                    Text(page.rawValue).font(.headline).minimumScaleFactor(0.75).lineLimit(1)
                    Spacer()
                    if page == .desktop || page == .quality {
                        Button {
                            if page == .desktop { desktop.refresh() } else { video.refresh() }
                        } label: {
                            Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("刷新" + page.rawValue)
                        .disabled(desktop.changingPrivacy || desktop.switchingDisplay != nil ||
                                  video.isBusy || video.checking || video.loadingDesktop)
                    }
                } else {
                    Image("FlashLinkMark").resizable().scaledToFit()
                        .frame(width: 23, height: 23).accessibilityHidden(true)
                    Text("控制中心").font(.headline)
                    Spacer()
                    Label(path, systemImage: playback.isWAN ? "globe" : "wifi")
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                }
                if external.sharing {
                    Button { external.stop(ifSource: presenter) } label: {
                        Image(systemName: "stop.circle.fill").font(.title2).frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("停止外接输出")
                    .accessibilityIdentifier("output.stopInPanel")
                }
                Button(action: closeControls) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("关闭控制面板")
                .keyboardShortcut(controlsShortcut && forwardHardwareKeyboard
                                  ? KeyboardShortcut(".", modifiers: [.control, .shift]) : nil)
            }

            ScrollView {
                if page != .desktop, let warning = desktop.warning {
                    Button { page = .desktop } label: {
                        Label(warning, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote.bold())
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    }
                    .disabled(video.isBusy)
                }
                if page == .quality {
                    qualityPanel
                } else if page == .desktop {
                    VStack(spacing: 8) {
                        ExternalDisplayPanel(presenter: presenter, playback: playback, closeControls: closeControls,
                                             openDevices: openDevices)
                        Divider()
                        DesktopControlsPanel(
                            privacy: desktop.privacy, connected: desktop.hasHeartbeat,
                            canToggle: desktop.canTogglePrivacy, warning: desktop.warning,
                            displays: desktop.displays, switching: desktop.switchingDisplay,
                            notice: desktop.displayNotice, changePrivacy: desktop.setPrivacy,
                            acknowledge: desktop.acknowledgePrivacyOff, select: desktop.selectDisplay
                        )
                    }
                } else if page == .gamepad {
                    GamepadPanel(mode: $padMode, scale: $padScale, opacity: $padOpacity, deadZone: $deadZone,
                                 physical: $physicalPad, haptics: $overlayHaptics, arrange: {
                        pcKeyboard = false
                        arrangingPad = true
                        closeControls()
                    }, close: {
                        pcKeyboard = false
                        closeControls()
                    })
                } else if page == .shortcuts {
                    ShortcutPanel(shortcuts: shortcuts, capture: desktop.shortcutCapture, arrange: {
                        closeControls()
                        pcKeyboard = false
                        arranging = true
                    }, close: closeControls)
                } else if page == .options {
                    inputOptions
                } else if page == .sound {
                    StreamSoundPanel(audio: sound, volume: $volume)
                } else if page == .diagnostics {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in diagnostics }.padding(.vertical, 12)
                } else {
                    dashboard
                }
            }

            Divider()
            exitButton
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .frame(maxWidth: page == .input ? 550 : 430, maxHeight: panelHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(12)
        .accessibilityAddTraits(.isModal)
    }

    private var qualityPanel: some View {
        LiveQualityPanel(
            video: video, playback: playback, privateScreen: desktop.canRestoreOnExit,
            external: external.sharing ? external.size : nil,
            window: AppleVideoSize(width: Int(windowSize.width * displayScale),
                                   height: Int(windowSize.height * displayScale))
        )
    }

    private var panelHeight: CGFloat {
        if page == .desktop { return 580 }
        if page == .sound { return 510 }
        if page == .quality { return desktop.canRestoreOnExit || external.sharing ? 645 : 535 }
        if page == .input { return windowSize.width < 520 ? 430 : 350 }
        return 525
    }

    private var exitButton: some View {
        Button(role: .destructive) {
            if desktop.needsExitConfirmation { confirmExit = true } else { playback.leaveDesktop() }
        } label: {
            Label("退出串流", systemImage: "rectangle.portrait.and.arrow.right")
                .frame(maxWidth: .infinity, minHeight: 48)
        }
        .disabled(desktop.changingPrivacy || desktop.switchingDisplay != nil)
        .confirmationDialog("退出时如何处理防窥？", isPresented: $confirmExit, titleVisibility: .visible) {
            Button("请求锁定电脑并退出") { playback.leaveDesktop() }
            if desktop.canRestoreOnExit {
                Button("恢复实体屏并退出", role: .destructive) { playback.leaveDesktop(lock: false) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅在防窥开启且你是最后一位观看者时生效。恢复实体屏会让旁人看到桌面。")
        }
    }

    private var path: String {
        if playback.isRelay { return "个人中继" }
        if playback.isFixed { return "指定 QUIC 直连" }
        if playback.isNativeAddress { return "指定地址直连" }
        return playback.isWAN ? "跨网直连" : "局域网"
    }

    private func tile(_ name: String, _ symbol: String, active: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol).font(.system(size: 20, weight: .medium))
                    .frame(height: 24).accessibilityHidden(true)
                Text(name).font(.subheadline.weight(.medium)).minimumScaleFactor(0.72).lineLimit(1)
            }
            .foregroundStyle(active ? Color.white : Color.primary)
            .frame(maxWidth: .infinity, minHeight: 70)
            .background(active ? Color.flashAction : Color.primary.opacity(0.07),
                        in: RoundedRectangle(cornerRadius: 15, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }

    private var dashboard: some View {
        let count = windowSize.width < 520 ? 3 : 4
        return LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 9), count: count), spacing: 9) {
            tile("画面设置", "slider.horizontal.3") { page = .quality }
                .disabled(desktop.changingPrivacy || desktop.switchingDisplay != nil || desktop.privacy == .preparing)
            tile("虚拟键盘", "keyboard", active: pcKeyboard) {
                pcKeyboard.toggle()
                closeControls()
            }
            tile("输入文字", "character.cursor.ibeam") {
                pcKeyboard = false
                closeControls()
                keyboardVisible = true
            }
            tile("组合键", "command") { page = .shortcuts }
            tile("显示与防窥", "display.2", active: desktop.canRestoreOnExit || external.sharing) { page = .desktop }
                .disabled(video.isBusy)
            tile(mode == .trackpad ? "触控板" : "直接触控", mode == .trackpad ? "rectangle.and.hand.point.up.left" : "hand.tap") {
                mode = mode == .trackpad ? .directTouch : .trackpad
            }
            tile("复位视图", "arrow.up.left.and.arrow.down.right") {
                resetTrigger &+= 1
                closeControls()
            }
            tile("声音", sound.silentHere || volume == 0 ? "speaker.slash.fill" : "speaker.wave.2", active: sound.silentHere) { page = .sound }
            tile("虚拟操控", "gamecontroller", active: padMode != .off) { page = .gamepad }
            tile("串流状态", "speedometer", active: showHUD) { showHUD.toggle() }
            tile("操作设置", "gearshape") { page = .options }
            tile("串流诊断", "waveform.path.ecg") { page = .diagnostics }
        }
        .padding(.vertical, 8)
    }

    private var inputOptions: some View {
        VStack(spacing: 14) {
            Picker("触控模式", selection: $mode) {
                Text("直接触控").tag(ApplePointerInteractionMode.directTouch)
                Text("触控板").tag(ApplePointerInteractionMode.trackpad)
            }
            .pickerStyle(.segmented)
            if mode == .directTouch {
                Toggle("用鼠标左键模拟滑动", isOn: $mouseDrag)
                    .accessibilityIdentifier("input.mouseDrag")
                Text("游戏不响应手指滑动时开启。轻点始终发送鼠标左键，长按发送右键。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if mode == .trackpad {
                trackpadSpeed
            } else if relativeMouse {
                Text("相对移动会请求显示电脑光标，关闭后恢复直接触控偏好。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Toggle("直接触控时显示电脑光标", isOn: $directCursor)
                    .disabled(cursor.unsupported || cursor.checking || cursor.visible == nil)
                if cursor.unsupported {
                    Text("电脑端不支持控制光标。").font(.footnote).foregroundStyle(.secondary)
                } else if cursor.failed {
                    Button("未能确认光标状态，点此重试") { cursor.refresh() }.font(.footnote)
                }
            }
            Toggle("外接键盘控制电脑", isOn: $forwardHardwareKeyboard)
            if forwardHardwareKeyboard {
                Toggle("优先透传组合键", isOn: $prioritizeShortcuts)
                    .accessibilityIdentifier("input.priorityShortcuts")
                Text("让电脑优先处理复制、粘贴、修饰键加方向键及 ⌥Tab 等操作。系统保留的 ⌘Tab 等仍由本机处理。")
                    .font(.footnote).foregroundStyle(.secondary)
                Toggle("交换 ⌘ 和 Control", isOn: $swapCommandAndControl)
                    .accessibilityHint("将外接键盘的 Command 发送为 Ctrl，Control 发送为 Windows 键")
                if swapCommandAndControl {
                    Text("⌘C、⌘V 对应电脑的复制和粘贴。Control 对应 Win 键。系统保留的快捷键仍由本机处理。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Toggle("⌃ ⇧ . 打开控制中心", isOn: $controlsShortcut)
                    .accessibilityIdentifier("input.panelShortcut")
                if controlsShortcut {
                    Text("按 Control + Shift + 句点打开或关闭面板。关闭此选项可将组合键发送到电脑。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Divider()
            mouseOptions
            Divider()
            Toggle("虚拟按键触感", isOn: $overlayHaptics)
            Toggle("顶部显示帧率和延迟", isOn: $showHUD)
            Divider()
            LabeledContent("悬浮球闲置不透明度", value: "\(Int(idleOpacity * 100))%")
            Slider(value: $idleOpacity, in: 0.25...1, step: 0.05)
                .accessibilityLabel("悬浮球闲置不透明度")
            Text("虚拟键盘支持多指同时按住。轻点修饰键后按下一个键，双击锁定，再点解除。Fn 可切换箭头和导航键。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .padding(.vertical, 10)
    }

    private var mouseOptions: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("外接鼠标与触控板", systemImage: "computermouse").font(.headline)
            Toggle("相对移动", isOn: $relativeMouse)
                .accessibilityIdentifier("input.relative")
            if relativeMouse {
                Text("按移动距离控制电脑光标。指针离开窗口后，移回画面即可继续。")
                    .font(.footnote).foregroundStyle(.secondary)
                if requestPointerLock != nil {
                    Toggle("本次串流锁定鼠标指针", isOn: $lockPointer)
                        .accessibilityIdentifier("input.lock")
                    Text("连接鼠标后全屏使用。关闭面板后向 iPadOS 请求锁定，获准后鼠标可连续移动。点按顶部按钮解锁，打开面板或切换窗口时暂停锁定。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                HStack {
                    Text("鼠标速度")
                    Spacer()
                    Text(String(format: "%.2f×", Double(mouseSettings.sensitivity))).monospacedDigit()
                    Button { mouseSpeed = 1 } label: {
                        Image(systemName: "arrow.counterclockwise").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("恢复默认鼠标速度").disabled(mouseSettings.sensitivity == 1)
                }
                Slider(value: Binding(get: { Double(mouseSettings.sensitivity) }, set: { mouseSpeed = $0 }),
                       in: 0.25...4, step: 0.25)
                    .accessibilityLabel("外接鼠标速度")
            }
            Toggle("反转滚动方向", isOn: $reverseScroll)
                .accessibilityIdentifier("input.reverseScroll")
            if UIDevice.current.userInterfaceIdiom == .pad {
                Toggle("触控板缩放与平移", isOn: $trackpadGestures)
                    .accessibilityIdentifier("input.trackpadGestures")
                Text("指针未锁定时，双指捏合缩放画面，放大后双指滑动平移画面。关闭后双指滑动始终滚动电脑内容。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var trackpadSpeed: some View {
        let value = String(format: "%.1f×", Double(speedTenths) / 10)
        return VStack(spacing: 0) {
            HStack {
                Text("指针速度")
                Spacer()
                Text(value).monospacedDigit().foregroundStyle(.secondary)
                Button { speed = 10 } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("恢复默认指针速度")
                .disabled(speedTenths == 10)
            }
            Slider(value: Binding(
                get: { Double(speedTenths) },
                set: { speed = Int($0.rounded()) }
            ), in: 3...60, step: 1)
            .accessibilityLabel("触控板指针速度")
            .accessibilityValue(value)
        }
    }

    private var diagnostics: some View {
        let audio = playback.player.audioDiagnostics
        return VStack(spacing: 8) {
            CopyStreamReport { playback.diagnosticReport }
            let sent = refreshRequested.map { Date().timeIntervalSince($0) < 2 } ?? false
            Button {
                if playback.refreshVideo() { refreshRequested = Date() }
            } label: {
                Label(sent ? "已请求关键帧" : "刷新画面", systemImage: sent ? "checkmark" : "arrow.clockwise")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .buttonStyle(.bordered)
            .disabled(sent || video.resizing || desktop.switchingDisplay != nil || desktop.changingPrivacy)
            .accessibilityHint("画面卡住时，向电脑请求新的完整画面")
            LabeledContent("本次自动重连", value: "\(playback.recoveredConnections) 次")
            LabeledContent("关键帧请求 / 解码重建请求",
                           value: "\(playback.keyframeRequests) / \(playback.rebuildRequests)")
            LabeledContent("连接方式", value: playback.isWAN && !playback.isFixed && !playback.isNativeAddress ? path + " · QUIC" : path)
            let display = playback.displayCapabilities
            if display.maximumFPS > 0 {
                LabeledContent("屏幕上限", value: "\(display.maximumFPS) Hz")
            }
            if let timing = playback.displayTiming {
                let callbacks = timing.callbackFPS.map { "\($0) 次/秒" } ?? "采样中"
                LabeledContent("请求刷新 / 显示回调", value: "\(timing.preferredFPS) Hz · \(callbacks)")
                if display.limit != .none {
                    Text(display.limit == .lowPower ? "低电量模式下限制刷新率" : "设备温度较高，已降低刷新率请求")
                        .foregroundStyle(.secondary)
                }
            }
            if let window = video.window {
                LabeledContent("接收 / 上屏", value: "\(window.receivedFPS) / \(window.renderedFPS) FPS")
                LabeledContent("视频流量", value: AppleVideoPreferences.mbps(window.videoKbps) + " Mbps")
                LabeledContent("控制通道往返", value: window.rttMs.map { "\($0) ms" } ?? "—")
                LabeledContent("当前窗口缺帧", value: "\(window.missing)")
                if let latency = window.latency {
                    Divider()
                    StreamLatencyRows(latency: latency)
                    Divider()
                } else if let decode = window.averageDecodeMs {
                    LabeledContent("平均解码", value: String(format: "%.1f ms", decode))
                }
                LabeledContent("自动降档 / 回升 / 回退",
                               value: "\(video.automaticCuts) / \(video.automaticRises) / \(video.probeReversals)")
            }
            if let timeline = playback.player.currentTimeline {
                StreamMetrics(timeline: timeline)
            }
            Divider()
            LabeledContent("音频引擎", value: audio.isRunning ? "运行中" : "未运行")
            LabeledContent("解码包 / 渲染帧", value: "\(audio.decodedPackets) / \(audio.renderedFrames)")
            LabeledContent("音频解码错误 / 欠载", value: "\(audio.decodeErrors) / \(audio.underrunInterruptions)")
        }
        .font(.footnote.monospacedDigit())
    }

    private func openControls(showDesktop: Bool = false) {
        keyboardVisible = false
        playback.player.handleFocusLost()
        page = showDesktop ? .desktop : .input
        controlsOpen = true
    }

    private func closeControls() {
        page = .input
        confirmExit = false
        controlsOpen = false
    }

    private func suspendInput() {
        lockPointer = false
        pcKeyboard = false
        arranging = false
        arrangingPad = false
        pad.suspend()
        keyboardVisible = false
        closeControls()
        playback.player.handleFocusLost()
    }
}

struct CopyStreamReport: View {
    let report: () -> String
    @State private var copied = false

    var body: some View {
        Button {
            UIPasteboard.general.setItems([[UTType.utf8PlainText.identifier: report()]], options: [.localOnly: true])
            copied = true
        } label: {
            Label(copied ? "已复制诊断摘要" : "复制诊断摘要", systemImage: copied ? "checkmark" : "doc.on.doc")
                .frame(minHeight: 34)
        }
        .buttonStyle(.bordered)
        .accessibilityHint("仅将连接阶段、耗时和性能统计复制到本机")
    }
}

extension PlayerTimelineSnapshot {
    var decoderSummary: String {
        guard let negotiatedCodec else { return "未协商" }
        let codec = negotiatedCodec == .hevc ? "HEVC" : "H.264"
        let path = usingHardwareDecoder.map { $0 ? "硬件解码" : "软件解码" } ?? "硬解未确认"
        return "\(codec) · \(path)"
    }
}

struct StreamMetrics: View {
    let timeline: PlayerTimelineSnapshot

    var body: some View {
        VStack(spacing: 8) {
            LabeledContent("建流", value: latency(timeline.connectionElapsedMs))
            LabeledContent("首帧解码", value: latency(timeline.firstFrameDecodeElapsedMs))
            LabeledContent("首帧入队", value: latency(timeline.firstFrameEnqueueElapsedMs))
            LabeledContent("首帧上屏", value: latency(timeline.firstFramePresentElapsedMs))
            LabeledContent("视频解码", value: timeline.decoderSummary)
            if timeline.preferredCodec == .hevc && timeline.negotiatedCodec == .h264 {
                Text("电脑未协商到 HEVC，已使用 H.264。").foregroundStyle(.secondary)
            }
            LabeledContent("解码 / 上屏 / 丢帧",
                           value: "\(timeline.decodedFrames) / \(timeline.presentedFrames) / \(timeline.droppedFrames)")
        }
        .font(.footnote.monospacedDigit())
    }

    private func latency(_ value: Double?) -> String {
        guard let value else { return "—" }
        return String(format: "%.1f ms", value)
    }
}
