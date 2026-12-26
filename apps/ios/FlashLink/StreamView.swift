// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import Foundation
import SwiftUI

@MainActor
struct StreamView: View {
    @ObservedObject var playback: AppleLANPlayback
    let presenter: AVSampleBufferDisplayLayerPresenter

    @ObservedObject private var desktop: AppleLANDesktopControls
    private enum Page { case input, desktop, quality }
    @ObservedObject private var video: AppleLANVideoControls
    @State private var page = Page.input
    @State private var windowSize: CGSize = .zero
    @Environment(\.displayScale) private var displayScale
    @State private var confirmExit = false

    init(playback: AppleLANPlayback, presenter: AVSampleBufferDisplayLayerPresenter) {
        self.playback = playback
        self.presenter = presenter
        desktop = playback.desktopControls
        video = playback.desktopControls.video
    }

    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("flashlink.mobile.pointerMode") private var mode = ApplePointerInteractionMode.directTouch
    @AppStorage("flashlink.mobile.trackpadSensitivityTenths") private var speed = 10
    @AppStorage("flashlink.mobile.hardwareKeyboard") private var forwardHardwareKeyboard = true
    @State private var controlsOpen = false
    @State private var showDiagnostics = false
    @State private var keyboardVisible = false
    @State private var keyboardHeight: CGFloat = 0
    @State private var resetTrigger = 0
    @State private var muted = false
    @State private var rightEdge = false
    @State private var heightFraction: CGFloat = 0.35

    private var allowsInput: Bool {
        playback.desktopReady && scenePhase == .active && !controlsOpen && !desktop.isLeaving
            && desktop.switchingDisplay == nil && !desktop.changingPrivacy && !video.resizing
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
                    prefersLandscapeOnPhone: true, respectSafeAreaForVideo: true,
                    gestureConfiguration: MobileGestureConfiguration(trackpadSensitivity: CGFloat(speedTenths) / 10),
                    forwardHardwareKeyboard: forwardHardwareKeyboard
                ),
                interactionMode: $mode,
                isKeyboardPresented: $keyboardVisible,
                zoomResetTrigger: resetTrigger,
                onKeyboardHeightChanged: { keyboardHeight = $0 },
                allowsRemoteInput: allowsInput
            )
            .allowsHitTesting(allowsInput)
            .accessibilityHidden(!allowsInput)

            if scenePhase != .active {
                Color.black.ignoresSafeArea()
            } else if let recovery = playback.recovery,
                      playback.phase != .stopping && playback.phase != .idle && playback.phase != .suspended {
                // Keep covering the old desktop through reconnect and first-frame wait.
                StreamRecoveryView(stage: recovery.stage, attempt: recovery.attempt,
                                   remainingSeconds: recovery.remainingSeconds) {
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
            } else if controlsOpen {
                Color.black.opacity(0.35).ignoresSafeArea()
                    .onTapGesture { closeControls() }
                    .accessibilityHidden(true)
                controls
            } else {
                StreamControlButton(rightEdge: $rightEdge, heightFraction: $heightFraction) {
                    openControls()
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
                    .padding(.top, keyboardVisible && keyboardHeight < 100 ? 56 : 6)
                    .frame(maxHeight: .infinity, alignment: .top)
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
                    .padding(.top, 6)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .ignoresSafeArea(.keyboard)
        .statusBarHidden()
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear { windowSize = geometry.size }
                .onChange(of: geometry.size) { windowSize = $0 }
        })
        .onChange(of: page) { next in
            desktop.setPanelVisible(next == .desktop)
            video.setPanelVisible(next == .quality)
        }
        .onChange(of: video.viewportRevision) { _ in resetTrigger &+= 1 }
        .onChange(of: desktop.viewportRevision) { _ in resetTrigger &+= 1 }
        .onChange(of: scenePhase) { phase in
            if phase != .active { suspendInput() }
        }
        .onChange(of: playback.desktopReady) { ready in
            if !ready { suspendInput() }
        }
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
                    Text(page == .desktop ? "显示器与防窥" : "串流画质").font(.headline)
                    Spacer()
                    Button {
                        if page == .desktop { desktop.refresh() } else { video.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(page == .desktop ? "刷新显示器和防窥状态" : "刷新串流画质")
                    .disabled(desktop.changingPrivacy || desktop.switchingDisplay != nil ||
                              video.isBusy || video.checking || video.loadingDesktop)
                } else {
                    Image("FlashLinkMark").resizable().scaledToFit()
                        .frame(width: 23, height: 23).accessibilityHidden(true)
                    Text("串流控制").font(.headline)
                    Spacer()
                    if playback.isWAN {
                        Label(playback.isRelay ? "个人中继" : "跨网直连", systemImage: "globe")
                            .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    }
                }
                Button(action: closeControls) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel("关闭控制面板")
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
                    DesktopControlsPanel(
                        privacy: desktop.privacy, connected: desktop.hasHeartbeat,
                        canToggle: desktop.canTogglePrivacy, warning: desktop.warning,
                        displays: desktop.displays, switching: desktop.switchingDisplay,
                        notice: desktop.displayNotice, changePrivacy: desktop.setPrivacy,
                        acknowledge: desktop.acknowledgePrivacyOff, select: desktop.selectDisplay
                    )
                } else {
                    inputOptions
                }
            }

            Divider()
            exitButton
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .frame(maxWidth: 366, maxHeight: panelHeight)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(12)
        .accessibilityAddTraits(.isModal)
    }

    private var qualityPanel: some View {
        LiveQualityPanel(
            values: video.values, unsupported: video.unsupported, resolution: video.resolution,
            presented: video.presented, checking: video.checking, progress: video.progress,
            notice: video.notice, privateScreen: desktop.canRestoreOnExit,
            loadingDesktop: video.loadingDesktop, desktop: video.virtualDesktop,
            matchedVirtualSize: video.matchedVirtualSize,
            window: AppleVideoSize(width: Int(windowSize.width * displayScale),
                                   height: Int(windowSize.height * displayScale)),
            setResolution: video.setResolution, setFrameRate: video.setFrameRate,
            setBitrate: video.setBitrate, matchVirtual: video.matchVirtual
        )
    }

    private var panelHeight: CGFloat {
        if page == .desktop { return 445 }
        if page == .quality { return desktop.canRestoreOnExit ? 590 : 375 }
        return showDiagnostics ? 686 : (mode == .trackpad ? 562 : 472)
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

    private var inputOptions: some View {
        VStack(spacing: 14) {
            Picker("触控模式", selection: $mode) {
                Text("直接触控").tag(ApplePointerInteractionMode.directTouch)
                Text("触控板").tag(ApplePointerInteractionMode.trackpad)
            }
            .pickerStyle(.segmented)

            if mode == .trackpad {
                trackpadSpeed
            }

            HStack(spacing: 10) {
                Button {
                    closeControls()
                    keyboardVisible = true
                } label: {
                    Label("输入文字", systemImage: "keyboard")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                Button {
                    resetTrigger &+= 1
                    closeControls()
                } label: {
                    Label("复位视图", systemImage: "arrow.up.left.and.arrow.down.right")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
            }
            .font(.subheadline)
            .buttonStyle(.bordered)
            Button { page = .quality } label: {
                HStack {
                    Label("串流画质", systemImage: "slider.horizontal.3")
                    Spacer()
                    if let size = video.presented {
                        Text(size.pixels).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(desktop.changingPrivacy || desktop.switchingDisplay != nil || desktop.privacy == .preparing)
            Button { page = .desktop } label: {
                HStack {
                    Label("显示器与防窥", systemImage: "display.2")
                    Spacer()
                    Text(desktop.privacy.label(connected: desktop.hasHeartbeat))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(video.isBusy)
            Toggle("外接键盘控制电脑", isOn: $forwardHardwareKeyboard)
            // Apply the change even if a disconnect removes the menu this turn.
            Toggle("仅本机静音", isOn: Binding(
                get: { muted },
                set: { value in
                    playback.player.setAudioMuted(value)
                    muted = value
                }
            ))
            Divider()
            DisclosureGroup("串流诊断", isExpanded: $showDiagnostics) {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    diagnostics
                }
                .padding(.top, 10)
            }
        }
        .padding(.vertical, 8)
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
            LabeledContent("连接方式", value: playback.isWAN
                           ? (playback.isRelay ? "个人中继 · QUIC" : "跨网直连 · QUIC") : "局域网")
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
        muted = playback.player.isAudioMuted
        page = showDesktop ? .desktop : .input
        controlsOpen = true
    }

    private func closeControls() {
        page = .input
        confirmExit = false
        controlsOpen = false
        showDiagnostics = false
    }

    private func suspendInput() {
        keyboardVisible = false
        closeControls()
        playback.player.handleFocusLost()
    }
}

/// Store the vertical position as a fraction so the button stays reachable after resizing an iPad window.
private struct StreamControlButton: View {
    @Binding var rightEdge: Bool
    @Binding var heightFraction: CGFloat
    let action: () -> Void
    @GestureState private var drag: CGPoint? = nil

    var body: some View {
        GeometryReader { proxy in
            let inset: CGFloat = 30
            let travel = max(1, proxy.size.height - 2 * inset)
            let right = max(inset, proxy.size.width - inset)
            let x = rightEdge ? right : inset
            let y = inset + travel * heightFraction
            Button(action: action) {
                Image("FlashLinkMark").resizable().scaledToFit()
                    .frame(width: 26, height: 26)
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
                    .overlay(Circle().stroke(.white.opacity(0.25), lineWidth: 1))
                    .shadow(color: .black.opacity(0.2), radius: 4, y: 2)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("串流控制")
            .accessibilityHint("轻点打开控制面板，拖动可调整位置")
            // Limit the drag recognizer to the button, before position expands the layout.
            .contentShape(Circle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 8, coordinateSpace: .named("streamControls"))
                    .updating($drag) { value, location, _ in location = value.location }
                    .onEnded { value in
                        rightEdge = value.location.x > proxy.size.width / 2
                        heightFraction = min(1, max(0, (value.location.y - inset) / travel))
                    }
            )
            .position(
                x: min(right, max(inset, drag?.x ?? x)),
                y: min(inset + travel, max(inset, drag?.y ?? y))
            )
        }
        .coordinateSpace(name: "streamControls")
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
            if let hardware = timeline.usingHardwareDecoder {
                LabeledContent("视频解码", value: hardware ? "硬件" : "软件")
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
