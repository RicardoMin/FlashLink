// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

/// The device page is independent of the player and Keychain. It can be
/// previewed with sample addresses without making discovery requests.
@MainActor
struct DeviceHome: View {
    let hosts: [AppleDiscoveredHost]
    let statuses: [String: AppleLANReachability]
    let refreshing: Bool
    let loading: Bool
    let feedback: String?
    let previous: PlayerTimelineSnapshot?
    let report: String?
    let release: PlayerResourceDiagnostics?
    let outcome: String?
    @Binding var selection: String?
    @Binding var picture: AppleVideoPreferences
    let window: AppleVideoSize
    @Binding var audio: AppleAudioPreference
    let covers: AppleDeviceCovers?
    let coverRevision: Int
    let showingDevices: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedCover: AppleDeviceCover?
    @State private var thumbnails: [String: CGImage] = [:]
    @State private var coverHost: String?
    @State private var editingPicture = false
    let add: () -> Void
    let addWAN: () -> Void
    let connect: (AppleDiscoveredHost) -> Void
    let connectLAN: (AppleDiscoveredHost) -> Void
    let connectWAN: (AppleDiscoveredHost) -> Void
    let configureWAN: (AppleDiscoveredHost) -> Void
    let diagnostics: (AppleDiscoveredHost) -> Void
    let forget: (AppleDiscoveredHost) -> Void
    let refresh: () async -> Void
    let guide: () -> Void
    var returnTitle: String?
    var activateOwner: () -> Void = {}

    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.openURL) private var openURL
    @State private var expanded = false

    private var current: AppleDiscoveredHost? {
        hosts.first { $0.id == selection } ?? hosts.first
    }

    private struct CoverRequest: Equatable {
        let host: AppleDiscoveredHost?
        let devices: [AppleDiscoveredHost]
        let revision: Int
        let visible: Bool
        let refreshing: Bool
    }

    private var request: CoverRequest {
        CoverRequest(host: current, devices: hosts, revision: coverRevision,
                     visible: showingDevices && scenePhase == .active, refreshing: refreshing)
    }

    private func loadArtwork(_ request: CoverRequest) async {
        guard request.visible, let covers, let host = request.host else { return }
        let cached = await covers.cached(for: host.id)
        guard !Task.isCancelled else { return }
        coverHost = host.id
        selectedCover = cached
        guard !host.isWANOnly, !request.refreshing, statuses[host.id] != .differentHost else { return }
        // Let a quick card change or an immediate connection cancel this read.
        do { try await Task.sleep(nanoseconds: 300_000_000) } catch { return }
        let fresh = await covers.refresh(host)
        guard !Task.isCancelled, coverHost == host.id else { return }
        selectedCover = fresh
    }

    private func loadThumbnails(_ request: CoverRequest) async {
        guard request.visible, let covers, !request.refreshing else { return }
        let others = request.devices.filter { $0.id != request.host?.id }
        var images: [String: CGImage] = [:]
        for host in others {
            guard !Task.isCancelled else { return }
            images[host.id] = await covers.thumbnail(for: host.id)
        }
        guard !Task.isCancelled else { return }
        thumbnails = images
        // Check other computers only after a positive response to a manual
        // LAN refresh. Read them one at a time, away from the connection path.
        for host in others where !host.isWANOnly && statuses[host.id] == .responded {
            guard !Task.isCancelled else { return }
            _ = await covers.refresh(host)
            guard !Task.isCancelled else { return }
            let image = await covers.thumbnail(for: host.id)
            guard !Task.isCancelled else { return }
            thumbnails[host.id] = image
        }
    }

    private var artwork: AppleDeviceCover? {
        guard scenePhase == .active, coverHost == current?.id else { return nil }
        return selectedCover
    }

    var body: some View {
        GeometryReader { proxy in
            let wide = proxy.size.width >= 800 && !typeSize.isAccessibilitySize
            VStack(spacing: 0) {
                header.padding(.vertical, 10)
                if let returnTitle {
                    Button(action: activateOwner) {
                        HStack {
                            Label(returnTitle, systemImage: "rectangle.on.rectangle")
                            Spacer()
                            Image(systemName: "arrow.up.forward")
                        }
                        .font(.subheadline.weight(.semibold)).frame(minHeight: 36)
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("windows.return")
                    .padding(.bottom, 6)
                }
                if wide {
                    HStack(alignment: .top, spacing: 28) {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 14) {
                                devicesTitle
                                rows(hosts, wide: true)
                                if hosts.isEmpty && !loading {
                                    Text("查找附近电脑，或使用 Windows 端的跨网配对码。")
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                                networkFeedback
                            }.padding(.vertical, 12)
                        }
                        .frame(width: min(330, proxy.size.width * 0.345))
                        .refreshable { await refresh() }
                        ScrollView {
                            VStack(alignment: .leading, spacing: 18) {
                                featured
                                preferences
                                utilities
                            }.padding(.vertical, 12)
                        }
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                devicesTitle.id("deviceTitle")
                                featured
                                networkFeedback
                                let others = hosts.filter { $0.id != current?.id }
                                if !others.isEmpty { rows(others, wide: false) }
                                preferences
                                utilities
                            }.padding(.vertical, 8)
                        }
                        .refreshable { await refresh() }
                        .onChange(of: selection) { _ in
                            proxy.scrollTo("deviceTitle", anchor: .top)
                        }
                    }
                }
            }
            .padding(.horizontal, wide ? 32 : 18)
            .frame(maxWidth: wide ? 1120 : 610)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
        .task(id: request) { await loadArtwork(request) }
        .task(id: request) { await loadThumbnails(request) }
    }

    private var header: some View {
        HStack(spacing: 5) {
            Image("FlashLinkMark").resizable().scaledToFit().frame(width: 36, height: 36)
                .accessibilityHidden(true)
            Text("FlashLink").font(.title2.bold())
            Spacer()
            if supportsMultipleWindows {
                Button { openWindow(id: "devices") } label: {
                    Image(systemName: "plus.rectangle.on.rectangle")
                        .font(.title3).frame(width: 44, height: 44)
                }
                .keyboardShortcut("n", modifiers: .command)
                .accessibilityIdentifier("windows.new")
                .accessibilityLabel("新建窗口")
            }
            Button(action: add) {
                Image(systemName: "plus").font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 36, height: 36)
                    .background(Color.flashAction, in: Circle())
                    .frame(width: 44, height: 44)
            }
            .disabled(returnTitle != nil)
            .accessibilityLabel("添加电脑")
        }
    }

    private var devicesTitle: some View {
        HStack {
            Text("我的设备").font(.title.bold())
            Spacer()
            if hosts.contains(where: { !$0.isWANOnly }) {
                Button { Task { await refresh() } } label: {
                    HStack(spacing: 6) {
                        if refreshing { ProgressView().controlSize(.small) }
                        else { Image(systemName: "arrow.clockwise") }
                        Text(refreshing ? "检查中" : "刷新")
                    }.font(.subheadline.weight(.medium)).frame(minHeight: 44)
                }
                .disabled(refreshing)
                .accessibilityHint("检查已配对电脑是否在局域网响应")
            }
        }
    }

    private func rows(_ computers: [AppleDiscoveredHost], wide: Bool) -> some View {
        VStack(spacing: 10) {
            ForEach(computers, id: \.id) { host in
                let selected = wide && host.id == current?.id
                let status = statuses[host.id]
                HStack(spacing: 2) {
                    Button { selection = host.id } label: {
                        HStack(spacing: 12) {
                            Group {
                                if scenePhase == .active, let poster = selected ? artwork?.poster : thumbnails[host.id] {
                                    Image(decorative: poster, scale: 1).resizable().scaledToFill().privacySensitive()
                                } else {
                                    Image(systemName: "desktopcomputer")
                                        .font(.title3.weight(.medium)).foregroundStyle(Color.flashAction)
                                }
                            }
                            .frame(width: 42, height: 42)
                            .background(Color.accentColor.opacity(0.13))
                            .clipShape(RoundedRectangle(cornerRadius: 13))
                            .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 5) {
                                Text(host.name).font(.body.weight(.semibold)).lineLimit(1)
                                if host.isWANOnly {
                                    Label("跨网配对", systemImage: "globe").font(.caption).foregroundStyle(.secondary)
                                } else {
                                    ViewThatFits(in: .horizontal) {
                                        HStack(spacing: 6) {
                                            HostStatus(value: status)
                                            Text(host.address).monospacedDigit().foregroundStyle(.secondary)
                                        }
                                        HostStatus(value: status)
                                    }.font(.caption)
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(minHeight: 46)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("切换到这台电脑")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    Button { host.isWANOnly ? connectWAN(host) : connect(host) } label: {
                        Image(systemName: host.isWANOnly ? "globe" : "play.fill").frame(width: 44, height: 44)
                    }
                    .disabled(status == .differentHost || returnTitle != nil)
                    .accessibilityLabel(host.isWANOnly ? "跨网连接\(host.name)" : "智能连接\(host.name)")
                    .accessibilityHint("跨网时可能使用蜂窝数据")
                }
                .padding(.leading, 14).padding(.trailing, 4).padding(.vertical, 12)
                .background(Color(uiColor: .secondarySystemGroupedBackground),
                            in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(selected ? Color.accentColor : .clear, lineWidth: 1.6))
                .contextMenu {
                    if returnTitle == nil && !host.isWANOnly && status != .differentHost {
                        Button("仅局域网连接") { connectLAN(host) }
                    }
                    Button("跨网设置") { configureWAN(host) }.disabled(returnTitle != nil)
                    Button("连接诊断") { diagnostics(host) }
                    Button("忘记这台电脑", role: .destructive) { forget(host) }.disabled(returnTitle != nil)
                }
            }
        }
    }

    @ViewBuilder
    private var networkFeedback: some View {
        if let feedback { Text(feedback).font(.footnote).foregroundStyle(.secondary) }
        if statuses.values.contains(.denied), let url = URL(string: UIApplication.openSettingsURLString) {
            Button("允许访问本地网络") { openURL(url) }.font(.callout)
        }
    }

    @ViewBuilder
    private var featured: some View {
        if loading && hosts.isEmpty {
            ProgressView("正在读取设备…").frame(maxWidth: .infinity, minHeight: 208)
        } else {
            let status = current.flatMap { statuses[$0.id] }
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(current?.name ?? "连接你的电脑")
                            .font(.title2.bold()).lineLimit(2).truncationMode(.middle)
                        if let current, current.isWANOnly {
                            Label("跨网配对", systemImage: "globe")
                                .font(.subheadline.weight(.medium))
                        } else if let current {
                            Text(current.address).font(.subheadline.monospacedDigit())
                            HostStatus(value: status).font(.caption.weight(.medium))
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Color(uiColor: .systemBackground).opacity(0.86), in: Capsule())
                        } else {
                            Text("在 Windows 端打开 FlashLink，查找附近电脑或生成跨网配对码。")
                                .font(.subheadline).frame(maxWidth: 214, alignment: .leading)
                        }
                    }
                    Spacer()
                    if let current {
                        Menu {
                            if !current.isWANOnly && status != .differentHost {
                                Button("仅局域网连接") { connectLAN(current) }
                            }
                            Button("跨网设置") { configureWAN(current) }
                            Button("连接诊断") { diagnostics(current) }
                            Button(current.isWANOnly ? "添加局域网地址" : "使用新地址查找", action: add)
                            Button("忘记这台电脑", role: .destructive) { forget(current) }
                        } label: {
                            Image(systemName: "ellipsis").font(.headline)
                                .frame(width: 36, height: 36)
                                .background(Color(uiColor: .systemBackground).opacity(0.8), in: Circle())
                                .frame(width: 44, height: 44)
                        }
                        .disabled(returnTitle != nil)
                        .accessibilityLabel("管理\(current.name)")
                    }
                }
                Spacer(minLength: 48)
                if returnTitle != nil {
                    Label("另一个窗口正在使用连接", systemImage: "rectangle.on.rectangle")
                        .font(.subheadline.weight(.medium)).padding(12)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { actions(status: status) }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 8) { actions(status: status) }
                    }
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, minHeight: 224, alignment: .leading)
            .background {
                if let artwork {
                    DeviceArtwork(cover: artwork, animate: request.visible).id(artwork.id)
                } else {
                    DeviceCover()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            if let current {
                if returnTitle == nil && !current.isWANOnly && status != .differentHost {
                    Text("智能连接优先使用局域网，不可达时尝试跨网，可能使用蜂窝数据。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                VStack(spacing: 8) {
                    Button { configureWAN(current) } label: {
                        WANSettingsRow(detail: "信令服务器、指定直连与个人中继")
                    }
                    .disabled(returnTitle != nil)
                    .accessibilityHint("仅调整\(current.name)的跨网设置")
                    Divider()
                    Button { diagnostics(current) } label: {
                        HStack {
                            Label("连接诊断", systemImage: "waveform.path.ecg")
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                        }.contentShape(Rectangle()).frame(minHeight: 44)
                    }
                    .accessibilityIdentifier("home.diagnostics")
                }
                .buttonStyle(.plain)
                .panel(vertical: 8)
            }
            if status == .differentHost {
                Text("这个地址上的电脑身份已变化。请核对 Windows 端的地址后重新查找。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private func actions(status: AppleLANReachability?) -> some View {
        if current?.isWANOnly != true {
            localAction(status: status)
        }
        if let current, !current.isWANOnly, status != .differentHost {
            Menu {
                Button("仅局域网连接") { connectLAN(current) }
                Button("跨网连接") { connectWAN(current) }
            } label: {
                routeButton("手动连接", icon: "chevron.down")
            }
            .accessibilityHint("选择仅局域网或跨网连接")
        } else {
            Button {
                if let current { connectWAN(current) }
                else { addWAN() }
            } label: {
                routeButton(current == nil ? "跨网配对" : "跨网连接", icon: "globe")
            }
            .buttonStyle(.plain)
            .accessibilityHint(current == nil ? "输入 Windows 端生成的配对码" : "按这台电脑的跨网设置连接，可能消耗蜂窝数据")
        }
    }

    private func routeButton(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 16).frame(minHeight: 48)
            .background(Color(red: 0.12, green: 0.18, blue: 0.40).opacity(0.88), in: Capsule())
    }

    private func localAction(status: AppleLANReachability?) -> some View {
        Button {
            if let current, status != .differentHost { connect(current) }
            else { add() }
        } label: {
            HStack(spacing: 9) {
                if current == nil {
                    Image(systemName: "plus")
                    Text("添加电脑")
                } else if status == .differentHost {
                    Text("重新查找")
                    Image(systemName: "magnifyingglass")
                } else {
                    Image(systemName: "play.fill").font(.subheadline)
                    Text("智能连接")
                }
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(Color(red: 0.10, green: 0.15, blue: 0.31))
            .padding(.horizontal, 18).frame(minHeight: 48)
            .background(.white, in: Capsule())
        }
        .buttonStyle(.plain)
    }

    private var preferences: some View {
        VStack(alignment: .leading, spacing: 14) {
            Button { editingPicture = true } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("画面设置", systemImage: "slider.horizontal.3").font(.headline)
                        Text(picture.resolved(in: window).summary)
                            .font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                    }
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                }.frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain).accessibilityIdentifier("home.picture")
            .sheet(isPresented: $editingPicture) {
                PictureEditor(picture.resolved(in: window), window: window) { next, _ in picture = next }
            }
            Divider()
            Label("声音设置", systemImage: "speaker.wave.2").font(.headline)
            SoundControls(preference: $audio)
            Text("串流中切换和断开后的声音控制需要 Windows 被控端支持。")
                .font(.footnote).foregroundStyle(.secondary)
        }.panel()
    }

    private var utilities: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: guide) {
                HStack {
                    Label("操作指南", systemImage: "hand.tap")
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                }.contentShape(Rectangle()).frame(minHeight: 44)
            }.buttonStyle(.plain)
            if previous != nil || outcome != nil { Divider() }
            if let outcome { Text(outcome).font(.footnote).foregroundStyle(.secondary) }
            if let previous {
                DisclosureGroup(isExpanded: $expanded) {
                    StreamMetrics(timeline: previous)
                    if let report { CopyStreamReport { report } }
                    if let release {
                        let clean = release.isCleanlyReleased && release.callbackBridgeStatus.isVerifiedZero
                        Label(clean ? "播放器与回调已释放" : "资源释放未确认",
                              systemImage: clean ? "checkmark.circle" : "exclamationmark.triangle")
                            .font(.footnote)
                    }
                } label: {
                    Label("上次串流", systemImage: "waveform.path.ecg")
                }
            }
        }.panel(vertical: 8)
    }
}

private struct HostStatus: View {
    let value: AppleLANReachability?

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(dot).frame(width: 7, height: 7)
            Text(title)
        }
    }

    private var title: String {
        switch value {
        case .responded: return "已响应"
        case .noResponse: return "未响应"
        case .differentHost: return "身份变化"
        case .denied: return "无权限"
        case nil: return "已配对"
        }
    }

    private var dot: Color {
        switch value {
        case .responded: return .green
        case .denied, .differentHost: return .orange
        case .noResponse, nil: return .secondary
        }
    }
}

extension Color {
    static let flashAction = Color(red: 0.17, green: 0.39, blue: 0.81)
}

extension View {
    func panel(vertical: CGFloat = 18) -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.vertical, vertical)
            .background(Color(uiColor: .secondarySystemGroupedBackground),
                        in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }
}
