// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import XCTest

final class VirtualKeyboardBridgeTests: XCTestCase {
    private enum Event: Equatable, Sendable {
        case text(String)
        case down(Int16, RemoteKeyModifiers)
        case up(Int16, RemoteKeyModifiers)
    }

    /// Record attempted sends, including presses rejected by the input queue.
    private final class Forwarder: StreamingInputForwarding, @unchecked Sendable {
        private let rejected: Set<Int16>
        private let lock = NSLock()
        private var sent: [Event] = []
        private var nextDown: (@Sendable () -> Void)?
        var events: [Event] { lock.withLock { sent } }

        init(rejected: Set<Int16>) { self.rejected = rejected }

        func onNextDown(_ action: @escaping @Sendable () -> Void) {
            lock.withLock { nextDown = action }
        }

        func sendKeyboardEvent(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers, flags: Int8) -> Int32 {
            let action: (@Sendable () -> Void)? = lock.withLock {
                sent.append(pressed ? .down(keyCode, modifiers) : .up(keyCode, modifiers))
                guard pressed else { return nil }
                defer { nextDown = nil }
                return nextDown
            }
            action?()
            return pressed && rejected.contains(keyCode) ? -1 : 0
        }

        func sendUtf8Text(_ text: String) -> Int32 {
            lock.withLock { sent.append(.text(text)) }
            return 0
        }

        func sendMousePosition(x: Int16, y: Int16, referenceWidth: Int16, referenceHeight: Int16) -> Int32 { 0 }
        func sendMouseMove(deltaX: Int16, deltaY: Int16) -> Int32 { 0 }
        func sendMouseButton(pressed: Bool, button: RemoteMouseButton) -> Int32 { 0 }
        func sendHighResScroll(vertical: Int16) -> Int32 { 0 }
        func sendHighResHScroll(horizontal: Int16) -> Int32 { 0 }
        func sendTouchEvent(
            eventType: UInt8, pointerId: UInt32, x: Float, y: Float, pressure: Float,
            contactAreaMajor: Float, contactAreaMinor: Float, rotation: UInt16
        ) -> Int32 { 0 }
        func sendMultiControllerEvent(
            controllerNumber: Int16, activeGamepadMask: Int16, state: RemoteGamepadState
        ) -> Int32 { 0 }
        func hostFeatureFlags() -> UInt32 { 0 }
    }

    private let ctrl = RemoteVirtualKey.leftControl.moonlightKeyCode
    private let shift = RemoteVirtualKey.leftShift.moonlightKeyCode
    private let enter = RemoteVirtualKey.returnKey.moonlightKeyCode
    private let tab = RemoteVirtualKey.tab.moonlightKeyCode
    private let backspace = RemoteVirtualKey.backspace.moonlightKeyCode
    private let c = RemoteVirtualKey.moonlightKeyCode(windowsVirtualKey: 0x43)

    private func makeBridge(rejecting keys: Set<Int16> = []) -> (VirtualKeyboardBridge, Forwarder) {
        let forwarder = Forwarder(rejected: keys)
        let input = AppleInputController(forwarder: forwarder)
        input.setInputEnabled(true)
        return (VirtualKeyboardBridge(inputController: input), forwarder)
    }

    func testPastedWindowsLineBreaksSendOneReturnPerLineBreak() {
        let (bridge, forwarder) = makeBridge()
        bridge.insertText("中\0文🙂\r\n\r\nB\rC\nD\tE")
        XCTAssertEqual(forwarder.events, [
            .text("中文🙂"), .down(enter, []), .up(enter, []), .down(enter, []), .up(enter, []),
            .text("B"), .down(enter, []), .up(enter, []),
            .text("C"), .down(enter, []), .up(enter, []),
            .text("D"), .down(tab, []), .up(tab, []), .text("E")
        ])
    }

    func testRejectedPressHasNoKeyUpAndShortcutUnwindsOnlyAcquiredModifiers() {
        let (bridge, forwarder) = makeBridge(rejecting: [backspace, enter, tab, c])
        bridge.deleteBackward()
        bridge.insertText("A\r\nB\t")
        bridge.toggleModifier(.ctrl)
        bridge.insertText("C")
        XCTAssertEqual(forwarder.events, [
            .down(backspace, []), .text("A"), .down(enter, []), .text("B"), .down(tab, []),
            .down(ctrl, [.ctrl]), .down(shift, [.ctrl, .shift]), .down(c, [.ctrl, .shift]),
            .up(shift, [.ctrl]), .up(ctrl, [])
        ])
        XCTAssertEqual(bridge.latchedModifiers, [])
        XCTAssertFalse(bridge.inputController.hasHeldInputs)
    }

    func testRejectedShiftDoesNotSendUnshiftedShortcut() {
        let (bridge, forwarder) = makeBridge(rejecting: [shift])
        XCTAssertEqual(bridge.toggleModifier(.shift), [])
        bridge.toggleModifier(.ctrl)
        bridge.insertText("C")
        XCTAssertEqual(forwarder.events, [
            .down(shift, [.shift]), .down(ctrl, [.ctrl]), .down(shift, [.ctrl, .shift]), .up(ctrl, [])
        ])
        XCTAssertFalse(bridge.inputController.hasHeldInputs)
    }

    func testHardwareKeysRemainHeldAcrossAccessoryActions() {
        let (bridge, forwarder) = makeBridge()
        let input = bridge.inputController
        input.handleKey(keyCode: shift, pressed: true, modifiers: [.shift])
        input.handleKey(keyCode: tab, pressed: true, modifiers: [.shift])
        XCTAssertEqual(bridge.toggleModifier(.shift), [])
        bridge.pressSpecialKey(.tab)
        bridge.toggleModifier(.ctrl)
        bridge.insertText("C")
        bridge.releaseLatchedModifiers()
        XCTAssertEqual(forwarder.events, [
            .down(shift, [.shift]), .down(tab, [.shift]), .down(ctrl, [.ctrl]),
            .down(c, [.ctrl, .shift]), .up(c, [.ctrl, .shift]), .up(ctrl, [])
        ])
        XCTAssertTrue(input.isKeyPressed(shift))
        XCTAssertTrue(input.isKeyPressed(tab))
        input.releaseAllInputs()
        XCTAssertFalse(input.hasHeldInputs)
    }

    func testFocusResetBeforeKeyboardDismissalCannotRepeatShortcutOrRelease() {
        let (bridge, forwarder) = makeBridge()
        bridge.toggleModifier(.ctrl)
        bridge.inputController.releaseAllInputs()
        bridge.insertText("c")
        bridge.releaseLatchedModifiers()
        XCTAssertEqual(forwarder.events, [.down(ctrl, [.ctrl]), .up(ctrl, [])])
        XCTAssertEqual(bridge.latchedModifiers, [])
        XCTAssertFalse(bridge.inputController.hasHeldInputs)
    }

    func testDismissalDuringModifierPressReleasesAfterAcceptedDown() {
        let (bridge, forwarder) = makeBridge()
        forwarder.onNextDown { bridge.releaseLatchedModifiers() }
        XCTAssertEqual(bridge.toggleModifier(.ctrl), [])
        XCTAssertEqual(forwarder.events, [.down(ctrl, [.ctrl]), .up(ctrl, [])])
        XCTAssertFalse(bridge.inputController.hasHeldInputs)
    }
}

extension VirtualKeyboardBridgeTests {
    private func key(_ name: String) throws -> AppleDesktopKey {
        try XCTUnwrap(AppleDesktopKey.all.first { $0.label == name })
    }

    func testPCLayoutMatchesAndroidKeyUnitsAndFunctionKeys() {
        XCTAssertEqual(AppleDesktopKey.all.count, 81)
        XCTAssertEqual(AppleDesktopKey.rows.map { $0.reduce(0) { $0 + $1.width + $1.gap } },
                       [16, 16, 16, 16, 15, 16])
        XCTAssertEqual(AppleDesktopKey.label(for: 0x7B), "F12")
        XCTAssertEqual(AppleDesktopKey.label(for: 0x2C), "PrtSc")
        XCTAssertNil(AppleDesktopKey.label(for: 0))
    }

    @MainActor
    func testOneShotModifierEndsBeforeNextOverlappingTouchAndDuplicateDownIsCounted() async throws {
        let (bridge, sent) = makeBridge()
        let keyboard = AppleDesktopKeyboard(input: bridge.inputController)
        let control = try key("Ctrl")
        keyboard.press(control, touch: 1)
        keyboard.release(touch: 1)
        XCTAssertEqual(keyboard.latch(control), .once)
        keyboard.press(try key("C"), touch: 2)
        keyboard.press(try key("Tab"), touch: 3)
        keyboard.press(try key("Tab"), touch: 4)
        keyboard.release(touch: 3)
        keyboard.release(touch: 2)
        keyboard.release(touch: 4, cancelled: true)
        XCTAssertEqual(sent.events, [.down(ctrl, .ctrl), .down(c, .ctrl), .up(ctrl, []), .down(tab, []),
                                     .up(c, []), .up(tab, [])])
        XCTAssertFalse(bridge.inputController.hasHeldInputs)
    }

    @MainActor
    func testLockedAndHeldModifiersReleaseOnResetAndCancellation() async throws {
        let (bridge, sent) = makeBridge()
        let keyboard = AppleDesktopKeyboard(input: bridge.inputController)
        let control = try key("Ctrl")
        keyboard.now = { 10 }
        for _ in 0...1 {
            keyboard.press(control, touch: 1)
            keyboard.release(touch: 1)
        }
        XCTAssertEqual(keyboard.latch(control), .locked)
        keyboard.press(try key("C"), touch: 2)
        keyboard.release(touch: 2)
        keyboard.press(try key("Shift"), touch: 3)
        keyboard.press(try key("Tab"), touch: 4)
        keyboard.release(touch: 3)
        keyboard.reset()
        keyboard.release(touch: 4)
        XCTAssertEqual(sent.events, [.down(ctrl, .ctrl), .down(c, .ctrl), .up(c, .ctrl),
                                     .down(shift, [.ctrl, .shift]), .down(tab, [.ctrl, .shift]),
                                     .up(shift, .ctrl), .up(tab, .ctrl), .up(ctrl, [])])
        keyboard.press(control, touch: 1)
        keyboard.release(touch: 1, cancelled: true)
        XCTAssertEqual(keyboard.latch(control), .off)
        XCTAssertFalse(bridge.inputController.hasHeldInputs)
    }

    @MainActor
    func testFnReleaseUsesOriginalAlternateEvenIfFnReleasedFirst() async throws {
        let (bridge, sent) = makeBridge()
        let keyboard = AppleDesktopKeyboard(input: bridge.inputController)
        keyboard.press(try key("Fn"), touch: 1)
        keyboard.press(try key("Del"), touch: 2)
        keyboard.release(touch: 1)
        XCTAssertFalse(keyboard.functionActive)
        keyboard.release(touch: 2)
        let insert = RemoteVirtualKey.insert.moonlightKeyCode
        XCTAssertEqual(sent.events, [.down(insert, []), .up(insert, [])])
    }

    @MainActor
    func testVirtualControlsCannotReleaseANewerHardwarePressOrSendBareShortcut() async throws {
        let (bridge, sent) = makeBridge()
        let input = bridge.inputController
        let keyboard = AppleDesktopKeyboard(input: input)
        keyboard.press(try key("Ctrl"), touch: 1)
        input.releaseAllInputs()
        input.handleKey(keyCode: ctrl, pressed: true, modifiers: .ctrl)
        keyboard.reset()
        keyboard.press(try key("Ctrl"), touch: 2)
        keyboard.press(try key("C"), touch: 3)
        keyboard.reset()
        XCTAssertEqual(sent.events, [.down(ctrl, .ctrl), .up(ctrl, []), .down(ctrl, .ctrl)])
        XCTAssertTrue(input.isKeyPressed(ctrl))
        input.releaseAllInputs()
    }

    @MainActor
    func testPinnedKeysShareModifierAndUnwindFailedPress() async throws {
        let (bridge, sent) = makeBridge(rejecting: [enter])
        let shortcuts = AppleShortcutController(input: bridge.inputController)
        let copy = try XCTUnwrap(AppleShortcut(vk: 0x43, modifiers: .ctrl))
        let next = try XCTUnwrap(AppleShortcut(vk: 0x09, modifiers: .ctrl))
        let denied = try XCTUnwrap(AppleShortcut(vk: 0x0D, modifiers: [.ctrl, .shift]))
        XCTAssertTrue(shortcuts.press(copy))
        XCTAssertTrue(shortcuts.press(next))
        XCTAssertFalse(shortcuts.press(denied))
        shortcuts.release(copy)
        shortcuts.release(next)
        shortcuts.reset()
        XCTAssertEqual(sent.events, [.down(ctrl, .ctrl), .down(c, .ctrl), .down(tab, .ctrl),
                                     .down(shift, [.ctrl, .shift]), .down(enter, [.ctrl, .shift]),
                                     .up(shift, .ctrl), .up(c, .ctrl), .up(tab, .ctrl), .up(ctrl, [])])
        XCTAssertFalse(bridge.inputController.hasHeldInputs)
    }

    func testShortcutStoreBoundsAndDeduplication() throws {
        XCTAssertNil(AppleShortcut(vk: 0))
        XCTAssertNil(AppleShortcut(vk: 0xA2, modifiers: .ctrl))
        let letters = (0x41...0x5A).compactMap { AppleShortcut(vk: UInt16($0), pinned: true) }
        var bad = letters[0]
        bad.x = -1
        let saved = AppleShortcut.load(try JSONEncoder().encode([bad] + letters + letters))
        XCTAssertEqual(saved.count, 24)
        XCTAssertEqual(saved.filter(\.pinned).count, 12)
        XCTAssertEqual(AppleShortcut.load(try JSONEncoder().encode([letters[0], letters[0]])).count, 1)
        XCTAssertEqual(AppleShortcut.load(try JSONEncoder().encode([AppleShortcut]())).count, 0)
    }
}
