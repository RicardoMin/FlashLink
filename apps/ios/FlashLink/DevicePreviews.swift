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
                selection: $selection, settings: $settings, add: { connecting = desktop },
                connect: { connecting = $0 }, forget: { _ in }, refresh: {}, guide: { guide = true }
            ).disabled(connecting != nil)
            if let connecting {
                Color.black.opacity(0.35).ignoresSafeArea()
                JoinProgress(name: connecting.name, pairing: true, code: "DEMO DEMO DEMO 0000",
                             cancelling: false, cancel: { self.connecting = nil })
            }
        }
        .sheet(isPresented: $guide) { OperationGuide() }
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
        }
    }
}
#endif
