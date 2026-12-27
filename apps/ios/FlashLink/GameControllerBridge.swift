// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import GameController
import SwiftUI
import UIKit

/// Bind only while this stream owns keyboard focus. Keep a generation so
/// events already enqueued by GameController cannot reach a later session.
struct GameControllerBridge: UIViewRepresentable {
    let pad: AppleGamepad
    let mode: ApplePadMode
    let physicalEnabled: Bool
    let deadZone: Double

    func makeUIView(context: Context) -> Receiver { Receiver(pad: pad) }

    func updateUIView(_ view: Receiver, context: Context) {
        view.update(mode: mode, enabled: physicalEnabled, deadZone: deadZone)
    }

    static func dismantleUIView(_ view: Receiver, coordinator: ()) { view.stop() }

    final class Receiver: UIView {
        private let pad: AppleGamepad
        private weak var bound: GCExtendedGamepad?
        private var mode: ApplePadMode?
        private var enabled = false
        private var deadZone = 0.14
        private var boundDeadZone: Double?
        private var generation = 0

        init(pad: AppleGamepad) {
            self.pad = pad
            super.init(frame: .zero)
            isUserInteractionEnabled = false
        }

        required init?(coder: NSCoder) { nil }

        private var hasFocus: Bool {
            window?.isKeyWindow == true && window?.windowScene?.activationState == .foregroundActive
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            NotificationCenter.default.removeObserver(self)
            guard let window else { stop(); return }
            let notifications = NotificationCenter.default
            for name in [UIWindow.didResignKeyNotification, UIScene.willDeactivateNotification] {
                notifications.addObserver(self, selector: #selector(lostFocus(_:)), name: name, object: nil)
            }
            for name in [UIWindow.didBecomeKeyNotification, UIScene.didActivateNotification,
                         .GCControllerDidConnect, .GCControllerDidDisconnect] {
                notifications.addObserver(self, selector: #selector(bind), name: name, object: nil)
            }
            if window.isKeyWindow { bind() }
        }

        func update(mode: ApplePadMode, enabled: Bool, deadZone: Double) {
            guard self.mode != mode || self.enabled != enabled || self.deadZone != deadZone else { return }
            self.mode = mode
            self.enabled = enabled
            self.deadZone = deadZone
            bind()
        }

        @objc private func lostFocus(_ note: Notification) {
            if let source = note.object as? UIWindow, window !== source { return }
            if let source = note.object as? UIScene, window?.windowScene !== source { return }
            stop()
        }

        func stop() {
            generation &+= 1
            bound?.valueChangedHandler = nil
            bound = nil
            pad.suspend()
        }

        @objc private func bind() {
            guard let mode else { return }
            guard hasFocus else { stop(); return }
            let profile = enabled ? GCController.controllers().compactMap(\.extendedGamepad).first : nil
            guard let profile else {
                generation &+= 1
                bound?.valueChangedHandler = nil
                bound = nil
                pad.configure(mode: mode, physicalHeld: nil)
                return
            }
            if profile === bound && boundDeadZone == deadZone {
                pad.setMode(mode)
                return
            }
            generation &+= 1
            let ticket = generation
            let threshold = deadZone
            bound?.valueChangedHandler = nil
            bound = profile
            boundDeadZone = threshold
            pad.configure(mode: mode, physicalHeld: Self.read(profile, deadZone: threshold))
            profile.valueChangedHandler = { [weak self] profile, _ in
                let state = Self.read(profile, deadZone: threshold)
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.generation == ticket, self.hasFocus else { return }
                    self.pad.physical(state)
                }
            }
        }

        private nonisolated static func read(_ p: GCExtendedGamepad, deadZone: Double) -> RemoteGamepadState {
            var state = RemoteGamepadState()
            let buttons: [(GCControllerButtonInput?, ApplePadButton)] = [
                (p.buttonA, .a), (p.buttonB, .b), (p.buttonX, .x), (p.buttonY, .y),
                (p.dpad.up, .up), (p.dpad.down, .down), (p.dpad.left, .left), (p.dpad.right, .right),
                (p.leftShoulder, .leftBumper), (p.rightShoulder, .rightBumper),
                (p.buttonOptions, .back), (p.buttonMenu, .menu), (p.buttonHome, .home),
                (p.leftThumbstickButton, .leftStick), (p.rightThumbstickButton, .rightStick)
            ]
            for (source, flag) in buttons where source?.isPressed == true { state.buttonFlags |= flag.rawValue }
            state.leftTrigger = UInt8(clamping: Int((p.leftTrigger.value * 255).rounded()))
            state.rightTrigger = UInt8(clamping: Int((p.rightTrigger.value * 255).rounded()))
            let left = AppleStick(x: Double(p.leftThumbstick.xAxis.value),
                                  y: Double(p.leftThumbstick.yAxis.value), deadZone: deadZone)
            let right = AppleStick(x: Double(p.rightThumbstick.xAxis.value),
                                   y: Double(p.rightThumbstick.yAxis.value), deadZone: deadZone)
            state.leftStickX = left.x
            state.leftStickY = left.y
            state.rightStickX = right.x
            state.rightStickY = right.y
            return state
        }
    }
}
