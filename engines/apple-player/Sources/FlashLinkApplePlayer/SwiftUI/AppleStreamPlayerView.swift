// SPDX-License-Identifier: GPL-3.0-only

import AVFoundation
import Foundation
import SwiftUI

#if canImport(UIKit)
import GameController
import UIKit

/// With UIApplicationSupportsIndirectInputEvents, trackpad transforms and
/// scrolls have no touches. Leave direct fingers and button drags alone.
private final class PointerGestureFilter: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive event: UIEvent) -> Bool {
        event.type == (gestureRecognizer is UIPinchGestureRecognizer ? .transform : .scroll)
    }
}

/// UIKit host view hosting `AVSampleBufferDisplayLayer`, updating `VideoCoordinateMapper`
/// on every layout/rotation change, recognizing direct-touch / trackpad / pinch-zoom / scroll
/// gestures via `MobileTouchGestureEngine`, and hosting an IME-safe hidden on-screen keyboard
/// input bridge (`VirtualKeyboardBridge`).
public final class DisplayLayerHostUIView: UIView {
    private let displayLayer: AVSampleBufferDisplayLayer
    private let inputController: AppleInputController?
    private let gestureEngine: MobileTouchGestureEngine?
    private let pointer: ApplePointerAdapter?
    private let pointerGestureFilter = PointerGestureFilter()
    private var lockedMouse: AppleLockedMouse?
    private(set) var requestsPointerLock = false
    private var reportedLock = false
    var onPointerLockChanged: ((_ requested: Bool, _ locked: Bool) -> Void)?
    var pointerHostVisible = false {
        didSet { refreshPointerLock() }
    }
    private let keyboardBridge: VirtualKeyboardBridge?
    private let hardwareKeyboard: AppleHardwareKeyboard?
    var onKeyboardToggle: (() -> Void)?
    var onOpenControls: (() -> Void)?
    var pointerSettings = ApplePointerSettings() {
        didSet {
            guard pointerSettings != oldValue else { return }
            pointer?.settings = pointerSettings
            refreshPointerLock()
        }
    }
    var onTextInputEnded: (() -> Void)?
    var swapCommandAndControl = false {
        didSet { hardwareKeyboard?.swapCommandAndControl = swapCommandAndControl }
    }
    var prioritizeShortcuts = false {
        didSet {
            guard oldValue != prioritizeShortcuts else { return }
            hardwareKeyboard?.reset()
            if isFirstResponder { UIMenuSystem.main.setNeedsRebuild() }
        }
    }
    // Only the mounted full-screen controller opts into first-responder status.
    var forwardHardwareKeyboard = false {
        didSet {
            if oldValue != forwardHardwareKeyboard { updateKeyboardFocus() }
        }
    }
    private let onMappedTouch: ((MappedVideoPoint) -> Void)?
    private let onViewportTransformChanged: ((VideoViewportTransform) -> Void)?
    private let feedbackProxy = GestureFeedbackProxy()

    private var touchPointerIds: [ObjectIdentifier: UInt32] = [:]
    private var nextPointerId: UInt32 = 1
    private var lastBoundsSize: CGSize = .zero
    private var longPressTask: Task<Void, Never>?
    private var keyboardField: RemoteKeyboardInputField?
    private var accessoryBar: RemoteKeyboardAccessoryBar?
    private var focusSuspended = false

    // The player owns its session input gate. This view additionally blocks local
    // gestures and keyboard callbacks while covered or awaiting a visible frame.
    var allowsRemoteInput = true {
        didSet {
            guard oldValue != allowsRemoteInput else { return }
            if !allowsRemoteInput {
                hideOnScreenKeyboard()
                cancelActiveInputs()
            }
            isUserInteractionEnabled = allowsRemoteInput
            updateKeyboardFocus()
            refreshPointerLock()
        }
    }

    public init(
        displayLayer: AVSampleBufferDisplayLayer,
        inputController: AppleInputController? = nil,
        interactionMode: ApplePointerInteractionMode = .directTouch,
        gestureConfiguration: MobileGestureConfiguration = MobileGestureConfiguration(),
        onMappedTouch: ((MappedVideoPoint) -> Void)? = nil,
        onViewportTransformChanged: ((VideoViewportTransform) -> Void)? = nil
    ) {
        self.displayLayer = displayLayer
        self.inputController = inputController
        self.onMappedTouch = onMappedTouch
        self.onViewportTransformChanged = onViewportTransformChanged
        if let inputController {
            let engine = MobileTouchGestureEngine(
                inputController: inputController,
                interactionMode: interactionMode,
                configuration: gestureConfiguration
            )
            self.gestureEngine = engine
            self.pointer = ApplePointerAdapter(input: inputController)
            self.keyboardBridge = VirtualKeyboardBridge(inputController: inputController)
            self.hardwareKeyboard = AppleHardwareKeyboard(inputController: inputController)
        } else {
            self.gestureEngine = nil
            self.pointer = nil
            self.keyboardBridge = nil
            self.hardwareKeyboard = nil
        }

        super.init(frame: .zero)
        backgroundColor = .black
        clipsToBounds = true
        isMultipleTouchEnabled = true
        layer.addSublayer(displayLayer)

        feedbackProxy.owner = self
        gestureEngine?.feedbackDelegate = feedbackProxy
        if pointer != nil { setupPointerInput() }
        setupKeyboardInputIfNeeded()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public var interactionMode: ApplePointerInteractionMode {
        get { gestureEngine?.interactionMode ?? .directTouch }
        set {
            guard gestureEngine?.interactionMode != newValue else { return }
            cancelActiveInputs()
            gestureEngine?.interactionMode = newValue
        }
    }

    public var gestureConfiguration: MobileGestureConfiguration {
        get { gestureEngine?.configuration ?? MobileGestureConfiguration() }
        set { gestureEngine?.configuration = newValue }
    }

    public var viewportTransform: VideoViewportTransform {
        inputController?.coordinateMapper.currentLayout.zoomTransform ?? .identity
    }

    public var isOnScreenKeyboardActive: Bool {
        keyboardField?.isFirstResponder ?? false
    }

    private var acceptsForegroundInput: Bool {
        !focusSuspended && allowsRemoteInput && window?.isKeyWindow == true &&
            window?.windowScene?.activationState == .foregroundActive && inputController?.isInputEnabled == true
    }

    public override var canBecomeFirstResponder: Bool {
        forwardHardwareKeyboard && acceptsForegroundInput && keyboardField?.isEnabled != true
    }

    public override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { hardwareKeyboard?.reset() }
        return resigned
    }

    private func updateKeyboardFocus() {
        if canBecomeFirstResponder {
            if !isFirstResponder { _ = becomeFirstResponder() }
        } else {
            hardwareKeyboard?.reset()
            if isFirstResponder { _ = resignFirstResponder() }
        }
    }

    private func keyModifiers(_ key: UIKey) -> RemoteKeyModifiers {
        let keyModifier = AppleHardwareKeyboard.modifier(usage: Int(key.keyCode.rawValue))
        return keyModifier.union(keyModifiers(key.modifierFlags))
    }

    private func keyModifiers(_ flags: UIKeyModifierFlags) -> RemoteKeyModifiers {
        var modifiers = RemoteKeyModifiers()
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if flags.contains(.control) { modifiers.insert(.ctrl) }
        if flags.contains(.alternate) { modifiers.insert(.alt) }
        if flags.contains(.command) { modifiers.insert(.meta) }
        return modifiers
    }

    public override var keyCommands: [UIKeyCommand]? {
        guard prioritizeShortcuts, canBecomeFirstResponder, isFirstResponder else { return super.keyCommands }
        return priorityCommands
    }

    // Keep normal keys, holds and repeats on the physical presses path. Do
    // not register shortcuts for system app switching or the local panel.
    private lazy var priorityCommands = Self.makePriorityCommands()

    static func makePriorityCommands() -> [UIKeyCommand] {
        var commands: [UIKeyCommand] = []
        func add(_ input: String, _ usage: Int, _ flags: UIKeyModifierFlags) {
            let command = UIKeyCommand(
                title: "", action: #selector(forwardCommand(_:)), input: input,
                modifierFlags: flags, propertyList: usage
            )
            command.wantsPriorityOverSystemBehavior = true
            command.allowsAutomaticMirroring = false
            command.allowsAutomaticLocalization = false
            commands.append(command)
        }
        for mod in [UIKeyModifierFlags.command, .control] {
            for key in "acvxyzfsnwtrpol".utf8 {
                add(String(UnicodeScalar(key)), Int(key - 97) + 4, mod)
            }
            add("z", 0x1D, [mod, .shift])
        }
        for mod in [UIKeyModifierFlags.control, .alternate] {
            add("\t", 0x2B, mod)
            add("\t", 0x2B, [mod, .shift])
        }
        for (arrow, usage) in [(UIKeyCommand.inputLeftArrow, 0x50), (UIKeyCommand.inputRightArrow, 0x4F),
                               (UIKeyCommand.inputDownArrow, 0x51), (UIKeyCommand.inputUpArrow, 0x52)] {
            add(arrow, usage, .shift)
            for mod in [UIKeyModifierFlags.command, .control, .alternate] {
                add(arrow, usage, mod)
                add(arrow, usage, [mod, .shift])
            }
        }
        return commands
    }

    @objc private func forwardCommand(_ command: UIKeyCommand) {
        guard prioritizeShortcuts, canBecomeFirstResponder, isFirstResponder,
              let usage = command.propertyList as? Int else { return }
        hardwareKeyboard?.sendCommand(usage: usage, modifiers: keyModifiers(command.modifierFlags))
    }

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        guard canBecomeFirstResponder, isFirstResponder, let hardwareKeyboard else {
            super.pressesBegan(presses, with: event)
            return
        }
        let keys = presses.compactMap(\.key)
        if let onOpenControls, keys.contains(where: {
            AppleHardwareKeyboard.opensControls(usage: Int($0.keyCode.rawValue), modifiers: keyModifiers($0))
        }) {
            // Resign and unwind any earlier modifier events before the panel
            // takes focus. Consume this chord locally.
            cancelActiveInputs()
            onOpenControls()
            return
        }
        if !keys.isEmpty {
            let current = keys.reduce(into: RemoteKeyModifiers()) { $0.formUnion(keyModifiers($1)) }
            hardwareKeyboard.reconcileModifiers(current)
        }
        var unhandled = presses
        for press in orderedPresses(presses, modifiersFirst: true) {
            guard let key = press.key else { continue }
            if hardwareKeyboard.press(
                id: ObjectIdentifier(press), usage: Int(key.keyCode.rawValue), modifiers: keyModifiers(key)
            ) {
                unhandled.remove(press)
            }
        }
        if !unhandled.isEmpty { super.pressesBegan(unhandled, with: event) }
    }

    public override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = releaseHardwareKeys(presses)
        if !unhandled.isEmpty { super.pressesEnded(unhandled, with: event) }
    }

    public override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let unhandled = releaseHardwareKeys(presses)
        if !unhandled.isEmpty { super.pressesCancelled(unhandled, with: event) }
    }

    private func releaseHardwareKeys(_ presses: Set<UIPress>) -> Set<UIPress> {
        guard let hardwareKeyboard else { return presses }
        var unhandled = presses
        for press in orderedPresses(presses, modifiersFirst: false) {
            if hardwareKeyboard.release(id: ObjectIdentifier(press)) { unhandled.remove(press) }
        }
        return unhandled
    }

    // UIKit delivers a Set. A chord must press modifiers before the main key
    // and lift them last, even when all changes arrive in one event.
    private func orderedPresses(_ presses: Set<UIPress>, modifiersFirst: Bool) -> [UIPress] {
        func isModifier(_ press: UIPress) -> Bool {
            guard let key = press.key else { return false }
            return AppleHardwareKeyboard.isModifier(usage: Int(key.keyCode.rawValue))
        }
        return presses.sorted { left, right in
            let lhs = isModifier(left), rhs = isModifier(right)
            if lhs != rhs { return lhs == modifiersFirst }
            return left.timestamp < right.timestamp
        }
    }

    @discardableResult
    public func showOnScreenKeyboard() -> Bool {
        guard acceptsForegroundInput, let keyboardField else { return false }
        // UIKit owns the whole text editing session, including unmarked
        // hardware input before a Pinyin candidate is created.
        hardwareKeyboard?.reset()
        keyboardField.isEnabled = true
        refreshPointerLock()
        let shown = keyboardField.becomeFirstResponder()
        if !shown {
            keyboardField.isEnabled = false
            updateKeyboardFocus()
            refreshPointerLock()
        }
        accessoryBar?.isUserInteractionEnabled = shown
        return shown
    }

    public func hideOnScreenKeyboard() {
        // Resigning first responder can synchronously commit marked text. Close the
        // field and its separately mounted accessory bar before asking UIKit to resign.
        accessoryBar?.isUserInteractionEnabled = false
        keyboardField?.isEnabled = false
        keyboardField?.resignFirstResponder()
        keyboardField?.text = ""
        keyboardBridge?.releaseLatchedModifiers()
        updateKeyboardFocus()
        refreshPointerLock()
    }

    @discardableResult
    public func resetZoom() -> VideoViewportTransform {
        guard let engine = gestureEngine else { return .identity }
        cancelActiveInputs()
        let reset = engine.resetZoom()
        applyDisplayLayerFrame()
        return reset
    }

    /// Cancels all active touch gestures, releases any sticky keyboard modifiers,
    /// and resets held mouse/key/gamepad inputs on the player.
    public func cancelActiveInputs() {
        cancelLongPressTimer()
        touchPointerIds.removeAll()
        pointer?.cancel()
        hardwareKeyboard?.reset()
        gestureEngine?.cancelAllGestures()
        keyboardBridge?.releaseLatchedModifiers()
        inputController?.releaseAllInputs()
        refreshPointerLock()
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if let window, window !== newWindow {
            NotificationCenter.default.removeObserver(self, name: .GCKeyboardDidDisconnect, object: nil)
            NotificationCenter.default.removeObserver(self, name: .GCMouseDidDisconnect, object: nil)
            NotificationCenter.default.removeObserver(self, name: .GCMouseDidConnect, object: nil)
            NotificationCenter.default.removeObserver(self, name: .GCMouseDidBecomeCurrent, object: nil)
            NotificationCenter.default.removeObserver(self, name: UIPointerLockState.didChangeNotification, object: nil)
            NotificationCenter.default.removeObserver(self, name: UIWindow.didResignKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: UIWindow.didBecomeKeyNotification, object: window)
            NotificationCenter.default.removeObserver(self, name: UIScene.willDeactivateNotification, object: window.windowScene)
            NotificationCenter.default.removeObserver(self, name: UIScene.didActivateNotification, object: window.windowScene)
            focusSuspended = true
            hideOnScreenKeyboard()
            cancelActiveInputs()
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        guard let window, pointer != nil else { return }
        focusSuspended = false
        // A Stage Manager window can lose key status while its scene remains active.
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(keyboardDisconnected),
                           name: .GCKeyboardDidDisconnect, object: nil)
        for name in [Notification.Name.GCMouseDidConnect, .GCMouseDidBecomeCurrent,
                     .GCMouseDidDisconnect, UIPointerLockState.didChangeNotification] {
            center.addObserver(self, selector: #selector(pointerEnvironmentChanged(_:)), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(lostInputFocus(_:)),
                           name: UIWindow.didResignKeyNotification, object: window)
        center.addObserver(self, selector: #selector(regainedInputFocus(_:)),
                           name: UIWindow.didBecomeKeyNotification, object: window)
        if let scene = window.windowScene {
            center.addObserver(self, selector: #selector(lostInputFocus(_:)),
                               name: UIScene.willDeactivateNotification, object: scene)
            center.addObserver(self, selector: #selector(regainedInputFocus(_:)),
                               name: UIScene.didActivateNotification, object: scene)
        }
        updateKeyboardFocus()
        refreshPointerLock()
    }

    // A physical disconnect may never generate pressesEnded/touchesEnded.
    // Keep the virtual keyboard and unrelated input sources intact.
    @objc private func keyboardDisconnected() { hardwareKeyboard?.reset() }
    @objc private func pointerEnvironmentChanged(_ notification: Notification) {
        if notification.name == .GCMouseDidDisconnect { pointer?.cancel() }
        refreshPointerLock()
    }

    private var canRequestLock: Bool {
        pointerSettings.lockPointer && pointerHostVisible && traitCollection.userInterfaceIdiom == .pad &&
            keyboardField?.isEnabled != true && acceptsForegroundInput
    }

    func refreshPointerLock() {
        guard let pointer else { return }
        let mouse = canRequestLock ? (GCMouse.current ?? GCMouse.mice().first)?.mouseInput : nil
        let requested = mouse != nil
        if let mouse, window?.windowScene?.pointerLockState?.isLocked == true {
            if lockedMouse?.owns(mouse) != true {
                lockedMouse?.release()
                lockedMouse = AppleLockedMouse(profile: mouse, pointer: pointer) { [weak self] in
                    guard let self else { return false }
                    return self.canRequestLock && self.touchPointerIds.isEmpty &&
                        self.window?.windowScene?.pointerLockState?.isLocked == true
                }
            }
        } else {
            lockedMouse?.release()
            lockedMouse = nil
        }
        let locked = pointer.isLocked
        guard requested != requestsPointerLock || locked != reportedLock else { return }
        requestsPointerLock = requested
        reportedLock = locked
        onPointerLockChanged?(requested, locked)
    }

    @objc private func lostInputFocus(_ notification: Notification) {
        focusSuspended = true
        hideOnScreenKeyboard()
        cancelActiveInputs()
    }

    @objc private func regainedInputFocus(_ notification: Notification) {
        focusSuspended = false
        updateKeyboardFocus()
        refreshPointerLock()
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let sizeChanged = bounds.size != lastBoundsSize
        // Finish the old gesture in its original coordinate system. UIKit may
        // deliver the final UP after rotation or an iPad window resize.
        if sizeChanged && lastBoundsSize != .zero {
            cancelActiveInputs()
        }
        lastBoundsSize = bounds.size
        let wasZoomed = viewportTransform.isZoomed
        inputController?.coordinateMapper.updateContainerSize(bounds.size, viewportOffset: .zero, originMode: .topLeft)
        if sizeChanged && wasZoomed {
            onViewportTransformChanged?(.identity)
        }
        applyDisplayLayerFrame()
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard acceptsForegroundInput, let gestureEngine else { return }
        if canBecomeFirstResponder && !isFirstResponder { updateKeyboardFocus() }
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            let key = ObjectIdentifier(touch)
            if touch.type == .indirectPointer {
                guard acceptsPointerInput else { continue }
                let buttons = ApplePointerAdapter.buttons(mask: event?.buttonMask.rawValue ?? 0)
                pointer?.begin(key, buttons: buttons, at: touch.location(in: self))
                continue
            }
            // The first contact owns the cursor until it ends. Never let a
            // simulated left drag and a physical button release each other.
            guard pointer?.isTracking != true else { continue }
            pointer?.endScroll()
            pointer?.endPinch()
            pointer?.endHover()
            let pointerId = nextPointerId
            nextPointerId &+= 1
            if nextPointerId == 0 { nextPointerId = 1 }
            touchPointerIds[key] = pointerId

            let loc = touch.location(in: self)
            gestureEngine.touchBegan(id: pointerId, at: loc, timestamp: touch.timestamp)
        }
        syncLongPressTimer()
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard acceptsForegroundInput, let gestureEngine else { return }
        var sampleTime: TimeInterval = 0
        var updates: [(id: UInt32, point: CGPoint)] = []
        updates.reserveCapacity(touches.count)
        for touch in touches {
            let key = ObjectIdentifier(touch)
            if touch.type == .indirectPointer {
                if acceptsPointerInput {
                    let buttons = event.map { ApplePointerAdapter.buttons(mask: $0.buttonMask.rawValue) }
                    pointer?.move(key, to: touch.location(in: self), buttons: buttons)
                }
                continue
            }
            guard let pointerId = touchPointerIds[key] else { continue }
            updates.append((id: pointerId, point: touch.location(in: self)))
            sampleTime = max(sampleTime, touch.timestamp)
        }
        guard !updates.isEmpty else { return }
        gestureEngine.touchesMoved(updates, timestamp: sampleTime)
        syncLongPressTimer()
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: false)
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        finishTouches(touches, cancelled: true)
    }

    private func finishTouches(_ touches: Set<UITouch>, cancelled: Bool) {
        guard allowsRemoteInput, let gestureEngine else { return }
        let abort = cancelled || !acceptsForegroundInput
        for touch in touches.sorted(by: { $0.timestamp < $1.timestamp }) {
            let key = ObjectIdentifier(touch)
            if touch.type == .indirectPointer {
                let point: CGPoint? = abort || !acceptsPointerInput ? nil : touch.location(in: self)
                pointer?.end(key, at: point)
                continue
            }
            guard let pointerId = touchPointerIds.removeValue(forKey: key) else { continue }
            let loc = touch.location(in: self)
            if abort {
                gestureEngine.touchCancelled(id: pointerId, at: loc, timestamp: touch.timestamp)
            } else {
                gestureEngine.touchEnded(id: pointerId, at: loc, timestamp: touch.timestamp)
            }
        }
        syncLongPressTimer()
    }

    private var acceptsPointerInput: Bool {
        acceptsForegroundInput && touchPointerIds.isEmpty && pointer?.isLocked != true
    }

    private func setupPointerInput() {
        let hover = UIHoverGestureRecognizer(target: self, action: #selector(pointerHovered(_:)))
        hover.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]
        hover.cancelsTouchesInView = false
        addGestureRecognizer(hover)

        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pointerPinched(_:)))
        pinch.delegate = pointerGestureFilter
        pinch.cancelsTouchesInView = false
        addGestureRecognizer(pinch)

        for type in [UIScrollTypeMask.continuous, .discrete] {
            let pan = UIPanGestureRecognizer(target: self, action: #selector(pointerScrolled(_:)))
            pan.delegate = pointerGestureFilter
            pan.allowedScrollTypesMask = type
            pan.cancelsTouchesInView = false
            addGestureRecognizer(pan)
        }
    }

    @objc private func pointerPinched(_ gesture: UIPinchGestureRecognizer) {
        guard let pointer else { return }
        guard acceptsPointerInput else { pointer.endPinch(); return }
        switch gesture.state {
        case .began, .changed, .ended:
            let point = gesture.location(in: self)
            if gesture.state == .began { pointer.beginPinch(at: point) }
            if let next = pointer.pinch(to: point, factor: gesture.scale, maxScale: gestureConfiguration.maxZoomScale) {
                handleViewportUpdate(next)
            }
            gesture.scale = 1
            if gesture.state == .ended { pointer.endPinch() }
        default:
            pointer.endPinch()
        }
    }

    @objc private func pointerHovered(_ gesture: UIHoverGestureRecognizer) {
        if gesture.state != .changed { pointer?.endHover() }
        guard acceptsPointerInput, gesture.buttonMask.isEmpty,
              gesture.state == .began || gesture.state == .changed else { return }
        pointer?.hover(at: gesture.location(in: self))
    }

    @objc private func pointerScrolled(_ gesture: UIPanGestureRecognizer) {
        guard let pointer else { return }
        guard acceptsPointerInput else { pointer.endScroll(); return }
        switch gesture.state {
        case .began, .changed, .ended:
            // A scroll event has no UITouch. Use the gesture's location, never
            // location(ofTouch:in:), and consume each translation only once.
            let discrete = gesture.allowedScrollTypesMask == .discrete
            if gesture.state == .began {
                pointer.beginScroll(at: gesture.location(in: self), continuous: !discrete)
            }
            let delta = gesture.translation(in: self)
            gesture.setTranslation(.zero, in: self)
            if let next = pointer.scroll(by: delta, discrete: discrete, configuration: gestureConfiguration) {
                handleViewportUpdate(next)
            }
            if gesture.state == .ended { pointer.endScroll() }
        default:
            pointer.endScroll()
        }
    }

    private func setupKeyboardInputIfNeeded() {
        guard let keyboardBridge else { return }
        let field = RemoteKeyboardInputField(bridge: keyboardBridge)
        field.onEndEditing = { [weak self] in
            guard let self else { return }
            self.accessoryBar?.isUserInteractionEnabled = false
            // Resigning and changing the SwiftUI binding may be synchronous.
            // Ignore a delayed dismissal if a new edit has already begun.
            Task { @MainActor [weak self] in
                guard let self, !self.isOnScreenKeyboardActive else { return }
                self.keyboardField?.isEnabled = false
                self.onTextInputEnded?()
                self.updateKeyboardFocus()
                self.refreshPointerLock()
            }
        }
        let bar = RemoteKeyboardAccessoryBar(
            bridge: keyboardBridge,
            onDismiss: { [weak self] in
                self?.hideOnScreenKeyboard()
            }
        )
        field.inputAccessoryView = bar
        keyboardBridge.setModifierChangeHandler { [weak bar] modifiers in
            Task { @MainActor [weak bar] in
                bar?.updateLatchedModifiers(modifiers)
            }
        }
        addSubview(field)
        self.keyboardField = field
        self.accessoryBar = bar
    }

    private func applyDisplayLayerFrame() {
        let targetFrame: CGRect
        if let mapper = inputController?.coordinateMapper,
           mapper.currentLayout.zoomTransform.isZoomed,
           mapper.videoDisplayRect.width > 0,
           mapper.videoDisplayRect.height > 0 {
            targetFrame = mapper.videoDisplayRect
        } else {
            targetFrame = bounds
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = targetFrame
        CATransaction.commit()
    }

    private func syncLongPressTimer() {
        cancelLongPressTimer()
        guard allowsRemoteInput, let deadline = gestureEngine?.pendingLongPressDeadline else { return }
        let delay = max(0, deadline - ProcessInfo.processInfo.systemUptime)
        longPressTask = Task { @MainActor [weak self] in
            if delay > 0 {
                try? await Task.sleep(nanoseconds: UInt64((delay * 1_000_000_000).rounded()))
            }
            guard !Task.isCancelled, let self, self.acceptsForegroundInput else { return }
            self.gestureEngine?.checkLongPress(at: ProcessInfo.processInfo.systemUptime)
            self.syncLongPressTimer()
        }
    }

    private func cancelLongPressTimer() {
        longPressTask?.cancel()
        longPressTask = nil
    }

    fileprivate func handleViewportUpdate(_ transform: VideoViewportTransform) {
        applyDisplayLayerFrame()
        onViewportTransformChanged?(transform)
    }

    fileprivate func handleLongPressFeedback() {
        let generator = UIImpactFeedbackGenerator(style: .medium)
        generator.impactOccurred()
    }

    fileprivate func handleMappedPoint(_ point: MappedVideoPoint) {
        onMappedTouch?(point)
    }

    private final class GestureFeedbackProxy: MobileGestureFeedbackDelegate {
        weak var owner: DisplayLayerHostUIView?

        func mobileGestureDidRequestKeyboardToggle() {
            let target = owner
            MainActor.assumeIsolated {
                guard let target, target.acceptsForegroundInput else { return }
                target.onKeyboardToggle?()
            }
        }

        func mobileGestureDidUpdateViewport(_ transform: VideoViewportTransform) {
            let target = owner
            MainActor.assumeIsolated {
                target?.handleViewportUpdate(transform)
            }
        }

        func mobileGestureDidTriggerLongPressFeedback() {
            let target = owner
            MainActor.assumeIsolated {
                target?.handleLongPressFeedback()
            }
        }

        func mobileGestureDidMapPoint(_ point: MappedVideoPoint) {
            let target = owner
            MainActor.assumeIsolated {
                target?.handleMappedPoint(point)
            }
        }
    }
}

public struct AppleVideoDisplayView: UIViewRepresentable {
    public let presenter: AVSampleBufferDisplayLayerPresenter
    public let inputController: AppleInputController?
    public let interactionMode: ApplePointerInteractionMode
    public let gestureConfiguration: MobileGestureConfiguration
    public let onMappedTouch: ((MappedVideoPoint) -> Void)?
    public let onViewportTransformChanged: ((VideoViewportTransform) -> Void)?

    public init(
        presenter: AVSampleBufferDisplayLayerPresenter,
        inputController: AppleInputController? = nil,
        interactionMode: ApplePointerInteractionMode = .directTouch,
        gestureConfiguration: MobileGestureConfiguration = MobileGestureConfiguration(),
        onMappedTouch: ((MappedVideoPoint) -> Void)? = nil,
        onViewportTransformChanged: ((VideoViewportTransform) -> Void)? = nil
    ) {
        self.presenter = presenter
        self.inputController = inputController
        self.interactionMode = interactionMode
        self.gestureConfiguration = gestureConfiguration
        self.onMappedTouch = onMappedTouch
        self.onViewportTransformChanged = onViewportTransformChanged
    }

    public func makeUIView(context: Context) -> DisplayLayerHostUIView {
        DisplayLayerHostUIView(
            displayLayer: presenter.displayLayer,
            inputController: inputController,
            interactionMode: interactionMode,
            gestureConfiguration: gestureConfiguration,
            onMappedTouch: onMappedTouch,
            onViewportTransformChanged: onViewportTransformChanged
        )
    }

    public func updateUIView(_ uiView: DisplayLayerHostUIView, context: Context) {
        if uiView.interactionMode != interactionMode {
            uiView.interactionMode = interactionMode
        }
        if uiView.gestureConfiguration != gestureConfiguration {
            uiView.gestureConfiguration = gestureConfiguration
        }
        uiView.setNeedsLayout()
    }
}

#elseif canImport(AppKit)
import AppKit
import Carbon.HIToolbox

/// AppKit host view attaching `AVSampleBufferDisplayLayer`, updating `VideoCoordinateMapper`
/// on window resize, forwarding keyboard and mouse events, and releasing held inputs on focus loss.
public final class DisplayLayerHostNSView: NSView {
    private let displayLayer: AVSampleBufferDisplayLayer
    private let inputController: AppleInputController?
    private let onMappedTouch: ((MappedVideoPoint) -> Void)?
    private var trackingArea: NSTrackingArea?
    nonisolated(unsafe) private var windowResignObserver: NSObjectProtocol?

    public init(
        displayLayer: AVSampleBufferDisplayLayer,
        inputController: AppleInputController? = nil,
        onMappedTouch: ((MappedVideoPoint) -> Void)? = nil
    ) {
        self.displayLayer = displayLayer
        self.inputController = inputController
        self.onMappedTouch = onMappedTouch
        super.init(frame: .zero)
        wantsLayer = true
        // Use AppKit's backing layer so the presenter can identify the owning view and window.
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.addSublayer(displayLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    deinit {
        if let obs = windowResignObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    public override var acceptsFirstResponder: Bool { true }

    public override func resignFirstResponder() -> Bool {
        guard super.resignFirstResponder() else { return false }
        inputController?.releaseAllInputs()
        return true
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let obs = windowResignObserver {
            NotificationCenter.default.removeObserver(obs)
            windowResignObserver = nil
            inputController?.releaseAllInputs()
        }
        if let window {
            windowResignObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.inputController?.releaseAllInputs()
            }
        }
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.activeInKeyWindow, .mouseMoved, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    public override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        displayLayer.frame = bounds
        CATransaction.commit()
        inputController?.coordinateMapper.updateContainerSize(bounds.size, viewportOffset: .zero, originMode: .bottomLeft)
    }

    private var hasKeyboardFocus: Bool {
        window?.isKeyWindow == true && window?.firstResponder === self
    }

    public override func keyDown(with event: NSEvent) {
        guard hasKeyboardFocus else { return }
        guard let inputController, inputController.isInputEnabled,
              !event.modifierFlags.contains(.command),
              let key = MacKeyboard.remoteKey(event.keyCode) else {
            super.keyDown(with: event)
            return
        }
        // The host repeats held keys. Never restart a held key from a repeat after focus loss.
        guard !event.isARepeat, !inputController.isKeyPressed(key) else { return }
        inputController.handleKey(keyCode: key, pressed: true, modifiers: MacKeyboard.modifiers(event.modifierFlags))
    }

    public override func keyUp(with event: NSEvent) {
        // Decide ownership on press. Command may have changed while this key was down.
        guard let inputController, let key = MacKeyboard.remoteKey(event.keyCode),
              inputController.isKeyPressed(key) else {
            super.keyUp(with: event)
            return
        }
        inputController.handleKey(keyCode: key, pressed: false, modifiers: MacKeyboard.modifiers(event.modifierFlags))
    }

    public override func flagsChanged(with event: NSEvent) {
        guard hasKeyboardFocus, let inputController, inputController.isInputEnabled else { return }
        if event.modifierFlags.contains(.command) {
            // AppKit can consume key-up as part of a menu shortcut.
            inputController.releaseAllInputs()
            return
        }
        guard let key = MacKeyboard.remoteKey(event.keyCode) else { return }
        let modifiers = MacKeyboard.modifiers(event.modifierFlags)
        // Caps Lock reports latch transitions instead of separate physical down/up events.
        if Int(event.keyCode) == kVK_CapsLock {
            inputController.handleKey(keyCode: key, pressed: true, modifiers: modifiers)
            inputController.handleKey(keyCode: key, pressed: false, modifiers: modifiers)
            return
        }
        let held = inputController.isKeyPressed(key)
        guard let pressed = MacKeyboard.modifierPressed(event, wasPressed: held), pressed != held else { return }
        inputController.handleKey(keyCode: key, pressed: pressed, modifiers: modifiers)
    }

    public override func mouseMoved(with event: NSEvent) {
        guard window?.isKeyWindow == true else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let mapped = inputController?.handlePointerMoved(to: point, clampToVideoBounds: false) {
            onMappedTouch?(mapped)
        }
    }

    public override func mouseDown(with event: NSEvent) { press(.left, event) }
    public override func mouseDragged(with event: NSEvent) { drag(.left, event) }
    public override func mouseUp(with event: NSEvent) { release(.left, event) }

    public override func rightMouseDown(with event: NSEvent) { press(.right, event) }
    public override func rightMouseDragged(with event: NSEvent) { drag(.right, event) }
    public override func rightMouseUp(with event: NSEvent) { release(.right, event) }

    public override func otherMouseDown(with event: NSEvent) { press(otherButton(event), event) }
    public override func otherMouseDragged(with event: NSEvent) { drag(otherButton(event), event) }
    public override func otherMouseUp(with event: NSEvent) { release(otherButton(event), event) }

    private func otherButton(_ event: NSEvent) -> RemoteMouseButton? {
        switch event.buttonNumber {
        case 2: return .middle
        case 3: return .x1
        case 4: return .x2
        default: return nil
        }
    }

    private func press(_ button: RemoteMouseButton?, _ event: NSEvent) {
        guard let button, let inputController, let window, window.isKeyWindow,
              window.makeFirstResponder(self) else { return }
        let point = convert(event.locationInWindow, from: nil)
        inputController.handleMouseButton(button, pressed: true, at: point)
        if inputController.isMouseButtonPressed(button),
           let mapped = inputController.coordinateMapper.mapPoint(point, clampToVideoBounds: false) {
            onMappedTouch?(mapped)
        }
    }

    private func drag(_ button: RemoteMouseButton?, _ event: NSEvent) {
        guard let button, let inputController, inputController.isMouseButtonPressed(button) else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let mapped = inputController.handlePointerMoved(to: point, clampToVideoBounds: true) {
            onMappedTouch?(mapped)
        }
    }

    private func release(_ button: RemoteMouseButton?, _ event: NSEvent) {
        guard let button else { return }
        inputController?.handleMouseButton(button, pressed: false, at: convert(event.locationInWindow, from: nil))
    }

    public override func scrollWheel(with event: NSEvent) {
        // AppKit also sends scroll events to inactive windows. Do not control a background host.
        guard window?.isKeyWindow == true, let inputController else { return }
        let scale: CGFloat = event.hasPreciseScrollingDeltas ? 12 : 120
        let vertical = Int16(clamping: Int((event.scrollingDeltaY * scale).rounded()))
        let horizontal = Int16(clamping: Int((-event.scrollingDeltaX * scale).rounded()))
        let point = convert(event.locationInWindow, from: nil)
        guard vertical != 0 || horizontal != 0,
              let mapped = inputController.handlePointerMoved(to: point, clampToVideoBounds: false) else { return }
        inputController.handleScroll(vertical: vertical, horizontal: horizontal)
        onMappedTouch?(mapped)
    }
}

public struct AppleVideoDisplayView: NSViewRepresentable {
    public let presenter: AVSampleBufferDisplayLayerPresenter
    public let inputController: AppleInputController?
    public let onMappedTouch: ((MappedVideoPoint) -> Void)?

    public init(
        presenter: AVSampleBufferDisplayLayerPresenter,
        inputController: AppleInputController? = nil,
        onMappedTouch: ((MappedVideoPoint) -> Void)? = nil
    ) {
        self.presenter = presenter
        self.inputController = inputController
        self.onMappedTouch = onMappedTouch
    }

    public func makeNSView(context: Context) -> DisplayLayerHostNSView {
        DisplayLayerHostNSView(
            displayLayer: presenter.displayLayer,
            inputController: inputController,
            onMappedTouch: onMappedTouch
        )
    }

    public func updateNSView(_ nsView: DisplayLayerHostNSView, context: Context) {
        nsView.needsLayout = true
    }
}
#endif

/// Observable state wrapper for the PR 1 + PR 2 test harness on iPhone, iPad, and macOS.
@MainActor
public final class AppleStreamPlayerTestModel: ObservableObject {
    @Published public var address = ""
    @Published public var appVersion = AppleStreamLaunchParameters.defaultSunshineAppVersion
    @Published public var rtspSessionURL = ""
    @Published public var rikeyHex = ""
    @Published public var rikeyIdText = "1"
    @Published public var portOffsetText = "0"
    @Published public var widthText = "1920"
    @Published public var heightText = "1080"
    @Published public var fpsText = "60"
    @Published public var bitrateText = "20000"
    @Published public var codec: AppleVideoCodec = .h264
    @Published public var isAudioMuted = false

    @Published public private(set) var statusText = "空闲"
    @Published public private(set) var attemptId: UInt64 = 0
    @Published public private(set) var connectionElapsedMs: Double?
    @Published public private(set) var firstDecodeElapsedMs: Double?
    @Published public private(set) var firstEnqueueElapsedMs: Double?
    @Published public private(set) var firstPresentElapsedMs: Double?
    @Published public private(set) var hardwareAccelerated: Bool?
    @Published public private(set) var videoDimensionsText = "-"
    @Published public private(set) var lastInputSummary = "-"
    @Published public private(set) var lastErrorText: String?
    @Published public private(set) var isRunning = false

    public let presenter: AVSampleBufferDisplayLayerPresenter
    private let player: AppleStreamPlayer
    private var nextAttemptId: UInt64 = 1

    public convenience init() {
        let presenter = AVSampleBufferDisplayLayerPresenter()
        self.init(player: AppleStreamPlayer(presenter: presenter), presenter: presenter)
    }

    internal init(player: AppleStreamPlayer, presenter: AVSampleBufferDisplayLayerPresenter) {
        self.presenter = presenter
        self.player = player
        self.player.setEventHandler { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handle(event)
            }
        }
    }

    public var inputController: AppleInputController {
        player.inputController
    }

    public var audioDiagnostics: AudioDiagnosticsSnapshot {
        player.audioDiagnostics
    }

    public func toggleMute() {
        isAudioMuted.toggle()
        player.setAudioMuted(isAudioMuted)
    }

    public func handleFocusLost() {
        player.handleFocusLost()
    }

    public func handleDidEnterBackground() {
        player.handleDidEnterBackground()
    }

    public func handleWillEnterForeground() {
        player.handleWillEnterForeground()
    }

    public func recordMappedInput(_ mapped: MappedVideoPoint) {
        lastInputSummary = String(
            format: "norm=(%.3f,%.3f) ref=(%d,%d/%dx%d) in=%@",
            mapped.normalizedX,
            mapped.normalizedY,
            mapped.referenceX,
            mapped.referenceY,
            mapped.referenceWidth,
            mapped.referenceHeight,
            mapped.isInsideVideoRect ? "Y" : "N"
        )
    }

    public func connect() {
        lastErrorText = nil
        connectionElapsedMs = nil
        firstDecodeElapsedMs = nil
        firstEnqueueElapsedMs = nil
        firstPresentElapsedMs = nil
        hardwareAccelerated = nil
        videoDimensionsText = "-"

        guard let aesKey = AppleStreamLaunchParameters.decodeHex16(rikeyHex) else {
            lastErrorText = "rikey 必须是 32 位十六进制字符串（16 字节 AES 密钥）。"
            return
        }
        guard let rikeyId = UInt32(rikeyIdText.trimmingCharacters(in: .whitespaces)) else {
            lastErrorText = "rikeyid 必须是无符号 32 位整数。"
            return
        }

        let currentAttempt = nextAttemptId
        nextAttemptId &+= 1
        attemptId = currentAttempt

        let resolvedAppVersion = appVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        let params = AppleStreamLaunchParameters(
            attemptId: currentAttempt,
            address: address.trimmingCharacters(in: .whitespacesAndNewlines),
            appVersion: resolvedAppVersion.isEmpty
                ? AppleStreamLaunchParameters.defaultSunshineAppVersion
                : resolvedAppVersion,
            rtspSessionURL: rtspSessionURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : rtspSessionURL.trimmingCharacters(in: .whitespacesAndNewlines),
            portOffset: Int32(portOffsetText) ?? 0,
            width: Int32(widthText) ?? 1920,
            height: Int32(heightText) ?? 1080,
            fps: Int32(fpsText) ?? 60,
            bitrateKbps: Int32(bitrateText) ?? 20_000,
            codec: codec,
            remoteInputAesKey: aesKey,
            remoteInputAesIv: AppleStreamLaunchParameters.makeAesIv(rikeyId: rikeyId)
        )

        do {
            player.setAudioMuted(isAudioMuted)
            try player.start(with: params)
            isRunning = true
            statusText = "正在建立串流（尝试 #\(currentAttempt)）..."
        } catch {
            lastErrorText = "\(error)"
            statusText = "启动参数无效或已有活动会话"
        }
    }

    public func disconnect() {
        statusText = "正在断开..."
        player.stop()
    }

    internal func handle(_ event: PlayerEvent) {
        guard event.attemptId == attemptId else { return }

        switch event {
        case let .stageStarting(_, _, stageName, _, _):
            statusText = "建流阶段：\(stageName)"
        case let .connectionStarted(_, elapsedMs, _):
            connectionElapsedMs = elapsedMs
            statusText = "已建流，等待首帧..."
        case let .firstFrameDecoded(_, width, height, hw, elapsedMs, _):
            firstDecodeElapsedMs = elapsedMs
            hardwareAccelerated = hw
            videoDimensionsText = "\(width)x\(height)"
            statusText = "首帧已解码，等待入队与上屏..."
        case let .firstFrameEnqueued(_, width, height, elapsedMs, _):
            firstEnqueueElapsedMs = elapsedMs
            videoDimensionsText = "\(width)x\(height)"
            if firstPresentElapsedMs == nil {
                statusText = "首帧已入队，等待上屏呈现..."
            }
        case let .firstFramePresented(_, width, height, elapsedMs, _):
            firstPresentElapsedMs = elapsedMs
            videoDimensionsText = "\(width)x\(height)"
            statusText = "播放中"
        case let .videoSizeChanged(_, width, height, _):
            videoDimensionsText = "\(width)x\(height)"
        case .backgroundSuspended:
            statusText = "后台已挂起"
        case let .foregroundResumed(_, requestedIDR, _):
            statusText = requestedIDR ? "前台恢复，等待关键帧..." : "前台已恢复"
        case let .foregroundFirstFramePresented(_, width, height, _):
            videoDimensionsText = "\(width)x\(height)"
            statusText = "播放中"
        case let .failed(_, failure, _):
            let kindLabel: String
            switch failure.category {
            case .noVideoTraffic:
                kindLabel = "[无视频包]"
            case .noCompleteVideoFrame:
                kindLabel = "[无完整关键帧]"
            case .firstFrameDecodeFailed, .localDecodeFailed:
                kindLabel = "[本地解码失败]"
            case .connectionFailed:
                kindLabel = "[建流失败]"
            case .streamInterrupted:
                kindLabel = "[播放中断]"
            case .wanTransportLost:
                kindLabel = "[远程连接中断]"
            case .wanChannelEnded:
                kindLabel = "[远程通道关闭]"
            case .directPathDegraded:
                kindLabel = "[直连持续丢帧]"
            case .remoteGracefulTermination:
                kindLabel = "[远端结束]"
            }
            lastErrorText = "\(kindLabel) \(failure.message)"
        case let .stopped(_, reason, _, _):
            isRunning = false
            switch reason {
            case .userClosed:
                statusText = "已主动断开"
            case .cancelledDuringStartup:
                statusText = "启动中已取消"
            case .remoteClosed:
                statusText = "远端已关闭"
            case .failed:
                statusText = "已停止（失败）"
            }
        case .diagnosticLog:
            break
        }
    }
}

/// Minimal SwiftUI test view ready to drop into an iPhone, iPad, or macOS app target
/// for PR 1 + PR 2 verification (video first-frame, Opus stereo audio, and touch/mouse mapping).
public struct AppleStreamPlayerTestView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var model = AppleStreamPlayerTestModel()

    public init() {}

    public var body: some View {
        VStack(spacing: 12) {
            ZStack(alignment: .topLeading) {
                AppleVideoDisplayView(
                    presenter: model.presenter,
                    inputController: model.inputController,
                    onMappedTouch: { mapped in
                        Task { @MainActor in
                            model.recordMappedInput(mapped)
                        }
                    }
                )
                .frame(minHeight: 240)
                .clipShape(RoundedRectangle(cornerRadius: 8))

                VStack(alignment: .leading, spacing: 4) {
                    Text(model.statusText)
                        .font(.caption.bold())
                    Text(metricsSummary)
                        .font(.caption2.monospaced())
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        Text("audio: \(audioSummary)")
                            .font(.caption2.monospaced())
                    }
                    Text("input: \(model.lastInputSummary)")
                        .font(.caption2.monospaced())
                    if let err = model.lastErrorText {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(.red)
                    }
                }
                .padding(8)
                .background(.black.opacity(0.65))
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(8)
                .allowsHitTesting(false)
            }

            if !model.isRunning {
                Form {
                    TextField("主机地址 (IPv4/Host)", text: $model.address)
                    TextField("appversion (默认 7.1.431.-1)", text: $model.appVersion)
                    TextField("RTSP Session URL (可选)", text: $model.rtspSessionURL)
                    TextField("rikey (32 位 Hex)", text: $model.rikeyHex)
                    HStack {
                        TextField("rikeyid", text: $model.rikeyIdText)
                        TextField("端口偏移", text: $model.portOffsetText)
                    }
                    HStack {
                        TextField("宽", text: $model.widthText)
                        TextField("高", text: $model.heightText)
                        TextField("FPS", text: $model.fpsText)
                        TextField("码率 kbps", text: $model.bitrateText)
                    }
                    Picker("编码", selection: $model.codec) {
                        Text("H.264").tag(AppleVideoCodec.h264)
                        Text("HEVC").tag(AppleVideoCodec.hevc)
                    }
                    .pickerStyle(.segmented)
                }
            }

            HStack(spacing: 12) {
                if model.isRunning {
                    Button(model.isAudioMuted ? "取消静音" : "静音") {
                        model.toggleMute()
                    }
                    .buttonStyle(.bordered)

                    Button("断开", role: .destructive) {
                        model.disconnect()
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button("连接并验证音视频与触控") {
                        model.connect()
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding()
        .modifier(ScenePhaseChangeObserver(scenePhase: scenePhase) { newPhase in
            switch newPhase {
            case .background:
                model.handleDidEnterBackground()
            case .inactive:
                model.handleFocusLost()
            case .active:
                model.handleWillEnterForeground()
            @unknown default:
                model.handleFocusLost()
            }
        })
    }

    private var metricsSummary: String {
        let conn = model.connectionElapsedMs.map { String(format: "%.1fms", $0) } ?? "-"
        let dec = model.firstDecodeElapsedMs.map { String(format: "%.1fms", $0) } ?? "-"
        let enq = model.firstEnqueueElapsedMs.map { String(format: "%.1fms", $0) } ?? "-"
        let pres = model.firstPresentElapsedMs.map { String(format: "%.1fms", $0) } ?? "-"
        let hw: String
        switch model.hardwareAccelerated {
        case .some(true): hw = "HW"
        case .some(false): hw = "SW"
        case .none: hw = "unknown"
        }
        return "attempt=#\(model.attemptId) size=\(model.videoDimensionsText) dec=\(hw) | conn=\(conn) decode=\(dec) enqueue=\(enq) present=\(pres)"
    }

    private var audioSummary: String {
        let diag = model.audioDiagnostics
        guard diag.sampleRate > 0 else { return "—" }
        let muteTag = diag.isMuted ? "muted" : "vol=\(Int((diag.volume * 100).rounded()))%"
        return "\(diag.sampleRate)Hz/\(diag.channelCount)ch pkt=\(diag.decodedPackets) pcm=\(diag.renderedFrames) underrun=\(diag.underrunInterruptions) int=\(diag.systemInterruptions) route=\(diag.routeChanges) \(muteTag)"
    }
}

private struct ScenePhaseChangeObserver: ViewModifier {
    let scenePhase: ScenePhase
    let action: (ScenePhase) -> Void

    func body(content: Content) -> some View {
        if #available(iOS 17.0, macOS 14.0, *) {
            content.onChange(of: scenePhase) { _, newValue in
                action(newValue)
            }
        } else {
            content.onChange(of: scenePhase, perform: action)
        }
    }
}
