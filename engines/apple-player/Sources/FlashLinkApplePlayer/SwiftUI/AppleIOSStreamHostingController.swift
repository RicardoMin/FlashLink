// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
import Foundation
import SwiftUI

/// Presentation and system-gesture policy for full-screen iOS / iPadOS streaming containers.
public struct AppleStreamHostingConfiguration: Sendable, Equatable {
    /// Request landscape orientation while streaming on iPhone; iPad always keeps `.all`
    /// so Split View and Stage Manager remain supported.
    public var prefersLandscapeOnPhone: Bool
    /// Defer system edge gestures (Control Center / Notification Center / Home swipe) on first swipe.
    public var deferSystemEdges: Bool
    /// Auto-hide the bottom Home Indicator during active desktop streaming.
    public var autoHideHomeIndicator: Bool
    /// Prevent the display from dimming/locking while streaming is mounted.
    public var keepScreenAwake: Bool
    /// Constrain the video container to `safeAreaLayoutGuide` instead of edge-to-edge full screen.
    public var respectSafeAreaForVideo: Bool
    public var initialInteractionMode: ApplePointerInteractionMode
    public var gestureConfiguration: MobileGestureConfiguration
    /// Opt in to forwarding physical key positions while the video has focus.
    public var forwardHardwareKeyboard: Bool
    /// Let the focused stream handle common editing and navigation chords before UIKit.
    public var prioritizeShortcuts: Bool
    /// Only affects hardware input. The on-screen PC keyboard keeps Windows positions.
    public var swapCommandAndControl: Bool
    public var pointerSettings: ApplePointerSettings

    public init(
        prefersLandscapeOnPhone: Bool = true,
        deferSystemEdges: Bool = true,
        autoHideHomeIndicator: Bool = true,
        keepScreenAwake: Bool = true,
        respectSafeAreaForVideo: Bool = false,
        initialInteractionMode: ApplePointerInteractionMode = .directTouch,
        gestureConfiguration: MobileGestureConfiguration = MobileGestureConfiguration(),
        forwardHardwareKeyboard: Bool = false,
        prioritizeShortcuts: Bool = false,
        swapCommandAndControl: Bool = false,
        pointerSettings: ApplePointerSettings = ApplePointerSettings()
    ) {
        self.prefersLandscapeOnPhone = prefersLandscapeOnPhone
        self.deferSystemEdges = deferSystemEdges
        self.autoHideHomeIndicator = autoHideHomeIndicator
        self.keepScreenAwake = keepScreenAwake
        self.respectSafeAreaForVideo = respectSafeAreaForVideo
        self.initialInteractionMode = initialInteractionMode
        self.gestureConfiguration = gestureConfiguration
        self.forwardHardwareKeyboard = forwardHardwareKeyboard
        self.prioritizeShortcuts = prioritizeShortcuts
        self.swapCommandAndControl = swapCommandAndControl
        self.pointerSettings = pointerSettings
    }
}

#if canImport(UIKit)
import UIKit

/// Hidden IME-safe text field forwarding committed text (English, CJK Pinyin, emoji) and
/// empty-buffer Backspace/Return keystrokes to `VirtualKeyboardBridge`.
internal final class RemoteKeyboardInputField: UITextField, UITextFieldDelegate {
    private let bridge: VirtualKeyboardBridge
    var onEndEditing: (() -> Void)?

    init(bridge: VirtualKeyboardBridge) {
        self.bridge = bridge
        super.init(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        alpha = 0.01
        isEnabled = false
        isAccessibilityElement = false
        backgroundColor = .clear
        textColor = .clear
        tintColor = .clear
        autocorrectionType = .no
        autocapitalizationType = .none
        spellCheckingType = .no
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        keyboardAppearance = .dark
        returnKeyType = .default
        delegate = self
        addTarget(self, action: #selector(handleEditingChanged), for: .editingChanged)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var hasText: Bool {
        true
    }

    // Reserve three-finger taps for the streaming surface while composing.
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override func deleteBackward() {
        guard isEnabled, isFirstResponder else { return }
        if markedTextRange == nil && (text ?? "").isEmpty {
            bridge.deleteBackward()
        } else {
            super.deleteBackward()
        }
    }

    @objc private func handleEditingChanged() {
        guard isEnabled, isFirstResponder else {
            text = ""
            return
        }
        guard markedTextRange == nil else { return }
        guard let committed = text, !committed.isEmpty else { return }
        text = ""
        bridge.insertText(committed)
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        guard isEnabled, isFirstResponder else { return false }
        if markedTextRange != nil {
            return true
        }
        bridge.pressSpecialKey(.returnKey)
        return false
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        text = ""
        bridge.releaseLatchedModifiers()
        onEndEditing?()
    }
}

/// Compact dark accessory bar mounted above the iOS software keyboard providing sticky
/// desktop modifiers (`Ctrl`, `Alt`, `Shift`, `Win`), navigation/function keys, and dismiss.
internal final class RemoteKeyboardAccessoryBar: UIInputView {
    private struct KeyItem {
        let title: String
        let key: RemoteVirtualKey
        let modifier: RemoteKeyModifiers?
    }

    private static let items: [KeyItem] = [
        KeyItem(title: "Esc", key: .escape, modifier: nil),
        KeyItem(title: "Tab", key: .tab, modifier: nil),
        KeyItem(title: "Ctrl", key: .leftControl, modifier: .ctrl),
        KeyItem(title: "Alt", key: .leftAlt, modifier: .alt),
        KeyItem(title: "Shift", key: .leftShift, modifier: .shift),
        KeyItem(title: "Win", key: .leftWin, modifier: .meta),
        KeyItem(title: "←", key: .leftArrow, modifier: nil),
        KeyItem(title: "↑", key: .upArrow, modifier: nil),
        KeyItem(title: "↓", key: .downArrow, modifier: nil),
        KeyItem(title: "→", key: .rightArrow, modifier: nil),
        KeyItem(title: "Del", key: .delete, modifier: nil),
        KeyItem(title: "Home", key: .home, modifier: nil),
        KeyItem(title: "End", key: .end, modifier: nil),
        KeyItem(title: "PgUp", key: .pageUp, modifier: nil),
        KeyItem(title: "PgDn", key: .pageDown, modifier: nil),
        KeyItem(title: "F1", key: .f1, modifier: nil),
        KeyItem(title: "F2", key: .f2, modifier: nil),
        KeyItem(title: "F3", key: .f3, modifier: nil),
        KeyItem(title: "F4", key: .f4, modifier: nil),
        KeyItem(title: "F5", key: .f5, modifier: nil),
        KeyItem(title: "F6", key: .f6, modifier: nil),
        KeyItem(title: "F7", key: .f7, modifier: nil),
        KeyItem(title: "F8", key: .f8, modifier: nil),
        KeyItem(title: "F9", key: .f9, modifier: nil),
        KeyItem(title: "F10", key: .f10, modifier: nil),
        KeyItem(title: "F11", key: .f11, modifier: nil),
        KeyItem(title: "F12", key: .f12, modifier: nil),
    ]

    private let bridge: VirtualKeyboardBridge
    private let onDismiss: () -> Void
    private var modifierButtons: [(modifier: RemoteKeyModifiers, button: UIButton)] = []

    init(bridge: VirtualKeyboardBridge, onDismiss: @escaping () -> Void) {
        self.bridge = bridge
        self.onDismiss = onDismiss
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 46), inputViewStyle: .keyboard)
        autoresizingMask = [.flexibleWidth]
        allowsSelfSizing = true
        setupSubviews()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func updateLatchedModifiers(_ modifiers: RemoteKeyModifiers) {
        for entry in modifierButtons {
            let active = modifiers.contains(entry.modifier)
            var config = entry.button.configuration ?? .filled()
            config.baseBackgroundColor = active
                ? UIColor.systemBlue
                : UIColor.secondarySystemFill.withAlphaComponent(0.9)
            config.baseForegroundColor = .white
            entry.button.configuration = config
            entry.button.isSelected = active
        }
    }

    private func setupSubviews() {
        let scrollView = UIScrollView()
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false

        for (index, item) in Self.items.enumerated() {
            let button = makeKeyButton(title: item.title, tag: index)
            button.addTarget(self, action: #selector(handleKeyTap(_:)), for: .touchUpInside)
            stack.addArrangedSubview(button)
            if let modifier = item.modifier {
                modifierButtons.append((modifier, button))
            }
        }

        scrollView.addSubview(stack)

        let dismissButton = UIButton(type: .system)
        dismissButton.translatesAutoresizingMaskIntoConstraints = false
        dismissButton.setImage(UIImage(systemName: "keyboard.chevron.compact.down"), for: .normal)
        dismissButton.tintColor = .white
        dismissButton.backgroundColor = UIColor.tertiarySystemFill.withAlphaComponent(0.95)
        dismissButton.layer.cornerRadius = 7
        dismissButton.accessibilityLabel = "收起键盘"
        dismissButton.addTarget(self, action: #selector(handleDismissTap), for: .touchUpInside)

        addSubview(scrollView)
        addSubview(dismissButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 46),

            scrollView.leadingAnchor.constraint(equalTo: safeAreaLayoutGuide.leadingAnchor, constant: 6),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            scrollView.trailingAnchor.constraint(equalTo: dismissButton.leadingAnchor, constant: -6),

            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),

            dismissButton.trailingAnchor.constraint(equalTo: safeAreaLayoutGuide.trailingAnchor, constant: -6),
            dismissButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            dismissButton.widthAnchor.constraint(equalToConstant: 42),
            dismissButton.heightAnchor.constraint(equalToConstant: 32),
        ])

        updateLatchedModifiers(bridge.latchedModifiers)
    }

    private func makeKeyButton(title: String, tag: Int) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.title = title
        config.baseBackgroundColor = UIColor.secondarySystemFill.withAlphaComponent(0.9)
        config.baseForegroundColor = .white
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 10)
        config.cornerStyle = .medium
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = .monospacedSystemFont(ofSize: 13, weight: .medium)
            return out
        }
        let button = UIButton(configuration: config)
        button.tag = tag
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return button
    }

    @objc private func handleKeyTap(_ sender: UIButton) {
        guard isUserInteractionEnabled, Self.items.indices.contains(sender.tag) else { return }
        let item = Self.items[sender.tag]
        if let modifier = item.modifier {
            _ = bridge.toggleModifier(modifier)
        } else {
            bridge.pressSpecialKey(item.key)
        }
    }

    @objc private func handleDismissTap() {
        onDismiss()
    }
}

/// Full-screen UIKit streaming host managing orientation preference, system edge-gesture deferral,
/// Home Indicator auto-hiding, idle timer, safe-area layout, and keyboard visibility reporting.
public final class AppleStreamPlayerViewController: UIViewController {
    public let displayHostView: DisplayLayerHostUIView
    public var configuration: AppleStreamHostingConfiguration {
        didSet {
            if configuration.swapCommandAndControl != oldValue.swapCommandAndControl {
                displayHostView.swapCommandAndControl = configuration.swapCommandAndControl
            }
            if configuration.keepScreenAwake != oldValue.keepScreenAwake { updateIdleTimer() }
            if configuration.pointerSettings != oldValue.pointerSettings {
                displayHostView.pointerSettings = configuration.pointerSettings
            }
            if configuration.forwardHardwareKeyboard != oldValue.forwardHardwareKeyboard {
                displayHostView.forwardHardwareKeyboard = streamVisible && configuration.forwardHardwareKeyboard
            }
            displayHostView.prioritizeShortcuts = configuration.prioritizeShortcuts
            if configuration.gestureConfiguration != oldValue.gestureConfiguration {
                displayHostView.gestureConfiguration = configuration.gestureConfiguration
            }
            if configuration.respectSafeAreaForVideo != oldValue.respectSafeAreaForVideo {
                updateHostConstraints()
            }
            setNeedsUpdateOfHomeIndicatorAutoHidden()
            setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
            setNeedsUpdateOfSupportedInterfaceOrientations()
        }
    }

    public var onKeyboardVisibilityChanged: (@MainActor (Bool, CGFloat) -> Void)?
    public var onPointerLockChanged: ((_ requested: Bool, _ locked: Bool) -> Void)?

    private var activeConstraints: [NSLayoutConstraint] = []
    private var previousIdleTimerDisabled: Bool?
    private var pendingKeyboardShow = false
    private var streamVisible = false
    private var reportedKeyboardHeight: CGFloat?

    public init(
        presenter: AVSampleBufferDisplayLayerPresenter,
        inputController: AppleInputController,
        configuration: AppleStreamHostingConfiguration = AppleStreamHostingConfiguration(),
        onMappedTouch: ((MappedVideoPoint) -> Void)? = nil,
        onViewportTransformChanged: ((VideoViewportTransform) -> Void)? = nil
    ) {
        self.configuration = configuration
        self.displayHostView = DisplayLayerHostUIView(
            displayLayer: presenter.displayLayer,
            inputController: inputController,
            interactionMode: configuration.initialInteractionMode,
            gestureConfiguration: configuration.gestureConfiguration,
            onMappedTouch: onMappedTouch,
            onViewportTransformChanged: onViewportTransformChanged
        )
        super.init(nibName: nil, bundle: nil)
        displayHostView.onPointerLockChanged = { [weak self] requested, locked in
            self?.setNeedsUpdateOfPrefersPointerLocked()
            self?.onPointerLockChanged?(requested, locked)
        }
        displayHostView.onKeyboardToggle = { [weak self] in
            guard let self, self.streamVisible, self.displayHostView.allowsRemoteInput else { return }
            let visible = !self.displayHostView.isOnScreenKeyboardActive
            self.setKeyboardVisible(visible)
            if visible && self.displayHostView.isOnScreenKeyboardActive {
                self.onKeyboardVisibilityChanged?(true, 0)
            }
        }
        displayHostView.onTextInputEnded = { [weak self] in
            guard let self, !self.pendingKeyboardShow else { return }
            self.onKeyboardVisibilityChanged?(false, 0)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var prefersStatusBarHidden: Bool { true }
    public override var prefersPointerLocked: Bool { displayHostView.requestsPointerLock }

    public override var prefersHomeIndicatorAutoHidden: Bool {
        configuration.autoHideHomeIndicator
    }

    public override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
        configuration.deferSystemEdges ? .all : []
    }

    public override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        if configuration.prefersLandscapeOnPhone && traitCollection.userInterfaceIdiom == .phone {
            return .landscape
        }
        return .all
    }

    public override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        configuration.prefersLandscapeOnPhone ? .landscapeRight : .portrait
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        displayHostView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(displayHostView)
        updateHostConstraints()
        // Anchor a zero-width guide so keyboard movement relayouts *this*
        // window, including when Stage Manager moves it to another screen.
        let overlap = UILayoutGuide()
        view.addLayoutGuide(overlap)
        NSLayoutConstraint.activate([
            overlap.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            overlap.widthAnchor.constraint(equalToConstant: 0),
            overlap.topAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor),
            overlap.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    public override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        streamVisible = true
        displayHostView.swapCommandAndControl = configuration.swapCommandAndControl
        displayHostView.pointerSettings = configuration.pointerSettings
        displayHostView.forwardHardwareKeyboard = configuration.forwardHardwareKeyboard
        displayHostView.prioritizeShortcuts = configuration.prioritizeShortcuts
        displayHostView.pointerHostVisible = true
        updateIdleTimer()
        setNeedsUpdateOfHomeIndicatorAutoHidden()
        setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
        setNeedsUpdateOfSupportedInterfaceOrientations()
        requestPreferredOrientationIfNeeded(enteringStream: true)
        if pendingKeyboardShow {
            setKeyboardVisible(true)
        }
    }

    public override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        streamVisible = false
        displayHostView.pointerHostVisible = false
        displayHostView.forwardHardwareKeyboard = false
        pendingKeyboardShow = false
        displayHostView.hideOnScreenKeyboard()
        displayHostView.cancelActiveInputs()
        updateIdleTimer()
        requestPreferredOrientationIfNeeded(enteringStream: false)
    }

    public func setInteractionMode(_ mode: ApplePointerInteractionMode) {
        displayHostView.interactionMode = mode
    }

    func setRemoteInputAllowed(_ allowed: Bool) {
        if !allowed { pendingKeyboardShow = false }
        displayHostView.allowsRemoteInput = allowed
    }

    public func setKeyboardVisible(_ visible: Bool) {
        reportedKeyboardHeight = nil
        if visible && displayHostView.allowsRemoteInput {
            pendingKeyboardShow = !streamVisible
            if streamVisible && !displayHostView.showOnScreenKeyboard() {
                Task { @MainActor [weak self] in
                    guard let self, !self.displayHostView.isOnScreenKeyboardActive else { return }
                    self.onKeyboardVisibilityChanged?(false, 0)
                }
            }
        } else {
            pendingKeyboardShow = false
            displayHostView.hideOnScreenKeyboard()
        }
    }

    public func resetZoom() {
        _ = displayHostView.resetZoom()
    }

    public func cancelActiveInputs() {
        displayHostView.cancelActiveInputs()
    }

    private func updateHostConstraints() {
        NSLayoutConstraint.deactivate(activeConstraints)
        guard displayHostView.superview === view else { return }
        if configuration.respectSafeAreaForVideo {
            let guide = view.safeAreaLayoutGuide
            activeConstraints = [
                displayHostView.leadingAnchor.constraint(equalTo: guide.leadingAnchor),
                displayHostView.trailingAnchor.constraint(equalTo: guide.trailingAnchor),
                displayHostView.topAnchor.constraint(equalTo: guide.topAnchor),
                displayHostView.bottomAnchor.constraint(equalTo: guide.bottomAnchor),
            ]
        } else {
            activeConstraints = [
                displayHostView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                displayHostView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                displayHostView.topAnchor.constraint(equalTo: view.topAnchor),
                displayHostView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ]
        }
        NSLayoutConstraint.activate(activeConstraints)
    }

    private func updateIdleTimer() {
        if streamVisible && configuration.keepScreenAwake {
            guard previousIdleTimerDisabled == nil else { return }
            previousIdleTimerDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
        } else if let previous = previousIdleTimerDisabled {
            UIApplication.shared.isIdleTimerDisabled = previous
            previousIdleTimerDisabled = nil
        }
    }

    private func requestPreferredOrientationIfNeeded(enteringStream: Bool) {
        guard configuration.prefersLandscapeOnPhone,
              traitCollection.userInterfaceIdiom == .phone,
              let windowScene = view.window?.windowScene else {
            return
        }
        let targetMask: UIInterfaceOrientationMask = enteringStream ? .landscape : .allButUpsideDown
        windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: targetMask)) { _ in }
    }

    public override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        // The layout guide ignores floating keyboards by default. A hardware
        // keyboard can leave the field active with no bottom obstruction.
        guard displayHostView.isOnScreenKeyboardActive, displayHostView.allowsRemoteInput else { return }
        let overlap = view.bounds.intersection(view.keyboardLayoutGuide.layoutFrame).height
        let height = overlap > view.safeAreaInsets.bottom ? overlap : 0
        guard reportedKeyboardHeight != height else { return }
        reportedKeyboardHeight = height
        Task { @MainActor [weak self] in
            guard let self, self.reportedKeyboardHeight == height, self.streamVisible,
                  self.displayHostView.allowsRemoteInput, self.displayHostView.isOnScreenKeyboardActive else { return }
            self.onKeyboardVisibilityChanged?(true, height)
        }
    }
}

/// SwiftUI bridge wrapping `AppleStreamPlayerViewController` for full-screen iOS / iPadOS apps.
public struct AppleIOSStreamContainerView: UIViewControllerRepresentable {
    public let presenter: AVSampleBufferDisplayLayerPresenter
    public let inputController: AppleInputController
    public let configuration: AppleStreamHostingConfiguration
    @Binding public var interactionMode: ApplePointerInteractionMode
    @Binding public var isKeyboardPresented: Bool
    public let zoomResetTrigger: Int
    public let onMappedTouch: ((MappedVideoPoint) -> Void)?
    public let onViewportTransformChanged: ((VideoViewportTransform) -> Void)?
    public let onKeyboardHeightChanged: ((CGFloat) -> Void)?
    public let onOpenControls: (() -> Void)?
    public let onPointerLockChanged: ((_ requested: Bool, _ locked: Bool) -> Void)?
    public let allowsRemoteInput: Bool

    public init(
        presenter: AVSampleBufferDisplayLayerPresenter,
        inputController: AppleInputController,
        configuration: AppleStreamHostingConfiguration = AppleStreamHostingConfiguration(),
        interactionMode: Binding<ApplePointerInteractionMode>,
        isKeyboardPresented: Binding<Bool>,
        zoomResetTrigger: Int = 0,
        onMappedTouch: ((MappedVideoPoint) -> Void)? = nil,
        onViewportTransformChanged: ((VideoViewportTransform) -> Void)? = nil,
        onKeyboardHeightChanged: ((CGFloat) -> Void)? = nil,
        onOpenControls: (() -> Void)? = nil,
        onPointerLockChanged: ((_ requested: Bool, _ locked: Bool) -> Void)? = nil,
        allowsRemoteInput: Bool = true
    ) {
        self.presenter = presenter
        self.inputController = inputController
        self.configuration = configuration
        self._interactionMode = interactionMode
        self._isKeyboardPresented = isKeyboardPresented
        self.zoomResetTrigger = zoomResetTrigger
        self.onMappedTouch = onMappedTouch
        self.onViewportTransformChanged = onViewportTransformChanged
        self.onKeyboardHeightChanged = onKeyboardHeightChanged
        self.onOpenControls = onOpenControls
        self.onPointerLockChanged = onPointerLockChanged
        self.allowsRemoteInput = allowsRemoteInput
    }

    @MainActor
    public final class Coordinator {
        var lastZoomResetTrigger: Int
        var lastKeyboardRequest = false
        var onKeyboardHeightChanged: ((CGFloat) -> Void)?

        init(zoomResetTrigger: Int, onKeyboardHeightChanged: ((CGFloat) -> Void)?) {
            self.lastZoomResetTrigger = zoomResetTrigger
            self.onKeyboardHeightChanged = onKeyboardHeightChanged
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(
            zoomResetTrigger: zoomResetTrigger,
            onKeyboardHeightChanged: onKeyboardHeightChanged
        )
    }

    public func makeUIViewController(context: Context) -> AppleStreamPlayerViewController {
        var initialConfig = configuration
        initialConfig.initialInteractionMode = interactionMode
        let controller = AppleStreamPlayerViewController(
            presenter: presenter,
            inputController: inputController,
            configuration: initialConfig,
            onMappedTouch: onMappedTouch,
            onViewportTransformChanged: onViewportTransformChanged
        )
        controller.displayHostView.onOpenControls = onOpenControls
        controller.onPointerLockChanged = onPointerLockChanged
        controller.setRemoteInputAllowed(allowsRemoteInput)
        let keyboardBinding = $isKeyboardPresented
        let coordinator = context.coordinator
        controller.onKeyboardVisibilityChanged = { visible, height in
            coordinator.lastKeyboardRequest = visible
            if keyboardBinding.wrappedValue != visible {
                keyboardBinding.wrappedValue = visible
            }
            coordinator.onKeyboardHeightChanged?(height)
        }
        return controller
    }

    public func updateUIViewController(_ uiViewController: AppleStreamPlayerViewController, context: Context) {
        uiViewController.displayHostView.onOpenControls = onOpenControls
        uiViewController.onPointerLockChanged = onPointerLockChanged
        if !allowsRemoteInput { uiViewController.setRemoteInputAllowed(false) }
        context.coordinator.onKeyboardHeightChanged = onKeyboardHeightChanged
        var updatedConfig = configuration
        updatedConfig.initialInteractionMode = interactionMode
        if uiViewController.configuration != updatedConfig {
            uiViewController.configuration = updatedConfig
        }
        if uiViewController.displayHostView.interactionMode != interactionMode {
            uiViewController.setInteractionMode(interactionMode)
        }
        if allowsRemoteInput { uiViewController.setRemoteInputAllowed(true) }
        let showKeyboard = allowsRemoteInput && isKeyboardPresented
        // Act only on a new request. UIKit may already have dismissed the
        // field while its async end-editing callback is waiting to run.
        if context.coordinator.lastKeyboardRequest != showKeyboard {
            context.coordinator.lastKeyboardRequest = showKeyboard
            uiViewController.setKeyboardVisible(showKeyboard)
        }
        if context.coordinator.lastZoomResetTrigger != zoomResetTrigger {
            context.coordinator.lastZoomResetTrigger = zoomResetTrigger
            uiViewController.resetZoom()
        }
        uiViewController.displayHostView.refreshPointerLock()
    }
}
#endif
