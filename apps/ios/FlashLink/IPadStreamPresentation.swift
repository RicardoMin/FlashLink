// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

/// UIKit asks the presented controller for the pointer-lock preference.
/// Own that controller on iPad instead of relying on an opaque SwiftUI
/// fullScreenCover to forward a nested player's preference.
@MainActor
struct IPadStreamPresentation: UIViewControllerRepresentable {
    let playback: AppleLANPlayback
    let presenter: AVSampleBufferDisplayLayerPresenter
    let phase: ScenePhase
    let isPresented: Bool
    let onDismiss: () -> Void

    func makeUIViewController(context: Context) -> Anchor { Anchor() }

    func updateUIViewController(_ anchor: Anchor, context: Context) {
        let openWindow = context.environment.openWindow
        anchor.openDevices = context.environment.supportsMultipleWindows ? { openWindow(id: "devices") } : nil
        anchor.update(self)
    }

    static func dismantleUIViewController(_ anchor: Anchor, coordinator: ()) {
        anchor.update(nil)
    }

    struct Content: View {
        let stream: StreamView
        let phase: ScenePhase

        var body: some View {
            stream.environment(\.scenePhase, phase)
        }
    }

    final class Host: UIHostingController<Content> {
        var lockRequested = false {
            didSet {
                if oldValue != lockRequested { setNeedsUpdateOfPrefersPointerLocked() }
            }
        }

        override var prefersPointerLocked: Bool { lockRequested }
        override var prefersStatusBarHidden: Bool { true }
    }

    final class Anchor: UIViewController {
        var openDevices: (() -> Void)?
        private var state: IPadStreamPresentation?
        private var host: Host?
        private var transitioning = false

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            reconcile()
        }

        func update(_ next: IPadStreamPresentation?) {
            state = next
            reconcile()
        }

        // Recheck the latest intent after each transition. A handshake can
        // fail, or a scene can close, before presentation completes.
        private func reconcile() {
            guard !transitioning else { return }
            guard let state, state.isPresented else {
                guard let host else { return }
                transitioning = true
                host.lockRequested = false
                host.dismiss(animated: false) { [weak self] in
                    guard let self else { return }
                    self.host = nil
                    self.transitioning = false
                    if self.state?.isPresented == false { self.state?.onDismiss() }
                    self.reconcile()
                }
                return
            }
            if let host {
                if host.rootView.phase != state.phase {
                    host.rootView = Content(stream: host.rootView.stream, phase: state.phase)
                }
                return
            }
            guard viewIfLoaded?.window != nil, state.phase == .active else { return }
            let stream = StreamView(playback: state.playback, presenter: state.presenter, openDevices: openDevices,
                                    requestPointerLock: { [weak self] in self?.host?.lockRequested = $0 })
            let host = Host(rootView: Content(stream: stream, phase: state.phase))
            host.modalPresentationStyle = .overFullScreen
            host.modalPresentationCapturesStatusBarAppearance = true
            host.isModalInPresentation = true
            self.host = host
            transitioning = true
            present(host, animated: false) { [weak self] in
                self?.transitioning = false
                self?.reconcile()
            }
        }
    }
}
