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
