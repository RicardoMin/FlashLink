// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

@MainActor
struct AddComputerView: View {
    let join: (AppleDiscoveredHost, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var address = ""
    @State private var result: AppleDiscoveredHost?
    @State private var known = false
    @State private var denied = false
    @State private var errorMessage: String?
    @State private var lookup: Task<Void, Never>?
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("例如 192.168.1.8", text: $address)
                        .keyboardType(.numbersAndPunctuation)
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .submitLabel(.search)
                        .focused($focused)
                        .onSubmit { find() }
                        .onChange(of: address) { _ in
                            reset()
                        }
                        .accessibilityLabel("局域网 IPv4 地址")
                    Button { lookup == nil ? find() : reset() } label: {
                        HStack {
                            Label(lookup == nil ? "查找电脑" : "取消查找", systemImage: "magnifyingglass")
                            Spacer()
                            if lookup != nil { ProgressView() }
                        }
                    }.disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("电脑的 IPv4 地址")
                } footer: {
                    Text("在 Windows 端打开 FlashLink，确认两台设备在同一局域网。查找和连接电脑需要本地网络权限。")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage).foregroundStyle(.secondary)
                        if denied, let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("打开系统设置") { openURL(url) }
                        }
                    }
                }
                if let result {
                    Section {
                        Label(result.name, systemImage: "desktopcomputer").font(.headline)
                        LabeledContent("地址", value: result.endpoint)
                        Button { join(result, !known) } label: {
                            Label(known ? "进入桌面" : "配对并连接", systemImage: known ? "play.fill" : "lock.open")
                        }
                    } footer: {
                        Text(known ? "连接时会核验电脑身份。" : "仅在确认码完全一致时，才在 Windows 上允许连接。")
                    }
                }
            }
            .navigationTitle("添加电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
            }
        }
        .onAppear { focused = true }
        .onDisappear { reset() }
        .onChange(of: scenePhase) { phase in
            if phase == .background { reset() }
        }
    }

    private func reset() {
        lookup?.cancel()
        lookup = nil
        result = nil
        denied = false
        errorMessage = nil
    }

    private func find() {
        guard lookup == nil else { return }
        focused = false
        reset()
        let ip = address
        lookup = Task {
            defer { if !Task.isCancelled { lookup = nil } }
            do {
                let selected = try await AppleLANDiscovery.lookup(address: ip)
                try Task.checkCancellation()
                let paired = try await Task.detached { try AppleLANConnector.isPaired(host: selected) }.value
                guard !Task.isCancelled else { return }
                known = paired
                result = selected
            } catch {
                guard !Task.isCancelled else { return }
                if case AppleLANDiscoveryError.denied = error { denied = true }
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct JoinProgress: View {
    let name: String
    let pairing: Bool
    let code: String?
    let cancelling: Bool
    let cancel: () -> Void

    var body: some View {
        ViewThatFits(in: .vertical) {
            content
            ScrollView { content }
        }
        .frame(maxWidth: 410)
        .padding(18)
        .accessibilityAddTraits(.isModal)
    }

    private var content: some View {
        VStack(spacing: 16) {
            Image("FlashLinkMark").resizable().scaledToFit().frame(width: 42, height: 42)
                .accessibilityHidden(true)
            Text(name).font(.title3.bold()).lineLimit(2).truncationMode(.middle)
            if let code {
                Text("请核对确认码").font(.headline)
                Text(code).font(.title3.monospaced().bold()).privacySensitive()
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                Text("确认两端的代码完全一致后，在电脑上选择「允许连接」。")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
            } else {
                ProgressView(cancelling ? "正在取消…" : pairing ? "正在请求配对…" : "正在验证电脑并启动桌面…")
                    .font(.subheadline)
            }
            Button("取消连接", action: cancel)
                .frame(minHeight: 44)
                .disabled(cancelling)
        }
        .padding(.top, 8)
        .panel()
    }
}

struct OperationGuide: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("直接触控") {
                    Label("轻点目标位置，长按打开右键菜单。", systemImage: "hand.tap")
                    Label("单指滑动优先使用 Windows 触摸，主机不支持时改用鼠标拖动。", systemImage: "hand.draw")
                }
                Section("触控板") {
                    Label("单指移动光标，轻点左键，双指轻点右键。", systemImage: "cursorarrow")
                    Label("长按后移动手指，或用三指一起滑动来拖动窗口。", systemImage: "hand.point.up.left")
                    Label("点浮动闪电调整指针速度，点回转箭头恢复到 1.0×。", systemImage: "slider.horizontal.3")
                }
                Section("画面和输入") {
                    Label("双指捏合缩放。双指滑动可以滚动，放大后改为平移画面。", systemImage: "arrow.up.left.and.arrow.down.right")
                    Label("轻点浮动闪电切换触控模式或复位视图。拖动闪电可调整位置。", systemImage: "bolt")
                    Label("连接鼠标或触控板后，可用指针移动、点击、右键、拖动和滚动。", systemImage: "computermouse")
                }
                Section("键盘和中文输入") {
                    Label("三指轻点可切换文字输入。也可点浮动闪电，选择「输入文字」，用本机输入法选字。", systemImage: "keyboard")
                    Text("外接键盘默认控制电脑。⌘ 对应 Win，⌥ 对应 Alt，Ctrl 对应 Ctrl。系统保留的快捷键可能由本机处理。")
                    Text("文字输入期间，外接键盘用于本机输入法。结束输入后恢复按键控制。可在串流控制中关闭外接键盘转发。")
                }
                Section("连接电脑") {
                    Text("下拉刷新只检查已配对的电脑。未响应时仍可直接连接，电脑地址变化后请点加号重新查找。")
                    Text("画质和电脑声音偏好用于下次连接。电脑上还有其他串流时，恢复桌面可能沿用原声音设置。")
                }
            }
            .navigationTitle("操作指南")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
