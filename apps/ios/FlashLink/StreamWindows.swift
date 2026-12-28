// SPDX-License-Identifier: GPL-3.0-only

import Combine
import FlashLinkApplePlayer
import SwiftUI
import UIKit

/// SwiftUI may unmount the device page while presenting the stream. Keep the
/// scene identity until UIKit disconnects it, independent of view visibility.
@MainActor
final class StreamWindow: ObservableObject {
    weak var scene: UIWindowScene?
}

struct StreamWindowReader: UIViewRepresentable {
    let owner: StreamWindow

    final class Probe: UIView {
        weak var owner: StreamWindow?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if let scene = window?.windowScene { owner?.scene = scene }
        }
    }

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.owner = owner
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {}
}

/// Each window has its own UI, player, presenter and focus. Pairing and
/// streaming still share one process-wide native session. Acquire before
/// starting asynchronous work, including the initial smart-route lookup.
@MainActor
final class StreamWindows: ObservableObject {
    static let shared = StreamWindows()

    @Published private(set) var owner: StreamWindow?
    @Published private(set) var devicesRevision = 0
    private var disconnect: AnyCancellable?
    private var phase: AnyCancellable?
    private var playback: AppleLANPlayback?
    private var preparing: Task<Void, Never>?
    private var forgetting = false

    var returnTitle: String { playback == nil ? "返回设备管理窗口" : "返回串流窗口" }

    func savedDevicesChanged() { devicesRevision &+= 1 }

    func claim(_ window: StreamWindow, playback: AppleLANPlayback? = nil, forgetting: Bool = false) -> Bool {
        guard owner == nil, let scene = window.scene, scene.activationState == .foregroundActive else { return false }
        self.playback = playback
        self.forgetting = forgetting
        owner = window
        disconnect = NotificationCenter.default.publisher(for: UIScene.didDisconnectNotification, object: scene)
            .sink { [weak self] _ in self?.disconnected(window) }
        phase = playback?.$phase.dropFirst().sink { [weak self] value in
            // AppleLANPlayback releases the native seat before publishing idle.
            if value == .idle { self?.release(window) }
        }
        return true
    }

    func trackPreparation(_ task: Task<Void, Never>, in window: StreamWindow) {
        guard owner === window else { task.cancel(); return }
        preparing = task
    }

    func finishedPreparation(in window: StreamWindow) {
        guard owner === window else { return }
        preparing = nil
        if playback?.phase == .idle { release(window) }
    }

    func finishedManagement(in window: StreamWindow) {
        guard owner === window, playback == nil else { return }
        release(window)
        savedDevicesChanged()
    }

    func activateOwner(onFailure: @escaping () -> Void) {
        guard let scene = owner?.scene, scene.activationState != .unattached else {
            onFailure()
            return
        }
        UIApplication.shared.requestSceneSessionActivation(scene.session, userActivity: nil, options: nil) { _ in
            onFailure()
        }
    }

    private func disconnected(_ window: StreamWindow) {
        guard owner === window else { return }
        preparing?.cancel()
        if let playback {
            playback.stop()
            // Retain the player across asynchronous shutdown and cancellation.
            if preparing == nil && playback.phase == .idle { release(window) }
        } else if !forgetting {
            finishedManagement(in: window)
        }
    }

    private func release(_ window: StreamWindow) {
        guard owner === window else { return }
        disconnect = nil
        phase = nil
        playback = nil
        preparing = nil
        forgetting = false
        owner = nil
    }
}
