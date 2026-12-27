// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

extension AppleWANSettings.Mode {
    var title: String {
        switch self {
        case .direct: return "仅直连"
        case .auto: return "直连优先"
        case .relay: return "仅中继"
        }
    }
}

extension AppleWANSettings {
    var summary: String {
        "\(custom ? "自建信令" : "内置信令") · \(fixedEndpoint == nil ? mode.title : "指定 QUIC 直连")"
    }
}

struct WANSettingsRow: View {
    let detail: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "network").font(.title3).foregroundStyle(Color.flashAction)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("跨网设置").font(.body.weight(.medium))
                Text(detail).font(.footnote).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(.secondary)
                .accessibilityHidden(true)
        }
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }
}

/// The first pairing has no trusted host ID yet. Keep that draft in its
/// presenting sheet. Only an existing computer can be updated directly.
@MainActor
struct WANSettingsSheet: View {
    enum Source {
        case paired(AppleDiscoveredHost)
        case pairing(Binding<AppleWANSettings>)
    }

    let source: Source
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var original: AppleWANSettings?
    @State private var draft = AppleWANSettings()
    @State private var loadError: String?
    @State private var saveError: String?
    @State private var saving = false

    private var host: AppleDiscoveredHost? {
        if case .paired(let host) = source { return host }
        return nil
    }

    var body: some View {
        NavigationStack {
            Group {
                if original != nil {
                    Form {
                        scope
                        signaling
                        route
                        if host != nil {
                            directAddress
                            endpoint
                        }
                        if draft.mode != .direct || hasTURN { relay }
                    }
                    .disabled(saving)
                    .scrollDismissesKeyboard(.interactively)
                    .privacySensitive()
                    .opacity(scenePhase == .active ? 1 : 0)
                    .accessibilityHidden(scenePhase != .active)
                } else if let loadError {
                    VStack(spacing: 12) {
                        Label("无法读取跨网设置", systemImage: "lock.trianglebadge.exclamationmark")
                            .font(.headline)
                        Text(loadError).font(.subheadline).foregroundStyle(.secondary)
                    }.padding()
                } else {
                    ProgressView("正在读取跨网设置…")
                }
            }
            .navigationTitle("跨网设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button(host == nil ? "完成" : "保存", action: save)
                            .disabled(original == nil || scenePhase != .active)
                    }
                }
            }
            .alert("请检查跨网设置", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("好", role: .cancel) {}
            } message: { Text(saveError ?? "") }
        }
        .task { await load() }
        .interactiveDismissDisabled(saving || (original != nil && original != draft))
    }

    private var scope: some View {
        Section {
            Label(host?.name ?? "首次跨网配对", systemImage: "desktopcomputer")
                .font(.headline).lineLimit(2).truncationMode(.middle)
        } footer: {
            Text(host == nil
                 ? "授权成功后，设置将随这台电脑一起保存。"
                 : "仅对这台电脑的跨网连接生效。局域网连接不受影响。")
        }
    }

    private var signaling: some View {
        Section {
            choices("信令服务器", selection: $draft.custom) {
                Text("内置").tag(false)
                Text("自建").tag(true)
            }
            if draft.custom {
                TextField("粘贴自建信令配置（JSON）", text: $draft.profile, axis: .vertical)
                    .font(.footnote.monospaced()).lineLimit(3...6)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .accessibilityLabel("自建信令配置 JSON")
            }
            if !draft.profile.isEmpty {
                Button("清空自建配置", role: .destructive) {
                    draft.profile = ""
                    draft.custom = false
                }
            }
        } header: {
            Text("信令服务器")
        } footer: {
            if draft.custom {
                Text("只粘贴来自可信来源的完整配置。两端须使用同一服务器，连接失败时不会回退到内置信令。")
            } else {
                Text("两端需使用同一信令服务器。切换到内置后，未清空的自建配置会保留。")
            }
        }
    }

    private var directAddress: some View {
        Section {
            TextField("IP 或域名，可带端口", text: Binding(
                get: { draft.nativeAddress ?? "" },
                set: { draft.nativeAddress = $0.isEmpty ? nil : $0 }
            ))
            .keyboardType(.asciiCapable)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .disabled(draft.mode == .relay)
            .accessibilityLabel("电脑直连地址")
            if draft.nativeAddress != nil {
                Button("清除电脑直连地址") { draft.nativeAddress = nil }
            }
        } header: {
            Text("电脑直连地址（可选）")
        } footer: {
            Text(draft.mode == .relay
                 ? "仅中继模式下不使用此地址。"
                 : "已配置 GameStream 直连时填写，例如 pc.example.com:47989。跨网时先核对电脑和控制通道，不可达再尝试下方的 QUIC 方式。不要填写信令服务器地址。")
        }
    }

    private var endpoint: some View {
        Section {
            TextField("IP:端口（留空自动协商）", text: Binding(
                get: { draft.endpoint ?? "" },
                set: { draft.endpoint = $0.isEmpty ? nil : $0 }
            ))
            .keyboardType(.asciiCapable)
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .disabled(draft.mode == .relay)
            .accessibilityLabel("指定 QUIC 直连地址")
            if draft.endpoint != nil {
                Button("清除指定地址") { draft.endpoint = nil }
            }
        } header: {
            Text("指定 QUIC 直连地址（可选）")
        } footer: {
            Text(draft.mode == .relay
                 ? "仅中继模式下会保留指定地址，但不会使用。"
                 : "仅在电脑已配置固定 UDP 入口时填写，例如 192.0.2.1:443。地址和端口必须与电脑签名确认的值一致。填写后 QUIC 只尝试此地址，不再尝试打洞或中继。")
        }
    }

    private var route: some View {
        Section {
            choices("连接方式", selection: $draft.mode) {
                ForEach(AppleWANSettings.Mode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
        } header: {
            Text("连接方式")
        } footer: {
            switch draft.mode {
            case .direct:
                Text("只尝试直连，不使用个人中继。")
            case .auto where draft.fixedEndpoint != nil:
                Text("已指定 QUIC 地址，本次不会使用个人中继。")
            case .auto:
                Text(host == nil
                     ? "首次配对只尝试直连。配对成功后，直连不通时自动尝试个人中继。"
                     : "直连不通时自动尝试个人中继。")
            case .relay:
                Text("跨网配对和连接都只通过个人中继。")
            }
        }
    }

    @ViewBuilder
    private func choices<Value: Hashable, Content: View>(
        _ title: String, selection: Binding<Value>, @ViewBuilder content: () -> Content
    ) -> some View {
        let picker = Picker(title, selection: selection, content: content).labelsHidden()
        if typeSize >= .xxLarge {
            picker.pickerStyle(.inline)
        } else {
            picker.pickerStyle(.segmented)
        }
    }

    private var hasTURN: Bool {
        !draft.address.isEmpty || !draft.username.isEmpty || !draft.password.isEmpty
    }

    private var relay: some View {
        Section {
            if draft.mode != .direct {
                TextField("turn.example.org:3478", text: $draft.address)
                    .accessibilityLabel("TURN 服务器地址和端口")
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                TextField("用户名", text: $draft.username)
                    .autocorrectionDisabled().textInputAutocapitalization(.never)
                SecureField("密码", text: $draft.password)
                    .textInputAutocapitalization(.never)
            }
            if hasTURN {
                Button("清空中继信息", role: .destructive) {
                    draft.address = ""
                    draft.username = ""
                    draft.password = ""
                    draft.mode = .direct
                }
            }
        } header: {
            Text("个人 TURN 中继")
        } footer: {
            Text(draft.mode == .direct
                 ? "中继已停用，未清空的中继信息会保留。"
                 : "使用 TURN/UDP，默认端口 3478。凭据保存在本机钥匙串中。中继可能消耗额外的服务器流量。")
        }
    }

    private func load() async {
        guard original == nil else { return }
        do {
            let value: AppleWANSettings
            switch source {
            case .paired(let host):
                value = try await Task.detached { try AppleWANSettings.load(host: host) }.value
            case .pairing(let binding):
                value = binding.wrappedValue
            }
            guard !Task.isCancelled else { return }
            original = value
            draft = value
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func save() {
        guard original != nil, scenePhase == .active, !saving else { return }
        let value = draft
        saving = true
        Task {
            defer { saving = false }
            do {
                switch source {
                case .paired(let host):
                    try await Task.detached { try value.save(host: host) }.value
                case .pairing(let binding):
                    try await Task.detached { try value.validate() }.value
                    binding.wrappedValue = value
                }
                dismiss()
            } catch {
                saveError = error.localizedDescription
            }
        }
    }
}
