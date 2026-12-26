// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

@main
@MainActor
struct FlashLinkApp: App {
    @StateObject private var environment = StreamEnvironment()

    var body: some Scene {
        WindowGroup {
            ConnectionView(playback: environment.playback, presenter: environment.presenter)
        }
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
    @Environment(\.openURL) private var openURL
    @ObservedObject var playback: AppleLANPlayback
    let presenter: AVSampleBufferDisplayLayerPresenter

    @State private var ip = ""
    @State private var savedHosts: [AppleDiscoveredHost] = []
    @State private var savedRevision = 0
    @State private var savedError: String?
    @State private var pendingAddress: AppleDiscoveredHost?
    @State private var host: AppleDiscoveredHost?
    @State private var paired = false
    @State private var forgetTarget: AppleDiscoveredHost?
    @State private var forgetting = false
    @State private var lookup: Task<Void, Never>?
    @State private var preparation: Task<Void, Never>?
    @State private var cancelling = false
    @State private var lookupError: String?
    @State private var denied = false
    @State private var launchError: String?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let layout = proxy.size.width >= 772
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: 18))
                    : AnyLayout(VStackLayout(spacing: 18))
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 22) {
                            HStack(spacing: 10) {
                                Image("FlashLinkMark").resizable().scaledToFit()
                                    .frame(width: 36, height: 36).accessibilityHidden(true)
                                Text("FlashLink").font(.title.bold())
                            }
                            .padding(.top, 16)
                            layout {
                                VStack(spacing: 18) {
                                    if !savedHosts.isEmpty || savedError != nil { savedComputers }
                                    discovery
                                }
                                .disabled(preparation != nil || forgetting)
                                details.id("connectionDetails")
                            }
                        }
                        .padding(22)
                        .frame(maxWidth: 920)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollDismissesKeyboard(.interactively)
                    .background(Color(uiColor: .systemGroupedBackground))
                    .onChange(of: host) { selected in
                        guard selected != nil, proxy.size.width < 772 else { return }
                        withAnimation { scroll.scrollTo("connectionDetails", anchor: .top) }
                    }
                    .onChange(of: preparation != nil) { preparing in
                        guard preparing, proxy.size.width < 772 else { return }
                        withAnimation { scroll.scrollTo("connectionDetails", anchor: .top) }
                    }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }
        .task(id: savedRevision) {
            do {
                let items = try await Task.detached { try AppleLANConnector.savedHosts() }.value
                guard !Task.isCancelled else { return }
                savedHosts = items
                savedError = nil
            } catch {
                guard !Task.isCancelled else { return }
                savedHosts = []
                savedError = error.localizedDescription
            }
        }
        .confirmationDialog("忘记这台电脑？", isPresented: Binding(
            get: { forgetTarget != nil },
            set: { if !$0 { forgetTarget = nil } }
        ), titleVisibility: .visible, presenting: forgetTarget) { target in
            Button("忘记配对", role: .destructive) { forget(target) }
        } message: { target in
            Text("将删除「\(target.name)」的本机配对和密钥。如需撤销 Windows 上的授权，请同时在电脑上移除此设备。")
        }
        .fullScreenCover(isPresented: Binding(
            get: { playback.phase != .idle },
            set: { if !$0 { playback.stop() } }
        )) {
            StreamView(playback: playback, presenter: presenter)
                .interactiveDismissDisabled()
        }
        .onChange(of: playback.phase) { phase in
            if phase == .idle { pendingAddress = nil }
            guard phase == .playing, let selected = pendingAddress else { return }
            pendingAddress = nil
            Task {
                do {
                    try await Task.detached { try AppleLANConnector.recordAddress(host: selected) }.value
                    savedRevision += 1
                } catch {
                    savedError = "未能更新电脑地址，下次可以手动查找。"
                }
            }
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                playback.enterForeground()
                savedRevision += 1
            case .inactive:
                playback.enterInactive()
            case .background:
                cancelLookup()
                cancelPreparation()
                playback.enterBackground()
            @unknown default: break
            }
        }
    }

    private var savedComputers: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("已配对", systemImage: "lock.shield").font(.headline)
            ForEach(savedHosts, id: \.id) { computer in
                HStack(spacing: 10) {
                    Button {
                        select(computer)
                        connect(to: computer)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(computer.name).font(.body.weight(.medium)).lineLimit(1)
                                Text(computer.address).font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle.fill").font(.title2).foregroundStyle(Color.accentColor)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("连接并进入桌面")
                    Menu {
                        Button("查看详情") { select(computer) }
                        Button("忘记这台电脑", role: .destructive) { forgetTarget = computer }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 44, height: 44)
                    }
                    .accessibilityLabel("管理\(computer.name)")
                }
            }
            if let savedError { Text(savedError).font(.footnote).foregroundStyle(.secondary) }
        }.panel()
    }

    private func select(_ computer: AppleDiscoveredHost) {
        cancelLookup()
        focused = false
        lookupError = nil
        launchError = nil
        paired = true
        host = computer
    }

    private var discovery: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("查找电脑", systemImage: "desktopcomputer").font(.headline)
            Text("请在 Windows 上打开 FlashLink，确保两台设备在同一局域网。查找和串流需要本地网络权限。")
                .font(.subheadline).foregroundStyle(.secondary)
            TextField("电脑的 IPv4 地址", text: $ip)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .submitLabel(.search)
                .onSubmit { findComputer() }
                .onChange(of: ip) { _ in
                    cancelLookup()
                    host = nil
                    launchError = nil
                    lookupError = nil
                    denied = false
                }

            Button(action: { lookup == nil ? findComputer() : cancelLookup() }) {
                HStack {
                    if lookup != nil { ProgressView() }
                    Text(lookup == nil ? "查找电脑" : "取消查找").fontWeight(.semibold)
                }.frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(.black)
            .disabled(ip.isEmpty)

            if let lookupError {
                Text(lookupError).font(.subheadline).foregroundStyle(.secondary)
                if denied, let settings = URL(string: UIApplication.openSettingsURLString) {
                    Button("打开系统设置") { openURL(settings) }
                }
            }
        }.panel()
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 9) {
                Label(host?.name ?? "我的电脑", systemImage: host == nil ? "network" : "display")
                    .font(.headline)
                if let host {
                    Text(host.endpoint).font(.body.monospacedDigit())
                    Text(paired ? "已保存配对 · 连接时将验证电脑身份" : "新电脑 · 需要在 Windows 上允许连接")
                        .font(.footnote).foregroundStyle(.secondary)
                    if preparation != nil {
                        connectionProgress
                    } else {
                        Button { connect(to: host) } label: {
                            Label(paired ? "进入桌面" : "配对并连接", systemImage: paired ? "play.fill" : "lock.open")
                                .fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 32)
                        }
                        .buttonStyle(.borderedProminent)
                        .foregroundStyle(.black)
                        .disabled(forgetting)
                        if paired {
                            Button("忘记这台电脑", role: .destructive) { forgetTarget = host }
                                .font(.subheadline)
                                .disabled(forgetting)
                        }
                    }
                    if let launchError {
                        Text(launchError).font(.subheadline).foregroundStyle(.red)
                    }
                } else {
                    Text(savedHosts.isEmpty ? "输入电脑地址后，可在这里查看主机是否响应。" : "点按已配对的电脑进入桌面。如果电脑换了地址，请用新地址查找。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
            }.panel()
            if let timeline = playback.lastTimeline {
                VStack(alignment: .leading, spacing: 12) {
                    Text("上次串流").font(.headline)
                    if let message = playback.outcome {
                        Text(message).font(.subheadline).foregroundStyle(.secondary)
                    }
                    StreamMetrics(timeline: timeline)
                    if let release = playback.lastRelease {
                        let clean = release.isCleanlyReleased && release.callbackBridgeStatus.isVerifiedZero
                        Label(clean ? "播放器与回调已释放" : "资源释放未确认",
                              systemImage: clean ? "checkmark.circle" : "exclamationmark.triangle")
                            .font(.footnote)
                    }
                }.panel()
            }
        }
    }

    private var connectionProgress: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let code = playback.confirmationCode, !cancelling, scenePhase == .active {
                Text("确认两端的代码一致后，在电脑上选择「允许连接」。")
                    .font(.subheadline)
                Text(code).font(.title3.monospaced().bold()).privacySensitive()
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ProgressView(cancelling ? "正在取消…" : (paired || playback.pairingSaved) ? "正在验证电脑并启动桌面…" : "正在请求配对…")
                    .font(.subheadline)
            }
            Button("取消连接", action: cancelPreparation)
                .disabled(cancelling)
        }
    }

    private func cancelLookup() {
        lookup?.cancel()
        lookup = nil
    }

    private func findComputer() {
        guard preparation == nil, !forgetting, lookup == nil else { return }
        focused = false
        denied = false
        launchError = nil
        host = nil
        lookupError = nil
        let address = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        lookup = Task {
            defer { if !Task.isCancelled { lookup = nil } }
            do {
                let result = try await AppleLANDiscovery.lookup(address: address)
                try Task.checkCancellation()
                let known = try await isPaired(result)
                guard !Task.isCancelled else { return }
                paired = known
                host = result
            } catch {
                guard !Task.isCancelled else { return }
                if case AppleLANDiscoveryError.denied = error { denied = true }
                lookupError = error.localizedDescription
            }
        }
    }

    private func isPaired(_ host: AppleDiscoveredHost) async throws -> Bool {
        try await Task.detached { try AppleLANConnector.isPaired(host: host) }.value
    }

    private func connect(to selected: AppleDiscoveredHost) {
        guard playback.phase == .idle, preparation == nil, !forgetting, scenePhase == .active else { return }
        focused = false
        launchError = nil
        cancelling = false
        preparation = Task {
            defer {
                preparation = nil
                cancelling = false
                savedRevision += 1
            }
            do {
                try await playback.connect(to: selected, pairing: !paired)
                paired = true
                pendingAddress = selected
                return
            } catch is CancellationError {
                // Windows may already have committed the grant. Re-read protected storage below.
            } catch AppleClientBeginError.busy {
                launchError = "另一个会话正在使用播放器，请等它退出后再试。"
            } catch {
                if !Task.isCancelled {
                    launchError = (error as? LocalizedError)?.errorDescription ?? "无法启动串流，请检查电脑后重试。"
                }
            }
            do {
                paired = try await isPaired(selected)
            } catch {
                host = nil
                lookupError = error.localizedDescription
            }
        }
    }

    private func cancelPreparation() {
        guard let preparation else { return }
        cancelling = true
        preparation.cancel()
    }

    private func forget(_ selected: AppleDiscoveredHost) {
        guard preparation == nil, !forgetting else { return }
        forgetting = true
        launchError = nil
        Task {
            defer { forgetting = false }
            do {
                try await Task.detached { try AppleLANConnector.forget(host: selected) }.value
                if host?.id == selected.id {
                    paired = false
                    host = nil
                }
                savedRevision += 1
            } catch {
                savedError = error.localizedDescription
            }
        }
    }
}

private extension View {
    func panel() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}

private extension AppleLANPlayback {
    var outcome: String? {
        if timedOut { return "等待桌面画面超时，请重新启动主机会话。" }
        guard let failure = lastFailure else { return nil }
        switch failure {
        case .connectionFailed(_, let code, _): return "建流失败（\(code)），请检查主机和本地网络权限。"
        case .noVideoTraffic: return "已连接，但没有收到视频。请检查网络和主机防火墙。"
        case .noCompleteVideoFrame: return "未收到完整关键帧，请检查局域网质量。"
        case .firstFrameDecodeFailed, .localDecodeFailed: return "本机视频解码失败，请检查主机编码设置。"
        case .streamInterrupted: return "串流中断，请重新启动主机会话。"
        case .remoteGracefulTermination: return "电脑已结束本次串流。"
        }
    }
}
