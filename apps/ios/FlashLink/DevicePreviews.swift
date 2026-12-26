// SPDX-License-Identifier: GPL-3.0-only

#if DEBUG
import FlashLinkApplePlayer
import SwiftUI

/// Render the real view hierarchy in Xcode without access to user devices,
/// Keychain or the network. The sample status values describe no live host.
@MainActor
private struct HomeFixture: View {
    @State private var selection: String?
    @State private var settings = AppleLANStreamSettings()
    @State private var guide = false
    @State private var connecting: AppleDiscoveredHost?
    @State private var wan = false
    let empty: Bool
    private let desktop = AppleDiscoveredHost(
        id: String(repeating: "1", count: 64), name: "书房电脑", address: "192.168.1.8", port: 47989
    )
    private let notebook = AppleDiscoveredHost(
        id: String(repeating: "2", count: 64), name: "工作笔记本", address: "192.168.1.23", port: 47989
    )

    var body: some View {
        ZStack {
            DeviceHome(
                hosts: empty ? [] : [desktop, notebook],
                statuses: [desktop.id: .responded, notebook.id: .noResponse],
                refreshing: false, loading: false, feedback: nil, previous: nil, release: nil, outcome: nil,
                selection: $selection, settings: $settings, add: { wan = false; connecting = desktop },
                connect: { wan = false; connecting = $0 },
                connectWAN: { wan = true; connecting = $0 },
                forget: { _ in }, refresh: {}, guide: { guide = true }
            ).disabled(connecting != nil)
            if let connecting {
                Color.black.opacity(0.35).ignoresSafeArea()
                JoinProgress(name: connecting.name, pairing: !wan, wan: wan, code: wan ? nil : "DEMO DEMO DEMO 0000",
                             cancelling: false, cancel: { self.connecting = nil })
            }
        }
        .sheet(isPresented: $guide) { OperationGuide() }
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
                Picker("查找方式", selection: .constant(false)) {
                    Text("附近电脑").tag(false)
                    Text("手动输入").tag(true)
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                NearbyComputers(
                    hosts: [desktop, notebook], saved: [AppleDiscoveredHost(
                        id: desktop.id, name: desktop.name, address: "192.168.1.6", port: desktop.port
                    )],
                    searching: false, retry: {}, cancel: {}, select: { _ in }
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
        }
    }
}
#endif
