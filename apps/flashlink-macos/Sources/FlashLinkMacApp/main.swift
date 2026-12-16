import FlashLinkMacCore
import SwiftUI

@main
struct FlashLinkMacApp: App {
    var body: some Scene {
        Window("FlashLink", id: "devices") {
            DeviceBrowserView()
                .frame(minWidth: 620, minHeight: 480)
        }
        .windowStyle(.titleBar)
    }
}

@MainActor
final class DeviceBrowserModel: ObservableObject {
    @Published private(set) var nearby: [DiscoveredHost] = []
    @Published private(set) var saved: [DiscoveredHost] = []
    @Published private(set) var isScanning = false
    @Published var message: String?
    @Published var addressInput = ""
    @Published private(set) var isBusy = false
    @Published private(set) var confirmationCode: String?

    private let defaults = UserDefaults.standard
    private let storageKey = "flashlink.macos.lanHosts.v1"

    init() {
        if let data = defaults.data(forKey: storageKey),
           let hosts = try? JSONDecoder().decode([DiscoveredHost].self, from: data) {
            saved = hosts
        }
    }

    func scan() {
        guard !isScanning, !isBusy else { return }
        isScanning = true
        message = nil
        Task {
            do {
                let hosts = try await Task.detached(priority: .userInitiated) { try LanDiscovery.scan() }.value
                self.nearby = hosts
                for host in hosts where self.saved.contains(where: { $0.id == host.id }) { self.upsert(host) }
                if hosts.isEmpty && !self.isBusy { self.message = "没有发现电脑。请确认两台设备在同一局域网且 Windows 主机已就绪。" }
            } catch {
                if !self.isBusy { self.message = error.localizedDescription }
            }
            self.isScanning = false
        }
    }

    func addManualAddress() {
        guard !isBusy else { return }
        do {
            let address = try HostAddress.parse(addressInput)
            guard !saved.contains(where: { $0.address == address.host }) else {
                addressInput = ""
                message = "这台电脑已在列表中。"
                return
            }
            Task {
                do {
                    let found = try await Task.detached(priority: .userInitiated) {
                        try LanDiscovery.probe(address: address.host)
                    }.value
                    if let found {
                        self.upsert(found)
                        self.addressInput = ""
                        if !self.isBusy { self.message = nil }
                    } else if !self.isBusy {
                        self.message = "该地址没有响应 FlashLink 局域网发现。检查 IP 和主机状态后重试。"
                    }
                } catch {
                    if !self.isBusy { self.message = error.localizedDescription }
                }
            }
        } catch {
            message = error.localizedDescription
        }
    }

    func connect(_ host: DiscoveredHost) {
        guard !isBusy else { return }
        upsert(host)
        isBusy = true
        message = "正在连接 \(host.name)…"
        Task {
            defer {
                isBusy = false
                confirmationCode = nil
            }
            do {
                let player = try MoonlightRuntime()
                var status = try await player.stream(host: host)
                if status == MoonlightRuntime.needsPairing {
                    let attempt = try FlashLinkPairingAttempt.make(deviceName: Host.current().localizedName ?? "Mac")
                    try await FlashLinkConsentClient.request(host: host, attempt: attempt)
                    confirmationCode = attempt.confirmationCode(hostFingerprint: host.id)
                    message = "请在 Windows 上核对验证码并批准配对。"
                    try await player.pair(host: host, attempt: attempt)
                    confirmationCode = nil
                    message = "正在打开 Windows 桌面…"
                    status = try await player.stream(host: host)
                }
                guard status == 0 else { throw MoonlightRuntimeError.streamingFailed(status) }
                message = "播放器已关闭。"
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private func upsert(_ host: DiscoveredHost) {
        if let index = saved.firstIndex(where: { $0.id == host.id }) {
            saved[index] = host
        } else {
            saved.insert(host, at: 0)
        }
        if let data = try? JSONEncoder().encode(saved) { defaults.set(data, forKey: storageKey) }
    }
}

struct DeviceBrowserView: View {
    @StateObject private var model = DeviceBrowserModel()

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) {
                    savedSection
                    nearbySection
                    manualSection
                }
                .padding(24)
            }
            if let message = model.message {
                VStack(alignment: .leading, spacing: 6) {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                    if let code = model.confirmationCode {
                        Text(code).font(.headline.monospaced()).textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 24).padding(.bottom, 18)
            }
        }
        .onAppear { model.scan() }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: "link.circle.fill").font(.system(size: 30)).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 3) {
                Text("FlashLink").font(.title2.weight(.semibold))
                Text("Mac 控制端 · 局域网串流").font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            Button { model.scan() } label: {
                Label(model.isScanning ? "搜索中…" : "搜索电脑", systemImage: "arrow.clockwise")
            }.disabled(model.isScanning || model.isBusy)
        }
        .padding(22)
    }

    private var savedSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("我的电脑", subtitle: "点击连接启动 Windows 桌面串流")
            if model.saved.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "desktopcomputer").font(.largeTitle).foregroundStyle(.secondary)
                    Text("还没有保存的电脑").font(.headline)
                    Text("搜索附近设备，或手动输入 Windows 主机的 IPv4 地址。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity).frame(height: 130)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ForEach(model.saved) { host in
                    DeviceRow(host: host, actionTitle: "连接", disabled: model.isBusy) { model.connect(host) }
                }
            }
        }
    }

    private var nearbySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("附近的电脑", subtitle: "通过 FlashLink UDP 发现；首次连接需要在 Windows 上批准配对")
            if model.nearby.isEmpty {
                Label(model.isScanning ? "正在搜索局域网…" : "暂未发现设备", systemImage: model.isScanning ? "dot.radiowaves.left.and.right" : "wifi.slash")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(18)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            } else {
                ForEach(model.nearby) { host in
                    DeviceRow(host: host, actionTitle: "连接", disabled: model.isBusy) { model.connect(host) }
                }
            }
        }
    }

    private var manualSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("手动添加", subtitle: "输入同一局域网内 Windows 主机的 IPv4 地址")
            HStack {
                TextField("例如 192.168.1.20", text: $model.addressInput)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { model.addManualAddress() }
                Button("验证并添加") { model.addManualAddress() }
                    .disabled(model.isBusy || model.addressInput.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
    }

    private func sectionTitle(_ title: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.headline)
            Text(subtitle).font(.caption).foregroundStyle(.secondary)
        }
    }
}

private struct DeviceRow: View {
    let host: DiscoveredHost
    let actionTitle: String
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").font(.title3).foregroundStyle(Color.accentColor)
                .frame(width: 40, height: 40).background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(host.name).font(.body.weight(.medium))
                Text("\(host.address):\(host.port)").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Spacer()
            Button(actionTitle, action: action).buttonStyle(.bordered).disabled(disabled)
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary))
    }
}
