// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

enum AddMethod: String, CaseIterable, Identifiable {
    case nearby = "附近电脑"
    case manual = "手动输入"
    case pairCode = "跨网配对"

    var id: Self { self }
}

@MainActor
struct AddComputerView: View {
    let saved: [AppleDiscoveredHost]
    let join: (AppleDiscoveredHost, Bool) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase
    @State private var method: AddMethod
    @State private var pairCode = ""
    @State private var network = AppleWANSettings()
    @State private var confirmationCode: String?
    @State private var pairTask: Task<Void, Never>?
    @State private var pairingID: UUID?
    @State private var cancelling = false
    @State private var address = ""
    @State private var nearby: [AppleDiscoveredHost]?
    @State private var result: AppleDiscoveredHost?
    @State private var known = false
    @State private var denied = false
    @State private var offerManualLAN = false
    @State private var errorMessage: String?
    @State private var lookup: Task<Void, Never>?
    @State private var resumeSearch = false
    @FocusState private var focused: Bool

    init(saved: [AppleDiscoveredHost], initial: AddMethod, join: @escaping (AppleDiscoveredHost, Bool) -> Void) {
        self.saved = saved
        self.join = join
        _method = State(initialValue: initial)
    }

    var body: some View {
        ScrollViewReader { proxy in
            content.onChange(of: errorMessage) { message in
                guard message != nil else { return }
                DispatchQueue.main.async {
                    if errorMessage == message { proxy.scrollTo("connection.feedback", anchor: .top) }
                }
            }
        }
    }

    private var content: some View {
        NavigationStack {
            Form {
                Picker("查找方式", selection: $method) {
                    ForEach(AddMethod.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)

                if let errorMessage {
                    Section {
                        VStack(alignment: .leading, spacing: 6) {
                            Label(method == .pairCode ? "未能跨网配对" : "未能查找电脑",
                                  systemImage: "exclamationmark.triangle")
                                .font(.headline)
                            Text(errorMessage).font(.subheadline)
                        }
                        .id("connection.feedback")
                        if offerManualLAN {
                            Button("在同一局域网内输入 IP 连接") { method = .manual }
                        }
                        if denied, let url = URL(string: UIApplication.openSettingsURLString) {
                            Button("打开系统设置") { openURL(url) }
                        }
                    }
                }
                if method == .manual { manualSearch }
                if method == .pairCode {
                    WANPairCodeSection(
                        code: $pairCode, network: $network, active: scenePhase == .active, submit: startPairing
                    )
                    .onChange(of: network) { _ in errorMessage = nil; offerManualLAN = false }
                    .onChange(of: pairCode) { code in
                        if !code.isEmpty { errorMessage = nil; offerManualLAN = false }
                    }
                }
                if let result {
                    confirmation(result)
                } else if method == .nearby {
                    NearbyComputers(
                        hosts: nearby, saved: saved, searching: lookup != nil,
                        retry: searchNearby, cancel: reset, manual: { method = .manual }, select: select
                    )
                }
            }
            .disabled(pairTask != nil)
            .accessibilityHidden(pairTask != nil)
            .navigationTitle("添加电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if pairTask == nil {
                        Button("取消") { reset(); dismiss() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(pairTask != nil)
        .overlay {
            if pairTask != nil {
                ZStack {
                    Color.black.opacity(0.35).ignoresSafeArea()
                    JoinProgress(
                        name: "跨网配对", pairing: true, wan: true,
                        code: scenePhase == .active && !cancelling ? confirmationCode : nil,
                        cancelling: cancelling, cancel: cancelPairing
                    )
                }
            }
        }
        .onAppear {
            if method == .nearby && nearby == nil && lookup == nil { searchNearby() }
        }
        .onDisappear {
            cancelPairing()
            reset()
        }
        .onChange(of: method) { next in
            reset()
            focused = next == .manual
            if next == .nearby { searchNearby() }
        }
        .onChange(of: scenePhase) { phase in
            // A permission prompt may make the scene inactive without backgrounding it.
            if phase == .background {
                reset()
                cancelPairing()
                resumeSearch = method == .nearby
            } else if phase == .active && resumeSearch {
                resumeSearch = false
                searchNearby()
            }
        }
    }

    private var manualSearch: some View {
        Section {
            TextField("例如 192.168.1.8", text: $address)
                .keyboardType(.numbersAndPunctuation)
                .autocorrectionDisabled().textInputAutocapitalization(.never)
                .submitLabel(.search)
                .focused($focused)
                .onSubmit { find() }
                .onChange(of: address) { _ in reset() }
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
            Text("在 Windows 端开启「允许其他设备连接本机」。运行 ipconfig，填写当前 Wi-Fi 或以太网的 IPv4 地址。请允许 FlashLink 访问本地网络。")
        }
    }

    private func confirmation(_ host: AppleDiscoveredHost) -> some View {
        Section {
            Label(host.name, systemImage: "desktopcomputer").font(.headline)
            LabeledContent("地址", value: host.endpoint)
            if known, let previous = saved.first(where: { $0.id == host.id }), previous.address != host.address {
                if previous.isWANOnly {
                    Label("已通过跨网配对", systemImage: "globe")
                } else {
                    LabeledContent("上次地址", value: previous.address)
                }
                Text("核验电脑身份并显示桌面后，才会保存新地址。").font(.footnote).foregroundStyle(.secondary)
            } else if !known && saved.contains(where: { $0.address == host.address && $0.id != host.id }) {
                Label("此地址曾用于另一台电脑，请核对电脑身份和确认码。", systemImage: "exclamationmark.triangle")
                    .font(.subheadline)
            }
            Button { join(host, !known) } label: {
                Label(known ? "进入桌面" : "配对并连接", systemImage: known ? "play.fill" : "lock.open")
            }
            if method == .nearby {
                Button("返回附近电脑") { result = nil }
            }
        } footer: {
            Text(known ? "连接时会核验电脑身份。" : "仅在确认码完全一致时，才在 Windows 上允许连接。")
        }
    }

    private func startPairing() {
        guard method == .pairCode, scenePhase == .active, pairTask == nil,
              let code = AppleRustClientCore.normalizePairCode(pairCode) else { return }
        reset()
        cancelling = false
        let id = UUID()
        pairingID = id
        pairTask = Task {
            defer {
                pairingID = nil
                confirmationCode = nil
                pairTask = nil
                cancelling = false
            }
            do {
                let host = try await AppleLANConnector.pairWAN(code: code, settings: network) { confirmation in
                    DispatchQueue.main.async {
                        guard pairingID == id, !cancelling else { return }
                        confirmationCode = confirmation
                    }
                }
                try Task.checkCancellation()
                guard scenePhase == .active else { dismiss(); return }
                join(host, false)
            } catch is CancellationError {
                dismiss()
            } catch {
                if Task.isCancelled { dismiss() }
                else { report(error) }
            }
        }
    }

    private func cancelPairing() {
        guard let pairTask else { return }
        cancelling = true
        confirmationCode = nil
        pairTask.cancel()
    }

    private func reset() {
        pairCode = ""
        lookup?.cancel()
        lookup = nil
        result = nil
        nearby = nil
        denied = false
        offerManualLAN = false
        errorMessage = nil
    }

    private func searchNearby() {
        guard method == .nearby, scenePhase != .background, lookup == nil else { return }
        reset()
        lookup = Task {
            defer { if !Task.isCancelled { lookup = nil } }
            do {
                let hosts = try await AppleLANDiscovery.nearby()
                try Task.checkCancellation()
                nearby = hosts
            } catch { report(error) }
        }
    }

    private func find() {
        guard method == .manual, lookup == nil else { return }
        focused = false
        reset()
        let ip = address
        lookup = Task {
            defer { if !Task.isCancelled { lookup = nil } }
            do {
                let selected = try await AppleLANDiscovery.lookup(address: ip)
                try await inspect(selected)
            } catch { report(error) }
        }
    }

    private func select(_ host: AppleDiscoveredHost) {
        guard method == .nearby, lookup == nil else { return }
        errorMessage = nil
        lookup = Task {
            defer { if !Task.isCancelled { lookup = nil } }
            do { try await inspect(host) } catch { report(error) }
        }
    }

    private func inspect(_ selected: AppleDiscoveredHost) async throws {
        // The nearby list only compares public card metadata. Read the actual
        // pairing for a single user-selected host before offering an action.
        try Task.checkCancellation()
        let paired = try await Task.detached { try AppleLANConnector.isPaired(host: selected) }.value
        try Task.checkCancellation()
        known = paired
        result = selected
    }

    private func report(_ error: Error) {
        guard !Task.isCancelled else { return }
        if case AppleLANDiscoveryError.denied = error { denied = true }
        offerManualLAN = (method == .pairCode && AppleLANConnector.suggestsManualLAN(after: error))
            || (method == .nearby && !denied && (error as? AppleLANDiscoveryError) == .unavailable)
        errorMessage = error.localizedDescription
    }
}

struct WANPairCodeSection: View {
    @Binding var code: String
    @Binding var network: AppleWANSettings
    let active: Bool
    let submit: () -> Void
    @State private var editing = false

    private var valid: Bool {
        AppleRustClientCore.normalizePairCode(code) != nil
    }

    var body: some View {
        Section {
            Label("在 Windows 上生成配对码", systemImage: "desktopcomputer")
                .font(.headline)
            Text("请使用支持 QUIC 的 Windows 端（1.4.0 起）。打开「本机被控」，允许其他设备连接本机，点「生成配对码」。两端需使用同一信令服务。")
                .font(.subheadline).foregroundStyle(.secondary)
            Button { editing = true } label: {
                WANSettingsRow(detail: network.summary)
            }
            .buttonStyle(.plain)
            .sheet(isPresented: $editing) {
                WANSettingsSheet(source: .pairing($network))
            }
            if network.mode == .auto {
                Text("配对时只尝试直连。若直连不通，请在「跨网设置」选择「仅中继」，然后生成新码。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        Section {
            TextField("XXXX-XXXX", text: $code)
                .font(.title2.monospaced().weight(.semibold))
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .submitLabel(.go)
                .onSubmit(submit)
                .onChange(of: code) { raw in
                    if raw.utf8.count > 64 { code = "" }
                }
                .privacySensitive()
                .opacity(active ? 1 : 0)
                .accessibilityHidden(!active)
                .accessibilityLabel("8 位跨网配对码")
            if active && !valid && code.filter({ !$0.isWhitespace && $0 != "-" }).count >= 8 {
                Label("请核对 8 位配对码，不含 0、1、I 或 O。", systemImage: "exclamationmark.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button(action: submit) {
                Label("配对并连接", systemImage: "globe")
                    .frame(maxWidth: .infinity, minHeight: 36)
            }
            .disabled(!active || !valid)
        } header: {
            Text("8 位一次性配对码")
        } footer: {
            Text("可以直接粘贴，字母不分大小写。配对时请核对两端的确认码。跨网连接可能消耗蜂窝数据。")
        }
    }
}

struct NearbyComputers: View {
    let hosts: [AppleDiscoveredHost]?
    let saved: [AppleDiscoveredHost]
    let searching: Bool
    let retry: () -> Void
    let cancel: () -> Void
    let manual: () -> Void
    let select: (AppleDiscoveredHost) -> Void

    var body: some View {
        Section {
            if let hosts {
                if hosts.isEmpty {
                    Label("暂未找到电脑", systemImage: "desktopcomputer")
                        .foregroundStyle(.secondary)
                    Text("Windows 1.3.0 不会出现在此列表中。同一局域网内，请手动输入电脑的 IPv4 地址。")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button(action: manual) {
                        Label("输入电脑 IP 地址", systemImage: "network")
                    }
                }
                ForEach(hosts, id: \.id) { host in
                    Button { select(host) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "desktopcomputer").font(.title2)
                                .frame(width: 42, height: 42)
                                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(host.name).font(.headline).foregroundStyle(.primary)
                                    .lineLimit(2).truncationMode(.middle)
                                Text(host.address).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                                if let paired = saved.first(where: { $0.id == host.id }) {
                                    Text(paired.isWANOnly ? "已配对 · 可添加局域网地址" : paired.address == host.address ? "已配对" : "已配对 · 地址已变化")
                                        .font(.footnote)
                                }
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .disabled(searching)
                }
            }
            if searching {
                HStack {
                    ProgressView()
                    Text(hosts == nil ? "正在查找附近电脑…" : "正在检查配对…").foregroundStyle(.secondary)
                    Spacer()
                    Button("停止", action: cancel).buttonStyle(.borderless)
                }
            } else {
                Button(action: retry) {
                    Label("重新查找", systemImage: "arrow.clockwise")
                }
            }
        } header: {
            Text(hosts.map { "找到 \($0.count) 台电脑" } ?? "局域网")
        } footer: {
            Text("请开启 Windows 端的「允许其他设备连接本机」，并在可信的专用网络中查找。")
        }
    }
}

struct JoinProgress: View {
    let name: String
    let pairing: Bool
    let wan: Bool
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
            } else if wan {
                ProgressView(cancelling ? "正在取消…" : pairing ? "正在建立配对通道…" : "正在跨网连接…")
                    .font(.headline)
                Text("请让电脑保持唤醒，并确认两端使用同一信令服务器。")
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
                    Label("从控制中心打开「操作设置」调整指针速度，点回转箭头恢复到 1.0×。", systemImage: "slider.horizontal.3")
                }
                Section("画面和输入") {
                    Label("双指捏合缩放。双指滑动可以滚动，放大后改为平移画面。", systemImage: "arrow.up.left.and.arrow.down.right")
                    Label("拖动悬浮球可以调整位置。轻点打开控制中心，切换触控模式或复位视图。", systemImage: "bolt")
                    Text("在「操作设置」里可调整悬浮球闲置时的不透明度和直接触控时的电脑光标。触控板模式会请求显示光标。")
                    Label("外接鼠标和触控板默认按指针位置操作。在「操作设置」中可改为相对移动、调整速度或反转滚动方向。", systemImage: "computermouse")
                    if UIDevice.current.userInterfaceIdiom == .pad {
                        Text("全屏使用鼠标时，先开启「相对移动」，再开启「本次串流锁定鼠标指针」。关闭面板后看顶部提示，点按即可解锁。未获准时仍可在窗口内移动。")
                        Text("指针未锁定时，外接触控板双指捏合可缩放，放大后双指滑动可平移。关闭「触控板缩放与平移」后，双指滑动只滚动电脑内容。")
                    }
                }
                Section("画面和声音") {
                    Label("在「画面设置」中分别调整分辨率、帧率和目标码率。使用 ProMotion 屏幕时，选择 120 FPS 即可请求高刷新率。", systemImage: "slider.horizontal.3")
                    Label("自动编码优先使用 HEVC 硬解。如果画面异常，可以选择「H.264 兼容」后重新连接。", systemImage: "film")
                    Text("开启「自动调节码率」后，画质档位或自定义码率就是上限。网络拥堵时会降低码率，恢复后逐步回升。")
                    Text("开启防窥后，可以选择电脑支持的尺寸，同步串流与虚拟屏。只有你一人观看时才能修改虚拟屏。")
                    Label("在「声音」选择仅本机、仅电脑或两端同时播放。电脑确认后才会切换并保存。兼容模式下，切换播放位置需要重新连接。", systemImage: "speaker.wave.2")
                    Text("断开后可让电脑保持静音或跟随本机的系统媒体音量。本机串流音量和静音只影响当前播放器。")
                    Text("在「操作设置」开启顶部状态可查看帧率、网络往返与客户端视频延迟。「串流诊断」还可查看分段耗时和复制摘要。退出后可在「连接诊断」里查看或清除记录。")
                }
                Section("窗口与本机外接显示器") {
                    Label("在支持多窗口的 iPad 上，可以从设备页新建窗口，或按 ⌘N。一次只能连接一台电脑，在其他窗口点「返回串流窗口」继续操作。", systemImage: "rectangle.on.rectangle")
                    Text("调整窗口或移到扩展桌面后，点「画面设置」→「适配当前窗口」。只改变本次串流的分辨率。")
                    Label("如果系统提供独立视频输出，在「显示与防窥」开启「仅输出远程画面」。外屏会显示完整桌面。点「停止外接输出」即可清屏，系统镜像需另行关闭。", systemImage: "display")
                }
                Section("显示器与防窥") {
                    Label("在控制中心选择「显示与防窥」。轻点其他显示器，等对勾移动后再操作。", systemImage: "display.2")
                    Text("在 Windows 端准备好防窥组件后即可开启。请等到「已开启」再处理敏感内容。防窥期间不能切换实体显示器。")
                    Text("退出时可请求锁定电脑，或选择恢复实体屏。只有最后一位观看者离开时才生效。")
                }
                Section("键盘和中文输入") {
                    Label("打开「虚拟键盘」发送电脑按键。可以同时按住多个键，也可以先点 Ctrl 再点 C。双击修饰键锁定，再点解除。", systemImage: "keyboard")
                    Text("拖动键盘顶部横条调整位置。Fn 可切换到导航键。常用按键可从「组合键」固定到画面。")
                    Text("点「组合键」→「添加组合键」，可手动选择，或用本机外接键盘、电脑键盘录制一个组合键。在电脑端录制时需先获得允许。核对预览后点「使用此组合键」，再点「保存」。")
                    Text("三指轻点可切换文字输入。也可以点「输入文字」或虚拟键盘上的「文字」，用本机输入法选字。")
                    Text("外接键盘默认控制电脑。⌘ 对应 Win，⌥ 对应 Alt，Ctrl 对应 Ctrl。系统保留的快捷键可能由本机处理。")
                    Text("「优先透传组合键」让当前串流优先接收常用编辑键、修饰键加方向键和 ⌥Tab。习惯用 ⌘C、⌘V 时，可开启「交换 ⌘ 和 Control」。")
                    Text("控制电脑时按 Control + Shift + 句点打开或关闭控制中心。需要把这组按键发送到电脑时，可在「操作设置」关闭此快捷键。")
                    Text("文字输入期间，外接键盘用于本机输入法。结束输入后恢复按键控制。可在「操作设置」中关闭外接键盘转发。")
                }
                Section("虚拟操控") {
                    Label("用 WASD 或方向键轮盘控制移动，也可以选择手柄布局。点「调整位置」拖动按键组，点「完成调整」继续操作。", systemImage: "gamecontroller")
                    Text("屏幕手柄和一只外接扩展型手柄共用玩家 1。需要 Windows 端开启手柄转发并安装虚拟手柄驱动。")
                }
                Section("连接电脑") {
                    Text("点加号自动查找附近电脑。Windows 端需支持 Bonjour 并使用专用网络。Windows 1.3.0 请选「手动输入」填写电脑的局域网 IPv4 地址。")
                    Text("下拉刷新只检查已配对的电脑。未响应时仍可直接连接。地址变化后点加号，选择标有「地址已变化」的电脑。")
                    Label("「智能连接」先尝试局域网。旧地址不可达时会短暂查找同一台电脑，再尝试跨网，可能使用蜂窝数据。只想用局域网时，点「手动连接」→「仅局域网连接」。", systemImage: "network")
                    Label("不在同一网络时，点加号选择「跨网配对」，输入 Windows 端生成的 8 位配对码。已配对的电脑可选择「跨网连接」。", systemImage: "globe")
                    Text("只有跨网配对的电脑，可以在同一局域网内通过「附近电脑」添加本地地址。")
                    Text("电脑提供的封面会缓存在本机。低电量模式或开启「减弱动态效果」时只显示静态封面。忘记配对会同时清除封面和诊断记录。")
                }
                Section("跨网设置") {
                    Text("Windows 和信令服务都需支持 QUIC。Windows 1.3.0 请先升级。若提示信令服务版本过旧，请联系服务维护者。")
                    Text("两端可使用不同时区。若提示信令拒绝请求（401），请检查自动日期与时间和信令配置。")
                    Text("电脑需允许其他设备连接本机。两端默认使用内置信令，如果电脑使用自建信令，请在配对前或设备卡下方打开「跨网设置」，粘贴相同的配置。")
                    Text("默认仅直连。已有个人 TURN 服务器时，可选「直连优先」或「仅中继」。首次配对无法直连时，请选择「仅中继」并重新生成配对码。")
                    Text("通常可以把两个直连地址留空。已配置 GameStream 直连时填写电脑地址。指定 QUIC 地址后，只会用该地址协商 QUIC，不再尝试打洞或中继。")
                    Text("这些设置只影响跨网连接。串流可能消耗大量蜂窝数据，建议选择「流畅」。")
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
