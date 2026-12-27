// SPDX-License-Identifier: GPL-3.0-only

#if canImport(UIKit)
import QuartzCore
import SwiftUI
import UIKit

/// Attach to the connection window before launch, and to the stream surface
/// during playback. The editor can observe the same policy without a clock.
@MainActor
public struct AppleStreamDisplayMonitor: UIViewRepresentable {
    private let playback: AppleLANPlayback?
    private let presenter: AVSampleBufferDisplayLayerPresenter?
    private let streamFPS: Int?
    private let onChange: ((AppleDisplayCapabilities) -> Void)?

    public init(playback: AppleLANPlayback, presenter: AVSampleBufferDisplayLayerPresenter? = nil,
                streamFPS: Int? = nil) {
        self.playback = playback
        self.presenter = presenter
        self.streamFPS = streamFPS
        onChange = nil
    }

    public init(onChange: @escaping (AppleDisplayCapabilities) -> Void) {
        playback = nil
        presenter = nil
        streamFPS = nil
        self.onChange = onChange
    }

    public func makeUIView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.isUserInteractionEnabled = false
        return view
    }

    public func updateUIView(_ view: MonitorView, context: Context) {
        if view.playback !== playback || view.presenter !== presenter {
            view.resetOutput()
            view.playback = playback
            view.presenter = presenter
        }
        view.onChange = onChange
        view.streamFPS = streamFPS
        view.update()
    }

    public static func dismantleUIView(_ view: MonitorView, coordinator: ()) {
        view.detach()
    }

    public final class MonitorView: UIView {
        weak var playback: AppleLANPlayback?
        weak var presenter: AVSampleBufferDisplayLayerPresenter?
        var onChange: ((AppleDisplayCapabilities) -> Void)?
        var streamFPS: Int?

        private var lastCapabilities: AppleDisplayCapabilities?
        private var inactive = false
        private weak var observedScene: UIWindowScene?
        private var link: CADisplayLink?
        private weak var screen: UIScreen?
        private var cadence = AppleDisplayCadence()

        public override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            guard let scene = window?.windowScene else { return }
            observedScene = scene
            inactive = false
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(pause(_:)), name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(resume(_:)), name: UIScene.didActivateNotification, object: scene)
            for name in [UIScreen.modeDidChangeNotification, .NSProcessInfoPowerStateDidChange,
                         ProcessInfo.thermalStateDidChangeNotification] {
                center.addObserver(self, selector: #selector(environmentChanged(_:)), name: name, object: nil)
            }
            update()
        }

        public override func layoutSubviews() {
            super.layoutSubviews()
            // Stage Manager can move a scene to another display.
            update()
        }

        func detach() {
            if observedScene != nil {
                for name in [UIScene.willDeactivateNotification, UIScene.didActivateNotification,
                             UIScreen.modeDidChangeNotification, .NSProcessInfoPowerStateDidChange,
                             ProcessInfo.thermalStateDidChangeNotification] {
                    NotificationCenter.default.removeObserver(self, name: name, object: nil)
                }
            }
            observedScene = nil
            resetOutput()
        }

        func resetOutput() {
            lastCapabilities = nil
            stop()
        }

        @objc private func pause(_ notification: Notification) {
            inactive = true
            stop()
        }

        @objc private func resume(_ notification: Notification) {
            inactive = false
            update()
        }

        @objc nonisolated private func environmentChanged(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in self?.update() }
        }

        func update() {
            guard let scene = observedScene, window?.windowScene === scene else { stop(); return }
            let output = scene.screen
            let process = ProcessInfo.processInfo
            let thermal = process.thermalState
            let capabilities = AppleDisplayCapabilities(
                maximumFPS: output.maximumFramesPerSecond,
                lowPower: process.isLowPowerModeEnabled,
                hot: thermal == .serious || thermal == .critical
            )
            if capabilities != lastCapabilities {
                lastCapabilities = capabilities
                playback?.displayCapabilities = capabilities
                if onChange != nil {
                    DispatchQueue.main.async { [weak self] in
                        guard self?.lastCapabilities == capabilities else { return }
                        self?.onChange?(capabilities)
                    }
                }
            }
            guard let playback, let presenter, let streamFPS, !inactive,
                  scene.activationState == .foregroundActive else { stop(); return }
            guard let preferred = capabilities.preferredFPS(for: streamFPS) else {
                stop()
                playback.displayTiming = nil
                return
            }
            if link != nil, screen === output, playback.displayTiming?.preferredFPS == preferred,
               playback.displayTiming?.streamFPS == streamFPS { return }

            stop()
            playback.displayTiming = nil
            let target = TickTarget(view: self)
            let selector = #selector(TickTarget.fire(_:))
            let clock: CADisplayLink?
            #if compiler(>=6.4)
            if #available(iOS 27.0, *) {
                clock = scene.displayLink(target: target, selector: selector)
            } else {
                clock = output.displayLink(withTarget: target, selector: selector)
            }
            #else
            clock = output.displayLink(withTarget: target, selector: selector)
            #endif
            guard let clock else { return }
            let hz = Float(preferred)
            clock.preferredFrameRateRange = CAFrameRateRange(minimum: min(60, hz), maximum: hz, preferred: hz)
            link = clock
            screen = output
            playback.displayTiming = AppleDisplayTiming(streamFPS: streamFPS, preferredFPS: preferred)
            presenter.setDisplayLinkActive(true)
            clock.add(to: .main, forMode: .common)
        }

        private func stop() {
            guard let link else { return }
            link.invalidate()
            self.link = nil
            screen = nil
            cadence = AppleDisplayCadence()
            presenter?.setDisplayLinkActive(false)
        }

        private func tick(_ clock: CADisplayLink) {
            guard clock === link else { return }
            presenter?.displayTick()
            if let rate = cadence.record(at: clock.timestamp) {
                playback?.displayTiming?.callbackFPS = rate
            }
        }

        // A scheduled display link retains its target until invalidated.
        @MainActor
        private final class TickTarget: NSObject {
            weak var view: MonitorView?
            init(view: MonitorView) { self.view = view }
            @objc func fire(_ clock: CADisplayLink) {
                guard let view else { clock.invalidate(); return }
                view.tick(clock)
            }
        }
    }
}
#endif
