// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import CoreGraphics
import Foundation

public enum RemoteMouseButton: Int32, Sendable, Hashable, CaseIterable {
    case left = 1
    case middle = 2
    case right = 3
    case x1 = 4
    case x2 = 5
}

public struct RemoteKeyModifiers: OptionSet, Sendable, Hashable {
    public let rawValue: Int8
    public init(rawValue: Int8) { self.rawValue = rawValue }

    public static let shift = RemoteKeyModifiers(rawValue: Int8(FL_MODIFIER_SHIFT))
    public static let ctrl  = RemoteKeyModifiers(rawValue: Int8(FL_MODIFIER_CTRL))
    public static let alt   = RemoteKeyModifiers(rawValue: Int8(FL_MODIFIER_ALT))
    public static let meta  = RemoteKeyModifiers(rawValue: Int8(FL_MODIFIER_META))
}

public enum TouchInputMode: String, Sendable, Equatable {
    /// Translates touch down/move/up into absolute mouse position + left button (universal desktop & Galgame support).
    case directMouse
    /// Sends native multi-touch events via `LiSendTouchEvent` when host advertises `LI_FF_PEN_TOUCH_EVENTS`,
    /// falling back to `directMouse` automatically when unsupported.
    case nativeMultiTouchWithFallback
}

public struct RemoteGamepadState: Sendable, Equatable {
    public var buttonFlags: Int32
    public var leftTrigger: UInt8
    public var rightTrigger: UInt8
    public var leftStickX: Int16
    public var leftStickY: Int16
    public var rightStickX: Int16
    public var rightStickY: Int16

    public init(
        buttonFlags: Int32 = 0,
        leftTrigger: UInt8 = 0,
        rightTrigger: UInt8 = 0,
        leftStickX: Int16 = 0,
        leftStickY: Int16 = 0,
        rightStickX: Int16 = 0,
        rightStickY: Int16 = 0
    ) {
        self.buttonFlags = buttonFlags
        self.leftTrigger = leftTrigger
        self.rightTrigger = rightTrigger
        self.leftStickX = leftStickX
        self.leftStickY = leftStickY
        self.rightStickX = rightStickX
        self.rightStickY = rightStickY
    }

    public static let neutral = RemoteGamepadState()

    public var isNeutral: Bool {
        self == .neutral
    }
}

/// Low-level transport abstraction for sending input events to `engines/client-core`.
public protocol StreamingInputForwarding: Sendable {
    @discardableResult func sendMousePosition(x: Int16, y: Int16, referenceWidth: Int16, referenceHeight: Int16) -> Int32
    @discardableResult func sendMouseMove(deltaX: Int16, deltaY: Int16) -> Int32
    @discardableResult func sendMouseButton(pressed: Bool, button: RemoteMouseButton) -> Int32
    @discardableResult func sendHighResScroll(vertical: Int16) -> Int32
    @discardableResult func sendHighResHScroll(horizontal: Int16) -> Int32
    @discardableResult func sendTouchEvent(
        eventType: UInt8,
        pointerId: UInt32,
        x: Float,
        y: Float,
        pressure: Float,
        contactAreaMajor: Float,
        contactAreaMinor: Float,
        rotation: UInt16
    ) -> Int32
    @discardableResult func sendKeyboardEvent(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers, flags: Int8) -> Int32
    @discardableResult func sendUtf8Text(_ text: String) -> Int32
    @discardableResult func sendMultiControllerEvent(
        controllerNumber: Int16,
        activeGamepadMask: Int16,
        state: RemoteGamepadState
    ) -> Int32
    func hostFeatureFlags() -> UInt32
}

public struct ClientCoreInputForwarder: StreamingInputForwarding {
    public init() {}

    @discardableResult
    public func sendMousePosition(x: Int16, y: Int16, referenceWidth: Int16, referenceHeight: Int16) -> Int32 {
        fl_core_send_mouse_position(x, y, referenceWidth, referenceHeight)
    }

    @discardableResult
    public func sendMouseMove(deltaX: Int16, deltaY: Int16) -> Int32 {
        fl_core_send_mouse_move(deltaX, deltaY)
    }

    @discardableResult
    public func sendMouseButton(pressed: Bool, button: RemoteMouseButton) -> Int32 {
        let action: Int8 = pressed ? Int8(FL_BUTTON_ACTION_PRESS) : Int8(FL_BUTTON_ACTION_RELEASE)
        return fl_core_send_mouse_button(action, button.rawValue)
    }

    @discardableResult
    public func sendHighResScroll(vertical: Int16) -> Int32 {
        fl_core_send_high_res_scroll(vertical)
    }

    @discardableResult
    public func sendHighResHScroll(horizontal: Int16) -> Int32 {
        fl_core_send_high_res_hscroll(horizontal)
    }

    @discardableResult
    public func sendTouchEvent(
        eventType: UInt8,
        pointerId: UInt32,
        x: Float,
        y: Float,
        pressure: Float,
        contactAreaMajor: Float,
        contactAreaMinor: Float,
        rotation: UInt16
    ) -> Int32 {
        fl_core_send_touch_event(
            eventType,
            pointerId,
            x,
            y,
            pressure,
            contactAreaMajor,
            contactAreaMinor,
            rotation
        )
    }

    @discardableResult
    public func sendKeyboardEvent(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers, flags: Int8) -> Int32 {
        let action: Int8 = pressed ? Int8(FL_KEY_ACTION_DOWN) : Int8(FL_KEY_ACTION_UP)
        return fl_core_send_keyboard_event(keyCode, action, modifiers.rawValue, flags)
    }

    @discardableResult
    public func sendUtf8Text(_ text: String) -> Int32 {
        guard !text.isEmpty else { return 0 }
        return text.withCString { ptr in
            fl_core_send_utf8_text(ptr, UInt32(strlen(ptr)))
        }
    }

    @discardableResult
    public func sendMultiControllerEvent(
        controllerNumber: Int16,
        activeGamepadMask: Int16,
        state: RemoteGamepadState
    ) -> Int32 {
        fl_core_send_multi_controller_event(
            controllerNumber,
            activeGamepadMask,
            state.buttonFlags,
            state.leftTrigger,
            state.rightTrigger,
            state.leftStickX,
            state.leftStickY,
            state.rightStickX,
            state.rightStickY
        )
    }

    public func hostFeatureFlags() -> UInt32 {
        fl_core_get_host_feature_flags()
    }
}

/// Manages coordinate-mapped touch, mouse, keyboard, and gamepad input forwarding, while tracking
/// every pressed/active state so focus loss or stream stop releases everything cleanly.
public final class AppleInputController: @unchecked Sendable {
    public let coordinateMapper: VideoCoordinateMapper
    private let forwarder: StreamingInputForwarding
    private let lock = NSLock()

    private var acceptingInput = false
    private var touchMode: TouchInputMode = .directMouse

    // Active pressed state tracked for deterministic release on focus loss or teardown.
    private var pressedMouseButtons: Set<RemoteMouseButton> = []
    private var pressedKeys: Set<Int16> = []
    private var activeModifiers: RemoteKeyModifiers = []
    private var activeNativeTouchPointers: Set<UInt32> = []
    private var activeMouseSimulatedTouchPointer: UInt32?
    private var activeGamepads: [Int16: (mask: Int16, state: RemoteGamepadState)] = [:]

    public init(
        coordinateMapper: VideoCoordinateMapper = VideoCoordinateMapper(),
        forwarder: StreamingInputForwarding = ClientCoreInputForwarder()
    ) {
        self.coordinateMapper = coordinateMapper
        self.forwarder = forwarder
    }

    public var touchInputMode: TouchInputMode {
        get {
            lock.lock()
            defer { lock.unlock() }
            return touchMode
        }
        set {
            lock.lock()
            touchMode = newValue
            lock.unlock()
        }
    }

    public var isInputEnabled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return acceptingInput
    }

    /// Enables or disables input forwarding. Disabling automatically releases all held inputs.
    public func setInputEnabled(_ enabled: Bool) {
        if !enabled {
            releaseAllInputs(disableAfterRelease: true)
        } else {
            lock.lock()
            acceptingInput = true
            lock.unlock()
        }
    }

    // MARK: - Touch input (iOS / iPadOS)

    @discardableResult
    public func handleTouchBegan(
        pointerId: UInt32,
        at localPoint: CGPoint,
        pressure: Float = 0.0,
        ignoreLetterboxStarts: Bool = true
    ) -> MappedVideoPoint? {
        guard isInputEnabled else { return nil }
        guard let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: !ignoreLetterboxStarts) else {
            return nil
        }

        lock.lock()
        let mode = touchMode
        lock.unlock()

        if mode == .nativeMultiTouchWithFallback &&
            (forwarder.hostFeatureFlags() & UInt32(FL_FF_PEN_TOUCH_EVENTS)) != 0 {
            let res = forwarder.sendTouchEvent(
                eventType: UInt8(FL_TOUCH_EVENT_DOWN),
                pointerId: pointerId,
                x: mapped.normalizedX,
                y: mapped.normalizedY,
                pressure: pressure,
                contactAreaMajor: 0,
                contactAreaMinor: 0,
                rotation: UInt16(FL_ROT_UNKNOWN)
            )
            if res != FL_ERR_UNSUPPORTED {
                lock.lock()
                activeNativeTouchPointers.insert(pointerId)
                lock.unlock()
                return mapped
            }
        }

        // Direct mouse simulation: position cursor accurately, then press left button.
        lock.lock()
        guard activeMouseSimulatedTouchPointer == nil else {
            lock.unlock()
            return mapped
        }
        activeMouseSimulatedTouchPointer = pointerId
        pressedMouseButtons.insert(.left)
        lock.unlock()

        forwarder.sendMousePosition(
            x: mapped.referenceX,
            y: mapped.referenceY,
            referenceWidth: mapped.referenceWidth,
            referenceHeight: mapped.referenceHeight
        )
        forwarder.sendMouseButton(pressed: true, button: .left)
        return mapped
    }

    @discardableResult
    public func handleTouchMoved(
        pointerId: UInt32,
        to localPoint: CGPoint,
        pressure: Float = 0.0
    ) -> MappedVideoPoint? {
        guard isInputEnabled else { return nil }
        // Clamping during drags keeps selections smooth even if a finger slides into black bars.
        guard let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: true) else {
            return nil
        }

        lock.lock()
        let isNative = activeNativeTouchPointers.contains(pointerId)
        let isSimMouse = activeMouseSimulatedTouchPointer == pointerId
        lock.unlock()

        if isNative {
            forwarder.sendTouchEvent(
                eventType: UInt8(FL_TOUCH_EVENT_MOVE),
                pointerId: pointerId,
                x: mapped.normalizedX,
                y: mapped.normalizedY,
                pressure: pressure,
                contactAreaMajor: 0,
                contactAreaMinor: 0,
                rotation: UInt16(FL_ROT_UNKNOWN)
            )
            return mapped
        }

        if isSimMouse {
            forwarder.sendMousePosition(
                x: mapped.referenceX,
                y: mapped.referenceY,
                referenceWidth: mapped.referenceWidth,
                referenceHeight: mapped.referenceHeight
            )
            return mapped
        }

        return nil
    }

    @discardableResult
    public func handleTouchEnded(
        pointerId: UInt32,
        at localPoint: CGPoint,
        cancelled: Bool = false
    ) -> MappedVideoPoint? {
        let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: true)

        lock.lock()
        let wasNative = activeNativeTouchPointers.remove(pointerId) != nil
        let wasSimMouse = activeMouseSimulatedTouchPointer == pointerId
        if wasSimMouse {
            activeMouseSimulatedTouchPointer = nil
            pressedMouseButtons.remove(.left)
        }
        let allowed = acceptingInput
        lock.unlock()

        guard allowed else { return nil }

        if wasNative {
            let type: UInt8 = cancelled ? UInt8(FL_TOUCH_EVENT_CANCEL) : UInt8(FL_TOUCH_EVENT_UP)
            forwarder.sendTouchEvent(
                eventType: type,
                pointerId: pointerId,
                x: mapped?.normalizedX ?? 0,
                y: mapped?.normalizedY ?? 0,
                pressure: 0,
                contactAreaMajor: 0,
                contactAreaMinor: 0,
                rotation: UInt16(FL_ROT_UNKNOWN)
            )
            return mapped
        }

        if wasSimMouse {
            if let mapped, !cancelled {
                forwarder.sendMousePosition(
                    x: mapped.referenceX,
                    y: mapped.referenceY,
                    referenceWidth: mapped.referenceWidth,
                    referenceHeight: mapped.referenceHeight
                )
            }
            forwarder.sendMouseButton(pressed: false, button: .left)
            return mapped
        }

        return nil
    }

    // MARK: - Pointer & mouse input (macOS / iPadOS external mouse)

    @discardableResult
    public func handlePointerMoved(to localPoint: CGPoint, clampToVideoBounds: Bool = true) -> MappedVideoPoint? {
        guard isInputEnabled else { return nil }
        guard let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: clampToVideoBounds) else {
            return nil
        }
        forwarder.sendMousePosition(
            x: mapped.referenceX,
            y: mapped.referenceY,
            referenceWidth: mapped.referenceWidth,
            referenceHeight: mapped.referenceHeight
        )
        return mapped
    }

    public func handleRelativeMouseMove(delta: CGVector) {
        guard isInputEnabled else { return }
        let mapped = coordinateMapper.mapRelativeDelta(delta)
        let dx = Int16(clamping: Int(mapped.dx.rounded()))
        let dy = Int16(clamping: Int(mapped.dy.rounded()))
        if dx != 0 || dy != 0 {
            forwarder.sendMouseMove(deltaX: dx, deltaY: dy)
        }
    }

    public func handleMouseButton(_ button: RemoteMouseButton, pressed: Bool, at localPoint: CGPoint? = nil) {
        guard isInputEnabled else { return }
        if let localPoint {
            _ = handlePointerMoved(to: localPoint, clampToVideoBounds: !pressed)
        }
        lock.lock()
        if pressed {
            pressedMouseButtons.insert(button)
        } else {
            pressedMouseButtons.remove(button)
        }
        lock.unlock()
        forwarder.sendMouseButton(pressed: pressed, button: button)
    }

    public func handleScroll(vertical: Int16, horizontal: Int16 = 0) {
        guard isInputEnabled else { return }
        if vertical != 0 {
            forwarder.sendHighResScroll(vertical: vertical)
        }
        if horizontal != 0 {
            forwarder.sendHighResHScroll(horizontal: horizontal)
        }
    }

    // MARK: - Keyboard input

    public func handleKey(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers = [], flags: Int8 = 0) {
        guard isInputEnabled else { return }
        lock.lock()
        if pressed {
            pressedKeys.insert(keyCode)
        } else {
            pressedKeys.remove(keyCode)
        }
        activeModifiers = modifiers
        lock.unlock()
        forwarder.sendKeyboardEvent(keyCode: keyCode, pressed: pressed, modifiers: modifiers, flags: flags)
    }

    public func sendText(_ text: String) {
        guard isInputEnabled, !text.isEmpty else { return }
        forwarder.sendUtf8Text(text)
    }

    // MARK: - Gamepad input

    public func handleGamepad(controllerNumber: Int16, activeGamepadMask: Int16, state: RemoteGamepadState) {
        guard isInputEnabled else { return }
        lock.lock()
        activeGamepads[controllerNumber] = (activeGamepadMask, state)
        lock.unlock()
        forwarder.sendMultiControllerEvent(
            controllerNumber: controllerNumber,
            activeGamepadMask: activeGamepadMask,
            state: state
        )
    }

    // MARK: - Focus loss & teardown reset

    /// Releases every currently held mouse button, key, active touch, and non-neutral gamepad state.
    /// Idempotent: calling multiple times never sends duplicate release packets for already-released inputs.
    public func releaseAllInputs(disableAfterRelease: Bool = false) {
        lock.lock()
        let buttonsToRelease = Array(pressedMouseButtons).sorted { $0.rawValue < $1.rawValue }
        let keysToRelease = Array(pressedKeys).sorted()
        let hadNativeTouches = !activeNativeTouchPointers.isEmpty
        let gamepadsToNeutralize = activeGamepads.filter { !$0.value.state.isNeutral }

        pressedMouseButtons.removeAll()
        pressedKeys.removeAll()
        activeModifiers = []
        activeNativeTouchPointers.removeAll()
        activeMouseSimulatedTouchPointer = nil
        for (controller, entry) in gamepadsToNeutralize {
            activeGamepads[controller] = (entry.mask, .neutral)
        }
        if disableAfterRelease {
            acceptingInput = false
        }
        lock.unlock()

        for button in buttonsToRelease {
            forwarder.sendMouseButton(pressed: false, button: button)
        }
        for keyCode in keysToRelease {
            forwarder.sendKeyboardEvent(keyCode: keyCode, pressed: false, modifiers: [], flags: 0)
        }
        if hadNativeTouches {
            forwarder.sendTouchEvent(
                eventType: UInt8(FL_TOUCH_EVENT_CANCEL_ALL),
                pointerId: 0,
                x: 0,
                y: 0,
                pressure: 0,
                contactAreaMajor: 0,
                contactAreaMinor: 0,
                rotation: UInt16(FL_ROT_UNKNOWN)
            )
        }
        for (controller, entry) in gamepadsToNeutralize.sorted(by: { $0.key < $1.key }) {
            forwarder.sendMultiControllerEvent(
                controllerNumber: controller,
                activeGamepadMask: entry.mask,
                state: .neutral
            )
        }
    }

    /// Inspection helper for diagnostics and unit tests.
    public var hasHeldInputs: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !pressedMouseButtons.isEmpty ||
            !pressedKeys.isEmpty ||
            !activeNativeTouchPointers.isEmpty ||
            activeMouseSimulatedTouchPointer != nil ||
            activeGamepads.values.contains(where: { !$0.state.isNeutral })
    }
}
