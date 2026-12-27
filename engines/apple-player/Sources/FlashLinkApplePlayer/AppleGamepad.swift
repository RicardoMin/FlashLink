// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Button positions and flags from client-core/Limelight.h.
public enum ApplePadButton: Int32, CaseIterable, Sendable {
    case up = 1, down = 2, left = 4, right = 8
    case menu = 0x10, back = 0x20, leftStick = 0x40, rightStick = 0x80
    case leftBumper = 0x100, rightBumper = 0x200, home = 0x400
    case a = 0x1000, b = 0x2000, x = 0x4000, y = 0x8000
}

public enum ApplePadMode: String, CaseIterable, Sendable {
    case off, wasd, arrows, gamepad
}

public struct AppleStick: Equatable, Sendable {
    public let x: Int16
    public let y: Int16
    public static let center = Self(x: 0, y: 0)

    /// Positive Y points up on the wire. Callers using screen coordinates
    /// invert Y first. Remove the radial dead zone before scaling the range.
    public init(x: Double, y: Double, deadZone: Double = 0.14) {
        let radius = hypot(x, y)
        let dead = min(0.9, max(0, deadZone))
        guard radius.isFinite, radius > dead else { self.x = 0; self.y = 0; return }
        let magnitude = (min(radius, 1) - dead) / (1 - dead) * 32_766
        self.x = Int16((x / radius * magnitude).rounded())
        self.y = Int16((y / radius * magnitude).rounded())
    }
}

/// Eight sectors with separate onset/release thresholds and 5° of angular
/// hysteresis. Crossing the boundary releases old directions before new ones.
struct AppleDirectionalWheel {
    private var sector: Int?
    private static let sectors: [[Int]] = [[0], [0, 1], [1], [1, 2], [2], [2, 3], [3], [3, 0]]

    mutating func directions(x: Double, y: Double, mode: ApplePadMode, deadZone: Double) -> [UInt16] {
        let radius = hypot(x, y)
        guard radius.isFinite, radius > max(0, deadZone - (sector == nil ? 0 : 0.03)) else {
            sector = nil
            return []
        }
        let angle = atan2(y, x)
        let step = Double.pi / 4
        var next = (Int((angle / step).rounded()) + 8) % 8
        if let current = sector {
            let difference = (angle - step * Double(current)).remainder(dividingBy: 2 * .pi)
            if abs(difference) < step / 2 + .pi / 36 { next = current }
        }
        sector = next
        let keys: [UInt16] = mode == .wasd ? [0x44, 0x57, 0x41, 0x53] : [0x27, 0x26, 0x25, 0x28]
        return Self.sectors[next].map { keys[$0] }
    }
}

/// The on-screen controls and the first physical extended controller share
/// player one. Releasing one source must not zero the other source's state.
@MainActor
public final class AppleGamepad {
    private let input: AppleInputController
    private let keys: OverlayKeySender
    private var wheel = AppleDirectionalWheel()
    private var held: [UInt16] = []
    private var hardware: RemoteGamepadState?
    private var touch = RemoteGamepadState.neutral
    private var lastSent = RemoteGamepadState.neutral
    private var attached = false
    private var mode = ApplePadMode.off

    public init(input: AppleInputController) {
        self.input = input
        keys = OverlayKeySender(input)
    }

    public func setMode(_ next: ApplePadMode) {
        guard mode != next else { return }
        releaseVirtual()
        mode = next
        flush()
    }

    public func button(_ button: ApplePadButton, pressed: Bool) {
        guard mode == .gamepad else { return }
        if pressed { touch.buttonFlags |= button.rawValue }
        else { touch.buttonFlags &= ~button.rawValue }
        flush()
    }

    public func trigger(left: Bool, pressed: Bool) {
        guard mode == .gamepad else { return }
        if left { touch.leftTrigger = pressed ? 255 : 0 }
        else { touch.rightTrigger = pressed ? 255 : 0 }
        flush()
    }

    public func move(left: Bool, x: Double, y: Double, deadZone: Double) {
        switch mode {
        case .off: return
        case .wasd, .arrows:
            guard left else { return }
            if !keys.valid { releaseVirtual() }
            let next = wheel.directions(x: x, y: y, mode: mode, deadZone: deadZone)
            for code in held where !next.contains(code) { keys.release(code) }
            held = next.filter { held.contains($0) || keys.press($0) }
        case .gamepad:
            let stick = AppleStick(x: x, y: y, deadZone: deadZone)
            if left { touch.leftStickX = stick.x; touch.leftStickY = stick.y }
            else { touch.rightStickX = stick.x; touch.rightStickY = stick.y }
            flush()
        }
    }

    public func physical(_ state: RemoteGamepadState?) {
        hardware = state
        flush()
    }

    private func releaseVirtual() {
        keys.reset()
        held = []
        wheel = AppleDirectionalWheel()
        touch = .neutral
    }

    /// Closing the controls or losing focus neutralizes the slot. Only an
    /// actual detach should unplug it and force a game to rediscover it.
    public func suspend() {
        releaseVirtual()
        // A foreground pause does not unplug the controller. The receiver
        // checks the current device list again when the view regains focus.
        if hardware != nil { hardware = .neutral }
        if attached && !lastSent.isNeutral {
            input.handleGamepad(controllerNumber: 0, activeGamepadMask: 1, state: .neutral)
        }
        lastSent = .neutral
    }

    public func disconnect() {
        releaseVirtual()
        hardware = nil
        mode = .off
        flush()
    }

    private func flush() {
        let active = mode == .gamepad || hardware != nil
        var merged = hardware ?? .neutral
        merged.buttonFlags |= touch.buttonFlags
        merged.leftTrigger = max(touch.leftTrigger, merged.leftTrigger)
        merged.rightTrigger = max(touch.rightTrigger, merged.rightTrigger)
        if touch.leftStickX != 0 || touch.leftStickY != 0 {
            merged.leftStickX = touch.leftStickX
            merged.leftStickY = touch.leftStickY
        }
        if touch.rightStickX != 0 || touch.rightStickY != 0 {
            merged.rightStickX = touch.rightStickX
            merged.rightStickY = touch.rightStickY
        }
        guard active != attached || merged != lastSent else { return }
        guard input.isInputEnabled else { attached = false; lastSent = .neutral; return }
        input.handleGamepad(controllerNumber: 0, activeGamepadMask: active ? 1 : 0, state: merged)
        attached = active
        lastSent = merged
    }
}
