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
///
/// Serialization invariant:
/// Enable checks, held-state tracking, forwarding calls, and `releaseAllInputs` execute under
/// one serialized path (`serialLock`). Concurrent stop/reset calls always run strictly AFTER any
/// in-progress press sequence completes, and re-entrant stop calls defer release to outer scope
/// exit while immediately aborting any pending press — eliminating release-before-press stuck keys.
public final class AppleInputController: @unchecked Sendable {
    public let coordinateMapper: VideoCoordinateMapper
    private let forwarder: StreamingInputForwarding
    private let serialLock = NSRecursiveLock()

    private var acceptingInput = false
    private var resetCount: UInt64 = 0
    private var touchMode: TouchInputMode = .nativeMultiTouchWithFallback
    private var dispatchDepth = 0
    private var deferredReleasePending = false

    // Active pressed state tracked for deterministic release on focus loss or teardown.
    private var pressedMouseButtons: Set<RemoteMouseButton> = []
    // Only a synthesized tap owns a timer. A drag or an external mouse can
    // take over the same button before that timer fires.
    private var pendingTap: RemoteMouseButton?
    private var pointerGeneration: UInt64 = 0
    private let scheduleRelease: (Int, @escaping @Sendable () -> Void) -> Void
    private var pressedKeys: [Int16: UInt64] = [:]
    private var keySequence: UInt64 = 0
    private enum Release {
        case key(Int16, RemoteKeyModifiers, Int8)
        case mouse(RemoteMouseButton)
        case gamepad(Int16, Int16)
        case cancelTouch(UInt32)
        case cancelAllTouches
    }
    private var pendingReleases: [Release] = []
    private var retryScheduled = false
    private var activeNativeTouchPointers: Set<UInt32> = []
    private var activeMouseSimulatedTouchPointer: UInt32?
    private var activeGamepads: [Int16: (mask: Int16, state: RemoteGamepadState)] = [:]

    public convenience init(
        coordinateMapper: VideoCoordinateMapper = VideoCoordinateMapper(),
        forwarder: StreamingInputForwarding = ClientCoreInputForwarder()
    ) {
        self.init(coordinateMapper: coordinateMapper, forwarder: forwarder) { milliseconds, release in
            DispatchQueue.global(qos: .userInitiated).asyncAfter(
                deadline: .now() + .milliseconds(milliseconds), execute: release
            )
        }
    }

    init(
        coordinateMapper: VideoCoordinateMapper,
        forwarder: StreamingInputForwarding,
        scheduleRelease: @escaping (Int, @escaping @Sendable () -> Void) -> Void
    ) {
        self.coordinateMapper = coordinateMapper
        self.forwarder = forwarder
        self.scheduleRelease = scheduleRelease
    }

    public var touchInputMode: TouchInputMode {
        get {
            serialLock.lock()
            defer { serialLock.unlock() }
            return touchMode
        }
        set {
            serialLock.lock()
            touchMode = newValue
            serialLock.unlock()
        }
    }

    public var isInputEnabled: Bool {
        serialLock.lock()
        defer { serialLock.unlock() }
        return acceptingInput
    }

    /// An input sequence cannot outlive focus loss, a reset of the view, or
    /// a connection. Recheck under the dispatch lock before forwarding it.
    var inputEpoch: UInt64? {
        serialLock.withLock { acceptingInput ? resetCount : nil }
    }

    func performIfCurrent(_ epoch: UInt64?, _ body: () -> Void) {
        withSerializedInput {
            guard acceptingInput, epoch == resetCount else { return }
            body()
        }
    }

    /// Enables or disables input forwarding. Disabling automatically releases all held inputs
    /// strictly after any in-flight input dispatch completes.
    public func setInputEnabled(_ enabled: Bool) {
        if !enabled {
            releaseAllInputs(disableAfterRelease: true)
        } else {
            serialLock.lock()
            acceptingInput = true
            serialLock.unlock()
        }
    }

    /// Validate under the same lock as disable/release, so a delayed start or
    /// resume cannot undo a stop that already closed the input gate.
    func enableIfCurrent(_ isCurrent: () -> Bool) {
        serialLock.lock()
        defer { serialLock.unlock() }
        if isCurrent() { acceptingInput = true }
    }

    // MARK: - Touch input (iOS / iPadOS)

    private func sendTouchLocked(
        _ type: UInt8, pointerId: UInt32, point: MappedVideoPoint? = nil, pressure: Float = 0
    ) -> Int32 {
        forwarder.sendTouchEvent(
            eventType: type, pointerId: pointerId,
            x: point?.normalizedX ?? 0, y: point?.normalizedY ?? 0, pressure: pressure,
            contactAreaMajor: 0, contactAreaMinor: 0, rotation: UInt16(FL_ROT_UNKNOWN)
        )
    }

    @discardableResult
    public func handleTouchBegan(
        pointerId: UInt32,
        at localPoint: CGPoint,
        pressure: Float = 0.0,
        ignoreLetterboxStarts: Bool = true
    ) -> MappedVideoPoint? {
        withSerializedInput {
            guard beginPointerActionLocked(),
                  let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: !ignoreLetterboxStarts) else {
                return nil
            }

            if touchMode == .nativeMultiTouchWithFallback &&
                (forwarder.hostFeatureFlags() & UInt32(FL_FF_PEN_TOUCH_EVENTS)) != 0 {
                let status = sendTouchLocked(
                    UInt8(FL_TOUCH_EVENT_DOWN), pointerId: pointerId, point: mapped, pressure: pressure
                )
                if status == 0 {
                    activeNativeTouchPointers.insert(pointerId)
                    return mapped
                }
                // A full queue is not evidence that the host needs mouse emulation.
                guard status == FL_ERR_UNSUPPORTED, acceptingInput else { return nil }
            }

            // Direct mouse simulation: position cursor accurately, then press left button.
            guard activeMouseSimulatedTouchPointer == nil, !pressedMouseButtons.contains(.left),
                  forwarder.sendMousePosition(
                    x: mapped.referenceX, y: mapped.referenceY,
                    referenceWidth: mapped.referenceWidth, referenceHeight: mapped.referenceHeight
                  ) == 0, acceptingInput,
                  forwarder.sendMouseButton(pressed: true, button: .left) == 0 else { return nil }
            activeMouseSimulatedTouchPointer = pointerId
            pressedMouseButtons.insert(.left)
            return mapped
        }
    }

    @discardableResult
    public func handleTouchMoved(
        pointerId: UInt32,
        to localPoint: CGPoint,
        pressure: Float = 0.0
    ) -> MappedVideoPoint? {
        withSerializedInput {
            guard acceptingInput else { return nil }
            guard let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: true) else {
                return nil
            }

            if activeNativeTouchPointers.contains(pointerId) {
                let status = sendTouchLocked(
                    UInt8(FL_TOUCH_EVENT_MOVE), pointerId: pointerId, point: mapped, pressure: pressure
                )
                guard status == 0 else {
                    activeNativeTouchPointers.remove(pointerId)
                    sendReleaseLocked(.cancelTouch(pointerId))
                    return nil
                }
                return mapped
            }

            if activeMouseSimulatedTouchPointer == pointerId {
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
    }

    @discardableResult
    public func handleTouchEnded(
        pointerId: UInt32,
        at localPoint: CGPoint,
        cancelled: Bool = false
    ) -> MappedVideoPoint? {
        withSerializedInput {
            let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: true)
            let wasNative = activeNativeTouchPointers.remove(pointerId) != nil
            let wasSimMouse = activeMouseSimulatedTouchPointer == pointerId
            if wasSimMouse {
                activeMouseSimulatedTouchPointer = nil
                pressedMouseButtons.remove(.left)
            }
            guard acceptingInput else { return nil }

            if wasNative {
                // Never replay a rejected UP as a click. Cancel the accepted contact first.
                if cancelled || mapped == nil ||
                    sendTouchLocked(UInt8(FL_TOUCH_EVENT_UP), pointerId: pointerId, point: mapped) != 0 {
                    sendReleaseLocked(.cancelTouch(pointerId))
                }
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
                sendReleaseLocked(.mouse(.left))
                return mapped
            }

            return nil
        }
    }

    // MARK: - Pointer & mouse input (macOS / iPadOS external mouse)

    @discardableResult
    public func handlePointerMoved(to localPoint: CGPoint, clampToVideoBounds: Bool = true) -> MappedVideoPoint? {
        withSerializedInput {
            guard acceptingInput else { return nil }
            guard let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: clampToVideoBounds) else {
                return nil
            }
            guard beginPointerActionLocked() else { return nil }
            forwarder.sendMousePosition(
                x: mapped.referenceX,
                y: mapped.referenceY,
                referenceWidth: mapped.referenceWidth,
                referenceHeight: mapped.referenceHeight
            )
            return mapped
        }
    }

    public func handleRelativeMouseMove(delta: CGVector) {
        withSerializedInput {
            guard acceptingInput else { return }
            let mapped = coordinateMapper.mapRelativeDelta(delta)
            let dx = Int16(clamping: Int(mapped.dx.rounded()))
            let dy = Int16(clamping: Int(mapped.dy.rounded()))
            if dx != 0 || dy != 0 {
                guard beginPointerActionLocked() else { return }
                forwarder.sendMouseMove(deltaX: dx, deltaY: dy)
            }
        }
    }

    /// Sends an already-scaled integer relative mouse delta (used by trackpad motion accumulators
    /// that track fractional sub-pixel remainders across touch samples).
    public func handleRawRelativeMouseMove(deltaX: Int16, deltaY: Int16) {
        withSerializedInput {
            guard deltaX != 0 || deltaY != 0, beginPointerActionLocked() else { return }
            forwarder.sendMouseMove(deltaX: deltaX, deltaY: deltaY)
        }
    }

    private func finishTapLocked() {
        guard let button = pendingTap else { return }
        pendingTap = nil
        if pressedMouseButtons.remove(button) != nil {
            sendReleaseLocked(.mouse(button))
        }
    }

    func finishTap() {
        withSerializedInput { finishTapLocked() }
    }

    private func beginPointerActionLocked() -> Bool {
        guard acceptingInput else { return false }
        pointerGeneration &+= 1
        finishTapLocked()
        // A queued button-up must precede movement, or a click becomes a drag.
        return readyForPressLocked() && !deferredReleasePending
    }

    func isLatestPointerAction(_ generation: UInt64) -> Bool {
        serialLock.withLock { acceptingInput && pointerGeneration == generation }
    }

    private func pressMouseLocked(_ button: RemoteMouseButton, at point: CGPoint?) -> Bool {
        guard beginPointerActionLocked(), !pressedMouseButtons.contains(button) else { return false }
        if let point {
            guard let mapped = coordinateMapper.mapPoint(point, clampToVideoBounds: false),
                  forwarder.sendMousePosition(
                    x: mapped.referenceX, y: mapped.referenceY,
                    referenceWidth: mapped.referenceWidth, referenceHeight: mapped.referenceHeight
                  ) == 0, acceptingInput, !deferredReleasePending else { return false }
        }
        guard forwarder.sendMouseButton(pressed: true, button: button) == 0 else { return false }
        pressedMouseButtons.insert(button)
        return acceptingInput && !deferredReleasePending
    }

    /// Keep the button down across game input polls, as on Android. Only
    /// the release is delayed; never send a second position while held.
    @discardableResult
    func tapMouseButton(_ button: RemoteMouseButton, at point: CGPoint? = nil) -> UInt64? {
        withSerializedInput {
            guard pressMouseLocked(button, at: point) else { return nil }
            pendingTap = button
            let generation = pointerGeneration
            scheduleRelease(50) { [weak self] in
                guard let self else { return }
                self.withSerializedInput {
                    guard generation == self.pointerGeneration else { return }
                    self.finishTapLocked()
                }
            }
            return generation
        }
    }

    @discardableResult
    func pressMouseButton(_ button: RemoteMouseButton, at point: CGPoint? = nil) -> Bool {
        withSerializedInput { pressMouseLocked(button, at: point) }
    }

    /// Forwards mouse press/release. Positioned presses falling inside letterbox/pillarbox black bars
    /// are ignored (matching direct-touch behavior), and releases for ignored presses are skipped,
    /// while drags that started inside the video rectangle still release cleanly if dragged out.
    public func handleMouseButton(_ button: RemoteMouseButton, pressed: Bool, at localPoint: CGPoint? = nil) {
        withSerializedInput {
            guard acceptingInput else { return }

            if pressed {
                _ = pressMouseLocked(button, at: localPoint)
            } else {
                if pendingTap == button { pendingTap = nil }
                let wasPressed = pressedMouseButtons.remove(button) != nil
                if let localPoint {
                    guard wasPressed else { return }
                    if let mapped = coordinateMapper.mapPoint(localPoint, clampToVideoBounds: true) {
                        forwarder.sendMousePosition(
                            x: mapped.referenceX, y: mapped.referenceY,
                            referenceWidth: mapped.referenceWidth, referenceHeight: mapped.referenceHeight
                        )
                    }
                }
                sendReleaseLocked(.mouse(button))
            }
        }
    }

    public func handleScroll(vertical: Int16, horizontal: Int16 = 0) {
        withSerializedInput {
            guard vertical != 0 || horizontal != 0, beginPointerActionLocked() else { return }
            if vertical != 0 {
                forwarder.sendHighResScroll(vertical: vertical)
            }
            if horizontal != 0 {
                forwarder.sendHighResHScroll(horizontal: horizontal)
            }
        }
    }

    // MARK: - Keyboard input

    public func handleKey(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers = [], flags: Int8 = 0) {
        withSerializedInput {
            guard acceptingInput else { return }
            if pressed {
                guard readyForPressLocked(),
                      forwarder.sendKeyboardEvent(keyCode: keyCode, pressed: true, modifiers: modifiers, flags: flags) == 0 else { return }
                keySequence &+= 1
                pressedKeys[keyCode] = keySequence
            } else {
                pressedKeys[keyCode] = nil
                sendReleaseLocked(.key(keyCode, modifiers, flags))
            }
        }
    }

    /// Both UIKit keys and virtual controls own only the exact DOWN they
    /// sent. A cancelled gesture can finish after another source claims it.
    func claimKey(_ code: Int16, modifiers: RemoteKeyModifiers) -> UInt64? {
        withSerializedInput {
            guard acceptingInput, pressedKeys[code] == nil, readyForPressLocked(),
                  forwarder.sendKeyboardEvent(keyCode: code, pressed: true, modifiers: modifiers, flags: 0) == 0
            else { return nil }
            keySequence &+= 1
            pressedKeys[code] = keySequence
            return keySequence
        }
    }

    func ownsKey(_ code: Int16, owner: UInt64) -> Bool {
        serialLock.withLock { pressedKeys[code] == owner }
    }

    func releaseKey(_ code: Int16, owner: UInt64, modifiers: RemoteKeyModifiers) {
        withSerializedInput {
            guard pressedKeys[code] == owner else { return }
            pressedKeys[code] = nil
            sendReleaseLocked(.key(code, modifiers, 0))
        }
    }

    public func sendText(_ text: String) {
        withSerializedInput {
            guard acceptingInput, !text.isEmpty else { return }
            forwarder.sendUtf8Text(text)
        }
    }

    // MARK: - Gamepad input

    public func handleGamepad(controllerNumber: Int16, activeGamepadMask: Int16, state: RemoteGamepadState) {
        _ = sendGamepad(controllerNumber: controllerNumber, activeGamepadMask: activeGamepadMask, state: state)
    }

    func sendGamepad(controllerNumber: Int16, activeGamepadMask: Int16, state: RemoteGamepadState) -> Bool {
        withSerializedInput {
            guard acceptingInput, (0..<16).contains(controllerNumber) else { return false }
            if state.isNeutral {
                retryReleasesLocked()
                activeGamepads[controllerNumber] = (activeGamepadMask, .neutral)
                sendReleaseLocked(.gamepad(controllerNumber, activeGamepadMask))
                return true
            }
            guard readyForPressLocked(), forwarder.sendMultiControllerEvent(
                controllerNumber: controllerNumber, activeGamepadMask: activeGamepadMask, state: state
            ) == 0 else {
                // A full snapshot can include both a press and a release.
                // Never replay the press. Neutralize the last accepted state
                // so a rejected partial release cannot leave a button down.
                if let prior = activeGamepads[controllerNumber], !prior.state.isNeutral {
                    activeGamepads[controllerNumber] = (prior.mask, .neutral)
                    sendReleaseLocked(.gamepad(controllerNumber, prior.mask))
                }
                return false
            }
            activeGamepads[controllerNumber] = (activeGamepadMask, state)
            return true
        }
    }

    // MARK: - Focus loss & teardown reset

    /// Releases every currently held mouse button, key, active touch, and non-neutral gamepad state.
    /// Idempotent and strictly serialized with all input forwarding paths.
    public func releaseAllInputs(disableAfterRelease: Bool = false) {
        serialLock.lock()
        defer { serialLock.unlock() }

        resetCount &+= 1
        if disableAfterRelease {
            acceptingInput = false
        }

        if dispatchDepth > 0 {
            // Re-entrant call from inside an active forwarder callback: defer final release to
            // the outermost `withSerializedInput` exit so release is guaranteed to be last.
            deferredReleasePending = true
            return
        }

        performReleaseAllInputsLocked()
    }

    // AppKit may deliver a drag or key-up after a focus change, input reset or new session.
    // Query the existing held state instead of keeping a second copy in the view.
    func isMouseButtonPressed(_ button: RemoteMouseButton) -> Bool {
        serialLock.lock()
        defer { serialLock.unlock() }
        return pressedMouseButtons.contains(button)
    }

    func isKeyPressed(_ keyCode: Int16) -> Bool {
        serialLock.lock()
        defer { serialLock.unlock() }
        return pressedKeys[keyCode] != nil
    }

    /// Inspection helper for diagnostics and unit tests.
    public var hasHeldInputs: Bool {
        serialLock.lock()
        defer { serialLock.unlock() }
        return !pendingReleases.isEmpty ||
            !pressedMouseButtons.isEmpty ||
            !pressedKeys.isEmpty ||
            !activeNativeTouchPointers.isEmpty ||
            activeMouseSimulatedTouchPointer != nil ||
            activeGamepads.values.contains(where: { !$0.state.isNeutral })
    }

    // MARK: - Private serialization helpers

    private func withSerializedInput<R>(_ body: () -> R) -> R {
        serialLock.lock()
        dispatchDepth += 1
        defer {
            dispatchDepth -= 1
            if dispatchDepth == 0 && deferredReleasePending {
                deferredReleasePending = false
                performReleaseAllInputsLocked()
            }
            serialLock.unlock()
        }
        return body()
    }

    // Never replay a press. Give a rejected release priority over the next press,
    // even if focus was lost and no further events arrive from the view.
    private func readyForPressLocked() -> Bool {
        retryReleasesLocked()
        return acceptingInput && pendingReleases.isEmpty
    }

    private func sendReleaseLocked(_ release: Release) {
        let status: Int32
        switch release {
        case let .key(code, modifiers, flags):
            status = forwarder.sendKeyboardEvent(keyCode: code, pressed: false, modifiers: modifiers, flags: flags)
        case let .mouse(button):
            status = forwarder.sendMouseButton(pressed: false, button: button)
        case let .gamepad(number, mask):
            // A detach supersedes an earlier neutral packet for this slot.
            // Retrying its old mask after a successful unplug would reattach it.
            pendingReleases.removeAll {
                if case let .gamepad(other, _) = $0 { return other == number }
                return false
            }
            status = forwarder.sendMultiControllerEvent(controllerNumber: number, activeGamepadMask: mask,
                                                       state: .neutral)
        case let .cancelTouch(pointerId):
            status = sendTouchLocked(UInt8(FL_TOUCH_EVENT_CANCEL), pointerId: pointerId)
        case .cancelAllTouches:
            status = sendTouchLocked(UInt8(FL_TOUCH_EVENT_CANCEL_ALL), pointerId: 0)
        }
        guard status == FL_INPUT_QUEUE_FULL, acceptingInput else { return }
        pendingReleases.append(release)
        guard !retryScheduled else { return }
        retryScheduled = true
        // Capture no packets here. Disabling input drains the session's pending list.
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
            guard let self else { return }
            self.withSerializedInput {
                self.retryScheduled = false
                self.retryReleasesLocked()
            }
        }
    }

    private func retryReleasesLocked() {
        guard !pendingReleases.isEmpty else { return }
        let pending = pendingReleases
        pendingReleases.removeAll()
        for release in pending { sendReleaseLocked(release) }
    }

    private func performReleaseAllInputsLocked() {
        pointerGeneration &+= 1
        pendingTap = nil
        let buttonsToRelease = Array(pressedMouseButtons).sorted { $0.rawValue < $1.rawValue }
        let keysToRelease = pressedKeys.keys.sorted()
        let hadNativeTouches = !activeNativeTouchPointers.isEmpty
        let gamepadsToNeutralize = activeGamepads.filter { !$0.value.state.isNeutral }

        pressedMouseButtons.removeAll()
        pressedKeys.removeAll()
        activeNativeTouchPointers.removeAll()
        activeMouseSimulatedTouchPointer = nil
        for (controller, entry) in gamepadsToNeutralize {
            activeGamepads[controller] = (entry.mask, .neutral)
        }

        retryReleasesLocked()
        for button in buttonsToRelease {
            sendReleaseLocked(.mouse(button))
        }
        for keyCode in keysToRelease {
            sendReleaseLocked(.key(keyCode, [], 0))
        }
        if hadNativeTouches {
            sendReleaseLocked(.cancelAllTouches)
        }
        for (controller, entry) in gamepadsToNeutralize.sorted(by: { $0.key < $1.key }) {
            sendReleaseLocked(.gamepad(controller, entry.mask))
        }
    }
}
