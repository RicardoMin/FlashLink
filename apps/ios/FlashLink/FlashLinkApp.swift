// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

@main
@MainActor
struct FlashLinkApp: App {
    var body: some Scene {
        WindowGroup(id: "devices") { DeviceWindow() }
    }
}

@MainActor
private struct DeviceWindow: View {
    @StateObject private var environment = StreamEnvironment()

    var body: some View {
        ConnectionView(playback: environment.playback, presenter: environment.presenter)
    }
}

// Keep the presenter and player together when SwiftUI rebuilds the window.
@MainActor
private final class StreamEnvironment: ObservableObject {
    let presenter: AVSampleBufferDisplayLayerPresenter
    let playback: AppleLANPlayback

    init() {
        let display = AVSampleBufferDisplayLayerPresenter()
        presenter = display
        playback = AppleLANPlayback(player: AppleStreamPlayer(presenter: display))
    }
}

@MainActor
private struct ConnectionView: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var playback: AppleLANPlayback
    let presenter: AVSampleBufferDisplayLayerPresenter

    @StateObject private var identity = StreamWindow()
    @ObservedObject private var windows = StreamWindows.shared

    @AppStorage("flashlink.mobile.picture") private var pictureData = Data()
    @Environment(\.displayScale) private var displayScale
    @State private var window = AppleVideoSize(width: 1920, height: 1080)
    @AppStorage("flashlink.mobile.lan.computerAudio") private var legacyAudio = true
    @AppStorage("flashlink.mobile.audio") private var soundData = Data()
    @State private var hosts: [AppleDiscoveredHost] = []
    @State private var selection: String?
    @State private var loading = true
    @State private var savedRevision = 0
    @State private var feedback: String?
    @State private var refreshError: String?
    @State private var statuses: [String: AppleLANReachability] = [:]
    @State private var check: Task<Void, Never>?
    @State private var forgetTarget: AppleDiscoveredHost?
    @State private var forgetting = false
    @State private var sheet: DeviceSheet?
    @State private var queued: Join?
    @State private var joining: Join?
    @State private var preparation: Task<Void, Never>?
    @State private var cancelling = false
    @State private var launchError: String?
    @State private var retryAudio: Join?
    @State private var retryVideo: Join?

    private enum DeviceSheet: Identifiable, Equatable {
        case search, pairCode, guide
        case network(AppleDiscoveredHost), diagnostics(AppleDiscoveredHost)

        var id: String {
            switch self {
            case .search: return "search"
            case .pairCode: return "pairCode"
            case .guide: return "guide"
            case .network(let host): return host.id
            case .diagnostics(let host): return "diagnostics-" + host.id
            }
        }
    }

    private struct Join {
        let host: AppleDiscoveredHost
        let pairing: Bool
        var wan = false
        var justPaired = false
        var smart = false
        var compatibilityAudio = false
        var compatibilityVideo = false
    }

    private var audio: Binding<AppleAudioPreference> {
        let data = $soundData
        let old = legacyAudio
        return Binding(get: {
            AppleAudioPreference.load(data.wrappedValue, legacyComputerAudio: old)
        }, set: { preference in
            if let encoded = try? JSONEncoder().encode(preference) { data.wrappedValue = encoded }
        })
    }

    private var showLast: Bool {
        selection != nil && playback.lastHostID == selection
    }

    private var picture: Binding<AppleVideoPreferences> {
        let data = $pictureData
        return Binding(get: {
            let legacy = UserDefaults.standard.string(forKey: "flashlink.mobile.lan.quality")
            return AppleVideoPreferences(stored: data.wrappedValue, legacy: legacy.flatMap(AppleLANQuality.init))
        }, set: { next in
            if let encoded = try? JSONEncoder().encode(next) { data.wrappedValue = encoded }
        })
    }

    private var busyElsewhere: Bool {
        windows.owner != nil && windows.owner !== identity
    }

    private func openManagement(_ next: DeviceSheet) {
        guard windows.claim(identity) else { return }
        cancelCheck()
        sheet = next
    }

    private func returnToOwner() {
        windows.activateOwner {
            feedback = "未能切换窗口，请从多任务视图打开原窗口。"
        }
    }

    private func recordWindow(_ size: CGSize) {
        window = AppleVideoSize(width: Int(size.width * displayScale), height: Int(size.height * displayScale))
    }

    var body: some View {
        ZStack {
            DeviceHome(
                hosts: hosts, statuses: statuses, refreshing: check != nil,
                loading: loading, feedback: feedback ?? refreshError,
                previous: showLast ? playback.lastTimeline : nil, report: showLast ? playback.lastReport : nil,
                release: showLast ? playback.lastRelease : nil, outcome: showLast ? playback.outcome : nil,
                selection: $selection, picture: picture, window: window, audio: audio,
                covers: .shared, coverRevision: savedRevision,
                showingDevices: windows.owner == nil && playback.phase == .idle && sheet == nil,
                add: { openManagement(.search) },
                addWAN: { openManagement(.pairCode) },
                connect: { connect(Join(host: $0, pairing: false, smart: true)) },
                connectLAN: { connect(Join(host: $0, pairing: false)) },
                connectWAN: { connect(Join(host: $0, pairing: false, wan: true)) },
                configureWAN: { openManagement(.network($0)) },
                diagnostics: { sheet = .diagnostics($0) },
                forget: { forgetTarget = $0 }, refresh: refresh,
                guide: { sheet = .guide },
                returnTitle: busyElsewhere ? windows.returnTitle : nil, activateOwner: returnToOwner
            )
            .disabled(preparation != nil || forgetting || playback.phase != .idle)
            .accessibilityHidden(joining != nil || playback.phase != .idle)

            if let joining {
                Color.black.opacity(0.35).ignoresSafeArea()
                JoinProgress(
                    name: joining.host.name, pairing: joining.pairing && !playback.pairingSaved,
                    wan: joining.wan || playback.connectingOverWAN,
                    code: scenePhase == .active && !cancelling ? playback.confirmationCode : nil,
                    cancelling: cancelling, cancel: cancelPreparation
                )
            }
        }
        .background(StreamWindowReader(owner: identity))
        .background(GeometryReader { proxy in
            Color.clear.onAppear { recordWindow(proxy.size) }
                .onChange(of: proxy.size, perform: recordWindow)
                .onChange(of: displayScale) { _ in recordWindow(proxy.size) }
        })
        .onChange(of: windows.devicesRevision) { _ in savedRevision &+= 1 }
        .onChange(of: busyElsewhere) { busy in
            if busy { forgetTarget = nil }
        }
        .background {
            if playback.phase == .idle {
                AppleStreamDisplayMonitor(playback: playback)
            }
        }
        .task(id: savedRevision) { await reload() }
        .sheet(item: $sheet, onDismiss: openQueuedHost) { item in
            switch item {
            case .search, .pairCode:
                AddComputerView(saved: hosts, initial: item == .pairCode ? .pairCode : .nearby) { host, pairing in
                    queued = Join(host: host, pairing: pairing, wan: host.isWANOnly, justPaired: host.isWANOnly)
                    sheet = nil
                }
            case .guide:
                OperationGuide()
            case .network(let host):
                WANSettingsSheet(source: .paired(host))
            case .diagnostics(let host):
                ConnectionDiagnosticsView(host: host) { playback.clearDiagnostics(for: host.id) }
            }
        }
        .confirmationDialog("忘记这台电脑？", isPresented: Binding(
            get: { forgetTarget != nil },
            set: { if !$0 { forgetTarget = nil } }
        ), titleVisibility: .visible, presenting: forgetTarget) { target in
            Button("忘记配对", role: .destructive) { forget(target) }
        } message: { target in
            Text("将删除「\(target.name)」的本机配对、密钥、跨网设置、封面和诊断记录。如需撤销 Windows 上的授权，请同时在电脑上移除此设备。")
        }
        .alert(retryVideo == nil ? "未能连接" : "HEVC 解码失败", isPresented: Binding(
            get: { launchError != nil },
            set: { if !$0 { launchError = nil } }
        )) {
            if let retryVideo {
                Button("仅本次用 H.264 重试") { connect(retryVideo) }
            }
            if let retryAudio {
                Button("重试声音控制") { connect(retryAudio) }
                Button("仅本次使用兼容模式") {
                    var retry = retryAudio
                    // Never bypass audio negotiation on a new route.
                    retry.smart = false
                    retry.compatibilityAudio = true
                    connect(retry)
                }
            }
            Button(retryVideo == nil ? "好" : "取消", role: .cancel) {
                retryAudio = nil
                retryVideo = nil
            }
        } message: { Text(launchError ?? "") }
        .background {
            if UIDevice.current.userInterfaceIdiom == .pad {
                IPadStreamPresentation(playback: playback, presenter: presenter, phase: scenePhase,
                                       isPresented: playback.phase != .idle, onDismiss: streamDismissed)
                    .allowsHitTesting(false)
            }
        }
        .fullScreenCover(isPresented: Binding(
            get: { UIDevice.current.userInterfaceIdiom != .pad && playback.phase != .idle },
            set: { if !$0 { playback.stop() } }
        ), onDismiss: streamDismissed) {
            StreamView(playback: playback, presenter: presenter)
                .interactiveDismissDisabled()
        }
        .onChange(of: scenePhase, perform: sceneChanged)
    }

    private func streamDismissed() {
        guard scenePhase == .active, let retry = playback.h264Retry,
              selection == retry.host.id else { return }
        retryVideo = Join(host: retry.host, pairing: false, wan: retry.wan, compatibilityVideo: true)
        launchError = "本机未能解码电脑发来的 HEVC 画面。可改用 H.264 重新连接，已保存的画面偏好不变。"
    }

    private func recordAddress(_ selected: AppleDiscoveredHost) {
        Task {
            do {
                try await Task.detached { try AppleLANConnector.recordAddress(host: selected) }.value
                windows.savedDevicesChanged()
            } catch {
                feedback = "未能更新电脑地址，下次可以手动查找。"
            }
        }
    }

    private func sceneChanged(_ phase: ScenePhase) {
        switch phase {
        case .active:
            playback.enterForeground()
            savedRevision += 1
        case .inactive:
            playback.enterInactive()
        case .background:
            queued = nil
            cancelCheck()
            statuses = [:]
            cancelPreparation()
            playback.enterBackground()
        @unknown default: break
        }
    }

    private func reload() async {
        do {
            let saved = try await Task.detached { try AppleLANConnector.savedHosts() }.value
            try Task.checkCancellation()
            if saved != hosts {
                cancelCheck()
                statuses = [:]
                hosts = saved
            }
            if !saved.contains(where: { $0.id == selection }) { selection = saved.first?.id }
            feedback = nil
        } catch {
            guard !Task.isCancelled else { return }
            cancelCheck()
            statuses = [:]
            hosts = []
            feedback = error.localizedDescription
        }
        loading = false
    }

    private func refresh() async {
        guard check == nil, preparation == nil, !forgetting, scenePhase == .active else { return }
        refreshError = nil
        if hosts.isEmpty {
            savedRevision += 1
            return
        }
        let snapshot = hosts
        let operation = Task {
            defer { if !Task.isCancelled { check = nil } }
            do {
                let replies = try await AppleLANReachability.check(snapshot)
                guard !Task.isCancelled, hosts == snapshot else { return }
                statuses = replies
            } catch {
                if !Task.isCancelled { refreshError = "未能检查设备状态，请重试。" }
            }
        }
        check = operation
        await operation.value
    }

    private func cancelCheck() {
        check?.cancel()
        check = nil
        refreshError = nil
    }

    // Dismiss the search sheet before presenting either the code or the player.
    private func openQueuedHost() {
        // A late cancellation can still leave a committed Keychain grant.
        windows.finishedManagement(in: identity)
        guard let next = queued else { return }
        queued = nil
        connect(next)
    }

    private func connect(_ next: Join) {
        guard playback.phase == .idle, preparation == nil, !forgetting, scenePhase == .active else { return }
        guard windows.claim(identity, playback: playback) else {
            if busyElsewhere { returnToOwner() }
            return
        }
        let selected = next.host
        let saved = picture
        let choice = saved.wrappedValue.resolved(in: window)
        let sound = audio
        let preference = sound.wrappedValue
        let settings = AppleLANStreamSettings(video: choice.profile, playLocalAudio: preference.playLocalAudio)
        playback.onAudioPreferenceChange = { sound.wrappedValue = $0 }
        retryAudio = nil
        retryVideo = nil
        playback.onVideoPreferenceChange = { saved.wrappedValue = $0 }
        cancelCheck()
        launchError = nil
        cancelling = false
        joining = next
        selection = selected.id
        statuses = [:]
        let operation = Task {
            defer {
                joining = nil
                preparation = nil
                cancelling = false
                // The host may have committed authorization even after cancellation.
                windows.finishedPreparation(in: identity)
                windows.savedDevicesChanged()
            }
            do {
                try await playback.connect(
                    to: selected, pairing: next.pairing, settings: settings, wan: next.wan,
                    justPaired: next.justPaired, automaticBitrate: choice.automaticBitrate,
                    fitDisplay: choice.fitDisplay, codec: choice.codec,
                    h264ForThisConnection: next.compatibilityVideo, smart: next.smart, audio: preference,
                    compatibilityAudio: next.compatibilityAudio
                ) {
                    if let verified = playback.verifiedLANHost { recordAddress(verified) }
                }
            } catch is CancellationError {
                return
            } catch AppleClientBeginError.busy {
                launchError = "另一个会话正在使用播放器，请等它退出后再试。"
            } catch {
                if !Task.isCancelled {
                    if !next.compatibilityAudio, AppleLANPlayback.canRetryWithLegacyAudio(error) {
                        // The host may already have accepted the pairing before audio negotiation.
                        retryAudio = Join(host: selected, pairing: false, wan: next.wan, smart: next.smart,
                                          compatibilityVideo: next.compatibilityVideo)
                    }
                    let reason = (error as? LocalizedError)?.errorDescription ?? "无法启动串流，请检查电脑后重试。"
                    launchError = next.justPaired ? "已保存配对，可从「我的设备」重试。\n\(reason)" : reason
                }
            }
        }
        preparation = operation
        windows.trackPreparation(operation, in: identity)
    }

    private func cancelPreparation() {
        guard let preparation else { return }
        cancelling = true
        preparation.cancel()
    }

    private func forget(_ selected: AppleDiscoveredHost) {
        guard preparation == nil, !forgetting, windows.claim(identity, forgetting: true) else { return }
        cancelCheck()
        forgetting = true
        Task {
            defer {
                forgetting = false
                windows.finishedManagement(in: identity)
            }
            do {
                try await Task.detached { try AppleLANConnector.forget(host: selected) }.value
                await AppleDeviceCovers.shared.remove(selected.id)
                playback.clearDiagnostics(for: selected.id)
                hosts.removeAll { $0.id == selected.id }
                statuses.removeValue(forKey: selected.id)
            } catch {
                feedback = error.localizedDescription
            }
        }
    }
}

private extension AppleLANPlayback {
    var outcome: String? {
        if let controlExitWarning { return controlExitWarning }
        if let recoveryError { return recoveryError }
        if timedOut { return "等待桌面画面超时，请重新启动主机会话。" }
        guard let failure = lastFailure else {
            return recoveredConnections > 0 ? "上次串流已自动重连 \(recoveredConnections) 次。" : nil
        }
        switch failure {
        case .connectionFailed(_, let code, _): return "建流失败（\(code)），请检查主机和网络连接。"
        case .noVideoTraffic: return "已连接，但没有收到视频。请检查网络和主机防火墙。"
        case .noCompleteVideoFrame: return "未收到完整关键帧，请检查网络质量。"
        case .firstFrameDecodeFailed, .localDecodeFailed:
            if h264Retry != nil { return "HEVC 解码失败，可在画面设置中选择 H.264 兼容后重试。" }
            return "本机视频解码失败，请检查主机编码设置。"
        case .streamInterrupted: return "串流中断，请重新启动主机会话。"
        case .wanTransportLost: return "远程连接已中断，请检查网络后重试。"
        case .wanChannelEnded: return "远程通道已关闭，请确认电脑在线且仍允许连接。"
        case .directPathDegraded: return "直连持续丢帧，未能恢复串流，请检查个人中继。"
        case .remoteGracefulTermination: return "电脑已结束本次串流。"
        }
    }
}
