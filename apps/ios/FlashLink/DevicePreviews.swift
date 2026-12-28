// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import FlashLinkApplePlayer
import SwiftUI

/// Render the real view hierarchy in Xcode without access to user devices,
/// Keychain or the network. The sample status values describe no live host.
@MainActor
private struct HomeFixture: View {
    @State private var selection: String?
    @State private var picture = AppleVideoPreferences(stored: nil, legacy: nil)
    @State private var audio = AppleAudioPreference()
    @State private var guide = false
    @State private var connecting: AppleDiscoveredHost?
    @State private var wan = false
    @State private var configuring = false
    @State private var network = AppleWANSettings()
    let empty: Bool
    var remoteOnly = false
    private let desktop = AppleDiscoveredHost(
        id: String(repeating: "1", count: 64), name: "书房电脑", address: "192.168.1.8", port: 47989
    )
    private let notebook = AppleDiscoveredHost(
        id: String(repeating: "2", count: 64), name: "工作笔记本", address: "192.168.1.23", port: 47989
    )

    var body: some View {
        ZStack {
            DeviceHome(
                hosts: empty ? [] : remoteOnly ? [
                    AppleDiscoveredHost(id: desktop.id, name: desktop.name, address: "", port: desktop.port)
                ] : [desktop, notebook],
                statuses: remoteOnly ? [:] : [desktop.id: .responded, notebook.id: .noResponse],
                refreshing: false, loading: false, feedback: nil, previous: nil, report: nil, release: nil, outcome: nil,
                selection: $selection, picture: $picture, window: .init(width: 2048, height: 1536),
                audio: $audio, covers: nil, coverRevision: 0, showingDevices: false,
                add: { wan = false; connecting = desktop },
                addWAN: { wan = true; connecting = desktop },
                connect: { wan = false; connecting = $0 },
                connectLAN: { wan = false; connecting = $0 },
                connectWAN: { wan = true; connecting = $0 },
                configureWAN: { _ in configuring = true },
                diagnostics: { _ in }, forget: { _ in }, refresh: {}, guide: { guide = true }
            ).disabled(connecting != nil)
            if let connecting {
                Color.black.opacity(0.35).ignoresSafeArea()
                JoinProgress(name: connecting.name, pairing: !wan, wan: wan, code: wan ? nil : "DEMO DEMO DEMO 0000",
                             cancelling: false, cancel: { self.connecting = nil })
            }
        }
        .sheet(isPresented: $guide) { OperationGuide() }
        .sheet(isPresented: $configuring) { WANSettingsSheet(source: .pairing($network)) }
    }
}

private struct NearbyFixture: View {
    private let desktop = AppleDiscoveredHost(
        id: String(repeating: "1", count: 64), name: "书房电脑", address: "192.168.1.8", port: 47989
    )
    private let notebook = AppleDiscoveredHost(
        id: String(repeating: "2", count: 64), name: "工作笔记本", address: "192.168.1.23", port: 47989
    )

    var body: some View {
        NavigationStack {
            Form {
                Picker("查找方式", selection: .constant(AddMethod.nearby)) {
                    ForEach(AddMethod.allCases) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                NearbyComputers(
                    hosts: [desktop, notebook], saved: [AppleDiscoveredHost(
                        id: desktop.id, name: desktop.name, address: "192.168.1.6", port: desktop.port
                    )],
                    searching: false, retry: {}, cancel: {}, manual: {}, select: { _ in }
                )
            }
            .navigationTitle("添加电脑")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") {} } }
        }
    }
}

struct DevicePreviews: PreviewProvider {
    static var previews: some View {
        Group {
            HomeFixture(empty: false)
                .previewLayout(.fixed(width: 390, height: 844))
                .previewDisplayName("iPhone · 已配对")
            HomeFixture(empty: false)
                .previewLayout(.fixed(width: 1194, height: 834))
                .previewDisplayName("iPad · 双栏")
            HomeFixture(empty: false)
                .preferredColorScheme(.dark)
                .previewLayout(.fixed(width: 600, height: 820))
                .previewDisplayName("iPad · 窄窗")
            HomeFixture(empty: true)
                .previewLayout(.fixed(width: 375, height: 740))
                .previewDisplayName("首次连接")
            NearbyFixture()
                .previewLayout(.fixed(width: 390, height: 740))
                .previewDisplayName("附近电脑")
            NavigationStack {
                Form {
                    Picker("查找方式", selection: .constant(AddMethod.pairCode)) {
                        ForEach(AddMethod.allCases) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                    WANPairCodeSection(code: .constant("ABCD-EFGH"), network: .constant(.init()),
                                       active: true, submit: {})
                }
                .navigationTitle("添加电脑").navigationBarTitleDisplayMode(.inline)
            }
            .previewLayout(.fixed(width: 390, height: 740))
            .previewDisplayName("跨网配对")
            HomeFixture(empty: false, remoteOnly: true)
                .previewLayout(.fixed(width: 1194, height: 834))
                .previewDisplayName("iPad · 仅跨网")
            JoinProgress(name: "跨网配对", pairing: true, wan: true, code: "DEMO DEMO DEMO 0000",
                         cancelling: false, cancel: {})
                .previewDisplayName("跨网确认码")
        }
    }
}

struct WANSettingsPreviews: PreviewProvider {
    static var previews: some View {
        Group {
            WANSettingsSheet(source: .pairing(.constant(sample)))
                .previewLayout(.fixed(width: 540, height: 840))
                .previewDisplayName("iPad · 直连优先")
            WANSettingsSheet(source: .pairing(.constant(.init())))
                .preferredColorScheme(.dark)
                .previewLayout(.fixed(width: 320, height: 640))
                .previewDisplayName("iPhone · 内置信令")
        }
    }

    private static var sample: AppleWANSettings {
        var value = AppleWANSettings()
        value.mode = .auto
        value.address = "turn.example.org:3478"
        value.username = "demo"
        return value
    }
}
#endif
