// SPDX-License-Identifier: GPL-3.0-only

import AVFoundation
import FlashLinkApplePlayer
import SwiftUI
import UIKit

/// Interactive external windows use DeviceWindow like any other scene.
/// This scene is for video only. It never becomes key or receives input.
@MainActor
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    private let output = ExternalDisplayController()

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession,
               options connectionOptions: UIScene.ConnectionOptions) {
        guard session.role == .windowExternalDisplayNonInteractive,
              let screen = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: screen)
        window.rootViewController = output
        window.isUserInteractionEnabled = false
        window.backgroundColor = .black
        self.window = window
        window.isHidden = false
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        guard window != nil else { return }
        ExternalDisplay.shared.connect(output)
    }

    func sceneWillResignActive(_ scene: UIScene) { ExternalDisplay.shared.disconnect(output) }
    func sceneDidEnterBackground(_ scene: UIScene) { ExternalDisplay.shared.disconnect(output) }

    func sceneDidDisconnect(_ scene: UIScene) {
        ExternalDisplay.shared.disconnect(output)
        window?.isHidden = true
        window = nil
    }
}

@MainActor
final class ExternalDisplayController: UIViewController {
    private var video: AVSampleBufferDisplayLayer?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video?.frame = view.bounds
        CATransaction.commit()
        ExternalDisplay.shared.updateSize(self)
    }

    func install() -> AVSampleBufferDisplayLayer {
        // A newly authorized session never reveals the previous layer, even
        // when the system renderer is still completing an asynchronous flush.
        removeVideo()
        let layer = AVSampleBufferDisplayLayer()
        layer.videoGravity = .resizeAspect
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        video = layer
        return layer
    }

    func removeVideo() {
        video?.isHidden = true
        video?.removeFromSuperlayer()
        video = nil
    }
}

@MainActor
final class ExternalDisplay: ObservableObject {
    static let shared = ExternalDisplay()

    @Published private(set) var size: AppleVideoSize?
    @Published private(set) var sharing = false
    private weak var screen: ExternalDisplayController?
    private weak var source: AVSampleBufferDisplayLayerPresenter?

    func connect(_ output: ExternalDisplayController) {
        if screen !== output {
            stop()
            size = nil
            screen = output
        }
        updateSize(output)
    }

    func updateSize(_ output: ExternalDisplayController) {
        guard screen === output, let view = output.viewIfLoaded, let window = view.window else { return }
        let scale = window.traitCollection.displayScale
        let pixels = AppleVideoSize(width: Int(view.bounds.width * scale), height: Int(view.bounds.height * scale))
        if pixels.width > 0, pixels.height > 0, pixels != size { size = pixels }
    }

    func disconnect(_ output: ExternalDisplayController) {
        guard screen === output else { return }
        stop()
        screen = nil
        size = nil
    }

    func start(_ presenter: AVSampleBufferDisplayLayerPresenter) -> Bool {
        guard let screen, size != nil, !sharing,
              screen.view.window?.windowScene?.activationState == .foregroundActive else { return false }
        guard presenter.setExternalDisplay(screen.install()) else {
            screen.removeVideo()
            return false
        }
        source = presenter
        sharing = true
        return true
    }

    func stop(ifSource presenter: AVSampleBufferDisplayLayerPresenter? = nil) {
        if let presenter, source !== presenter { return }
        screen?.removeVideo()
        source?.setExternalDisplay(nil)
        source = nil
        if sharing { sharing = false }
    }
}

#if compiler(>=6.4) && !targetEnvironment(macCatalyst)
// Earlier systems discover the scene through Info.plist. From iOS 27
// registration belongs to the controller presenting the active stream.
@available(iOS 27.0, *)
struct ExternalDisplayAccessory: UIViewControllerRepresentable {
    final class Controller: UIViewController {
        private var registration: UISceneAccessoryRegistration?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard registration == nil else { return }
            let configuration = UISceneConfiguration(name: "Video Output", sessionRole: .windowExternalDisplayNonInteractive)
            configuration.delegateClass = ExternalDisplaySceneDelegate.self
            registration = registerSceneAccessory(.externalNonInteractive(sceneConfiguration: configuration))
        }

        func detach() {
            if let registration { unregisterSceneAccessory(registration) }
            registration = nil
        }
    }

    func makeUIViewController(context: Context) -> Controller { Controller() }
    func updateUIViewController(_ controller: Controller, context: Context) {}
    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) { controller.detach() }
}
#endif

@MainActor
struct ExternalDisplayPanel: View {
    let presenter: AVSampleBufferDisplayLayerPresenter
    let playback: AppleLANPlayback
    let closeControls: () -> Void
    @ObservedObject private var external = ExternalDisplay.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @Environment(\.openWindow) private var openWindow
    @State private var outputFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if supportsMultipleWindows {
                Button {
                    closeControls()
                    openWindow(id: "devices")
                } label: {
                    Label("新建设备窗口", systemImage: "plus.rectangle.on.rectangle")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("windows.browse")
            }
            HStack {
                Label("外接显示器", systemImage: "display").font(.headline)
                Spacer()
                if let size = external.size {
                    Text(size.pixels).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
                }
            }
            if external.size != nil {
                Toggle("仅输出远程画面", isOn: Binding(get: { external.sharing }, set: { enabled in
                    if !enabled {
                        external.stop(ifSource: presenter)
                    } else if scenePhase == .active && playback.desktopReady && !playback.desktopControls.isLeaving {
                        outputFailed = !external.start(presenter)
                        if !outputFailed { _ = playback.refreshVideo() }
                    }
                }))
                .accessibilityIdentifier("output.toggle")
                Text(outputFailed ? "无法开启外接输出，请检查屏幕连接后重试。" :
                     "外屏会显示完整的远程桌面。本机保留操作面板。切到后台、断开或重连后需重新开启。系统镜像需另行关闭。")
                    .font(.footnote).foregroundStyle(.secondary)
            } else {
                Text(supportsMultipleWindows
                     ? "未检测到独立视频输出。使用 iPad 扩展桌面时，可将串流窗口移到外屏，再到画面设置适配窗口。"
                     : "未检测到独立视频输出。接入支持独立输出的显示器后，可在这里开启远程画面。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 10)
    }
}
