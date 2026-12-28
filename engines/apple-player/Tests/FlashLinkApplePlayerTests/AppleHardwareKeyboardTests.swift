// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import XCTest
#if canImport(UIKit)
import UIKit
#endif

final class AppleHardwareKeyboardTests: XCTestCase {
    private enum Event: Equatable {
        case down(UInt16, RemoteKeyModifiers)
        case up(UInt16, RemoteKeyModifiers)
    }

    // All sends are synchronous here. Queue-full release retries are covered
    // independently in InputMappingTests at the controller boundary.
    private final class Sink: StreamingInputForwarding, @unchecked Sendable {
        var events: [Event] = []
        var rejectDown: UInt16?
        var failures = 0

        func sendKeyboardEvent(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers, flags: Int8) -> Int32 {
            let packet = UInt16(bitPattern: keyCode)
            XCTAssertEqual(packet & 0xFF00, 0x8000)
            XCTAssertEqual(flags, 0)
            let vk = packet & 0xFF
            if pressed && vk == rejectDown {
                failures += 1
                return -1
            }
            events.append(pressed ? .down(vk, modifiers) : .up(vk, modifiers))
            return 0
        }

        func sendUtf8Text(_ text: String) -> Int32 { XCTFail("Physical keys must not emit text"); return -1 }
        func sendMousePosition(x: Int16, y: Int16, referenceWidth: Int16, referenceHeight: Int16) -> Int32 { 0 }
        func sendMouseMove(deltaX: Int16, deltaY: Int16) -> Int32 { 0 }
        func sendMouseButton(pressed: Bool, button: RemoteMouseButton) -> Int32 { 0 }
        func sendHighResScroll(vertical: Int16) -> Int32 { 0 }
        func sendHighResHScroll(horizontal: Int16) -> Int32 { 0 }
        func sendTouchEvent(eventType: UInt8, pointerId: UInt32, x: Float, y: Float, pressure: Float,
                            contactAreaMajor: Float, contactAreaMinor: Float, rotation: UInt16) -> Int32 { 0 }
        func sendMultiControllerEvent(controllerNumber: Int16, activeGamepadMask: Int16,
                                      state: RemoteGamepadState) -> Int32 { 0 }
        func hostFeatureFlags() -> UInt32 { 0 }
    }

    private let first = ObjectIdentifier(AppleHardwareKeyboard.self)
    private let second = ObjectIdentifier(AppleHardwareKeyboardTests.self)
    private let third = ObjectIdentifier(Sink.self)
    private let fourth = ObjectIdentifier(AppleInputController.self)

    @MainActor
    private func keyboard() -> (AppleHardwareKeyboard, AppleInputController, Sink) {
        let sink = Sink()
        let input = AppleInputController(forwarder: sink)
        input.setInputEnabled(true)
        return (AppleHardwareKeyboard(inputController: input), input, sink)
    }

    func testLocalPanelShortcutRequiresExactPhysicalModifiers() {
        XCTAssertTrue(AppleHardwareKeyboard.opensControls(usage: 0x37, modifiers: [.ctrl, .shift]))
        for flags: RemoteKeyModifiers in [[], .ctrl, .shift, [.meta, .shift], [.alt, .ctrl, .shift]] {
            XCTAssertFalse(AppleHardwareKeyboard.opensControls(usage: 0x37, modifiers: flags))
        }
        XCTAssertFalse(AppleHardwareKeyboard.opensControls(usage: 0x28, modifiers: [.ctrl, .shift]))
    }

    @MainActor
    func testPriorityCommandBalancesSyntheticModifiersAndRespectsPhysicalHolds() async {
        let (keys, input, sink) = keyboard()
        keys.swapCommandAndControl = true
        keys.sendCommand(usage: 0x06, modifiers: .meta) // Command+C
        XCTAssertEqual(sink.events, [
            .down(0xA2, .ctrl), .down(0x43, .ctrl), .up(0x43, .ctrl), .up(0xA2, [])
        ])
        sink.events.removeAll()
        keys.press(id: first, usage: 0xE6)
        keys.sendCommand(usage: 0x2B, modifiers: .alt)
        XCTAssertEqual(sink.events, [.down(0xA5, .alt), .down(9, .alt), .up(9, .alt)])
        XCTAssertTrue(input.hasHeldInputs)
        keys.release(id: first)
        XCTAssertEqual(sink.events.last, .up(0xA5, []))
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testCommandDoesNotDuplicateOrStealAHeldKeyOrReplayARejectedChord() async {
        let (keys, input, sink) = keyboard()
        keys.press(id: first, usage: 0x06)
        keys.sendCommand(usage: 0x06, modifiers: .ctrl)
        keys.release(id: first)
        XCTAssertEqual(sink.events, [.down(0x43, []), .up(0x43, [])])
        sink.events.removeAll()
        sink.rejectDown = 0xA0
        keys.sendCommand(usage: 0x50, modifiers: [.ctrl, .shift])
        XCTAssertEqual(sink.events, [.down(0xA2, .ctrl), .up(0xA2, [])])
        XCTAssertFalse(input.hasHeldInputs)
        input.setInputEnabled(false)
        keys.sendCommand(usage: 0x06, modifiers: .ctrl)
        XCTAssertEqual(sink.events.count, 2)
    }

    #if canImport(UIKit)
    @MainActor
    func testPriorityCommandsCoverCommonChordsAndLeaveSystemAndPanelShortcutsAlone() async throws {
        let commands = DisplayLayerHostUIView.makePriorityCommands()
        var seen = Set<String>()
        for command in commands {
            let key = try XCTUnwrap(command.input)
            let code = try XCTUnwrap(command.propertyList as? Int)
            XCTAssertNotNil(AppleHardwareKeyboard.virtualKey(usage: code))
            XCTAssertTrue(command.wantsPriorityOverSystemBehavior)
            XCTAssertFalse(command.allowsAutomaticMirroring)
            XCTAssertTrue(seen.insert("\(key)-\(command.modifierFlags.rawValue)").inserted)
        }
        func contains(_ key: String, _ modifiers: UIKeyModifierFlags) -> Bool {
            commands.contains { $0.input == key && $0.modifierFlags == modifiers }
        }
        XCTAssertTrue(contains("v", .command))
        XCTAssertTrue(contains("z", [.control, .shift]))
        XCTAssertTrue(contains("\t", .alternate))
        XCTAssertTrue(contains(UIKeyCommand.inputRightArrow, [.control, .shift]))
        XCTAssertFalse(contains("\t", .command))
        XCTAssertFalse(contains(".", [.control, .shift]))
        XCTAssertFalse(contains("w", []))
    }
    #endif

    @MainActor
    func testPhysicalPositionsAndUnsupportedUsages() async {
        let pairs: [Int: UInt16] = [
            0x04: 0x41, 0x1D: 0x5A, 0x1E: 0x31, 0x26: 0x39, 0x27: 0x30,
            0x29: 0x1B, 0x2A: 0x08, 0x2D: 0xBD, 0x2F: 0xDB, 0x34: 0xDE, 0x38: 0xBF,
            0x3A: 0x70, 0x45: 0x7B, 0x46: 0x2C, 0x4C: 0x2E,
            0x4F: 0x27, 0x50: 0x25, 0x51: 0x28, 0x52: 0x26,
            0x54: 0x6F, 0x59: 0x61, 0x61: 0x69, 0x62: 0x60, 0x64: 0xE2,
            0x68: 0x7C, 0x73: 0x87
        ]
        for (usage, vk) in pairs {
            XCTAssertEqual(AppleHardwareKeyboard.virtualKey(usage: usage), vk)
            XCTAssertFalse(AppleHardwareKeyboard.isModifier(usage: usage))
        }
        let (keys, _, sink) = keyboard()
        for usage in [Int.min, 0, 1, 0x66, 0xE8, Int.max] {
            XCTAssertFalse(keys.press(id: first, usage: usage))
        }
        XCTAssertFalse(keys.release(id: first))
        XCTAssertTrue(sink.events.isEmpty)
    }

    @MainActor
    func testHostRepeatsHeldKeysAndIndependentPressesReleaseSeparately() async {
        let (keys, input, sink) = keyboard()
        for _ in 0..<5 { XCTAssertTrue(keys.press(id: first, usage: 0x1A)) } // W
        keys.press(id: second, usage: 0x04) // A
        keys.press(id: third, usage: 0x2C)  // Space
        XCTAssertTrue(keys.release(id: second))
        XCTAssertFalse(keys.release(id: second))
        XCTAssertTrue(input.hasHeldInputs)
        keys.reset()
        keys.reset()
        XCTAssertEqual(sink.events, [
            .down(0x57, []), .down(0x41, []), .down(0x20, []),
            .up(0x41, []), .up(0x20, []), .up(0x57, [])
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testBothSidesOfEachModifierRemainIndependent() async {
        let pairs: [(Int, UInt16, UInt16, RemoteKeyModifiers)] = [
            (0xE0, 0xA2, 0xA3, .ctrl), (0xE1, 0xA0, 0xA1, .shift),
            (0xE2, 0xA4, 0xA5, .alt), (0xE3, 0x5B, 0x5C, .meta)
        ]
        for (usage, left, right, flag) in pairs {
            let (keys, input, sink) = keyboard()
            XCTAssertTrue(AppleHardwareKeyboard.isModifier(usage: usage))
            XCTAssertTrue(AppleHardwareKeyboard.isModifier(usage: usage + 4))
            keys.press(id: first, usage: usage)
            keys.press(id: second, usage: usage + 4)
            keys.release(id: first)
            keys.press(id: third, usage: 0x06, modifiers: flag)
            keys.release(id: third)
            keys.release(id: second)
            XCTAssertEqual(sink.events, [
                .down(left, flag), .down(right, flag), .up(left, flag),
                .down(0x43, flag), .up(0x43, flag), .up(right, [])
            ])
            XCTAssertFalse(input.hasHeldInputs)
        }
    }

    @MainActor
    func testFlagsOnlyChordSharesModifiersUntilLastOwnerReleases() async {
        let (keys, input, sink) = keyboard()
        let flags: RemoteKeyModifiers = [.shift, .meta]
        keys.press(id: first, usage: 0x50, modifiers: flags)
        keys.press(id: second, usage: 0x52, modifiers: flags)
        keys.release(id: first)
        keys.release(id: second)
        XCTAssertEqual(sink.events, [
            .down(0xA0, .shift), .down(0x5B, flags), .down(0x25, flags), .down(0x26, flags),
            .up(0x25, flags), .up(0x26, flags), .up(0x5B, .shift), .up(0xA0, [])
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testPhysicalModifierTakesOverAndNewFlagsClearStaleFallbacks() async {
        let (keys, input, sink) = keyboard()
        keys.press(id: first, usage: 0x06, modifiers: [.ctrl, .alt])
        keys.press(id: second, usage: 0xE0) // physical left Ctrl takes ownership
        keys.press(id: third, usage: 0xE6)  // right Option replaces synthetic left Alt
        keys.release(id: first)
        keys.reset()
        XCTAssertEqual(sink.events, [
            .down(0xA2, .ctrl), .down(0xA4, [.ctrl, .alt]), .down(0x43, [.ctrl, .alt]),
            .down(0xA5, [.ctrl, .alt]), .up(0xA4, [.ctrl, .alt]), .up(0x43, [.ctrl, .alt]),
            .up(0xA5, .ctrl), .up(0xA2, [])
        ])
        sink.events.removeAll()
        keys.press(id: first, usage: 0x06, modifiers: .ctrl)
        keys.press(id: second, usage: 0x04)
        keys.reset()
        XCTAssertEqual(sink.events, [
            .down(0xA2, .ctrl), .down(0x43, .ctrl), .up(0xA2, []),
            .down(0x41, []), .up(0x41, []), .up(0x43, [])
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testMainAndKeypadReturnShareOneWindowsKey() async {
        let (keys, input, sink) = keyboard()
        keys.press(id: first, usage: 0x28)
        keys.press(id: second, usage: 0x58, modifiers: .alt)
        keys.release(id: first)
        XCTAssertTrue(input.hasHeldInputs)
        keys.release(id: second)
        XCTAssertEqual(sink.events, [.down(0x0D, []), .up(0x0D, [])])
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testOldUpAfterResetCannotReleaseNewPressOrAnotherInputSource() async {
        let (keys, input, sink) = keyboard()
        keys.press(id: first, usage: 0x04)
        input.setInputEnabled(false)
        keys.reset()
        XCTAssertFalse(keys.press(id: second, usage: 0x04))
        input.setInputEnabled(true)
        keys.press(id: third, usage: 0x04)
        XCTAssertFalse(keys.release(id: first))
        XCTAssertTrue(input.hasHeldInputs)
        input.handleKey(keyCode: RemoteVirtualKey.tab.moonlightKeyCode, pressed: true)
        keys.press(id: fourth, usage: 0x2B, modifiers: .meta)
        keys.reset()
        XCTAssertTrue(input.isKeyPressed(RemoteVirtualKey.tab.moonlightKeyCode))
        input.releaseAllInputs()
        XCTAssertEqual(sink.events, [
            .down(0x41, []), .up(0x41, []), .down(0x41, []),
            .down(0x09, []), .up(0x41, []), .up(0x09, [])
        ])
    }

    @MainActor
    func testNewShortcutDropsLateModifierBeforeNextKeyButRespectsRealChords() async {
        let (keys, input, sink) = keyboard()
        keys.press(id: first, usage: 0xE3)
        keys.press(id: second, usage: 0x19, modifiers: .meta)
        keys.release(id: second)
        keys.reconcileModifiers(.ctrl)
        keys.press(id: third, usage: 0xE0)
        keys.press(id: fourth, usage: 0x1B, modifiers: .ctrl)
        keys.release(id: fourth)
        XCTAssertTrue(keys.release(id: first))
        keys.reconcileModifiers([.ctrl, .meta])
        keys.press(id: first, usage: 0xE3, modifiers: [.ctrl, .meta])
        keys.press(id: second, usage: 0x4F, modifiers: [.ctrl, .meta])
        keys.reset()
        XCTAssertEqual(sink.events, [
            .down(0x5B, .meta), .down(0x56, .meta), .up(0x56, .meta), .up(0x5B, []),
            .down(0xA2, .ctrl), .down(0x58, .ctrl), .up(0x58, .ctrl),
            .down(0x5B, [.ctrl, .meta]), .down(0x27, [.ctrl, .meta]), .up(0x27, [.ctrl, .meta]),
            .up(0x5B, .ctrl), .up(0xA2, [])
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testCommandControlSwapPreservesSideFlagsAndUnwindsOldMapping() async {
        let (keys, input, sink) = keyboard()
        keys.press(id: first, usage: 0xE3)
        keys.swapCommandAndControl = true
        XCTAssertFalse(input.hasHeldInputs)
        keys.press(id: second, usage: 0xE7)
        keys.press(id: third, usage: 0x06, modifiers: .meta)
        keys.release(id: first)
        keys.release(id: third)
        keys.release(id: second)
        keys.press(id: fourth, usage: 0xE4)
        keys.release(id: fourth)
        keys.press(id: first, usage: 0x19, modifiers: [.meta, .shift])
        keys.release(id: first)
        XCTAssertEqual(sink.events, [
            .down(0x5B, .meta), .up(0x5B, []),
            .down(0xA3, .ctrl), .down(0x43, .ctrl), .up(0x43, .ctrl), .up(0xA3, []),
            .down(0x5C, .meta), .up(0x5C, []),
            .down(0xA2, .ctrl), .down(0xA0, [.ctrl, .shift]), .down(0x56, [.ctrl, .shift]),
            .up(0x56, [.ctrl, .shift]), .up(0xA0, .ctrl), .up(0xA2, [])
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testLateHardwareUpAndDisconnectCannotReleaseReclaimedVirtualKeys() async throws {
        let (keys, input, sink) = keyboard()
        keys.press(id: first, usage: 0xE0)
        keys.press(id: second, usage: 0x2B, modifiers: .ctrl)
        input.releaseAllInputs()
        let tab = RemoteVirtualKey.tab.moonlightKeyCode
        let ctrl = RemoteVirtualKey.leftControl.moonlightKeyCode
        let ctrlOwner = try XCTUnwrap(input.claimKey(ctrl, modifiers: .ctrl))
        let tabOwner = try XCTUnwrap(input.claimKey(tab, modifiers: .ctrl))
        let before = sink.events
        keys.release(id: second)
        keys.reset()
        XCTAssertEqual(before, sink.events)
        XCTAssertTrue(input.ownsKey(ctrl, owner: ctrlOwner))
        XCTAssertTrue(input.ownsKey(tab, owner: tabOwner))
        input.releaseAllInputs()
    }

    @MainActor
    func testRejectedShortcutReleasesOnlySyntheticModifiersAndNeverReplays() async {
        let (keys, input, sink) = keyboard()
        sink.rejectDown = 0x43
        keys.press(id: first, usage: 0xE5)
        XCTAssertTrue(keys.press(id: second, usage: 0x06, modifiers: [.shift, .ctrl]))
        sink.rejectDown = nil
        XCTAssertTrue(keys.press(id: second, usage: 0x06, modifiers: [.shift, .ctrl]))
        XCTAssertTrue(keys.release(id: second))
        keys.release(id: first)
        XCTAssertEqual(sink.failures, 1)
        XCTAssertEqual(sink.events, [
            .down(0xA1, .shift), .down(0xA2, [.ctrl, .shift]),
            .up(0xA2, .shift), .up(0xA1, [])
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    @MainActor
    func testRejectedModifierDoesNotSendAnUnmodifiedLetter() async {
        let (keys, input, sink) = keyboard()
        sink.rejectDown = 0xA4
        keys.press(id: first, usage: 0x06, modifiers: [.ctrl, .alt])
        keys.release(id: first)
        keys.press(id: second, usage: 0xE2)
        sink.rejectDown = nil
        keys.press(id: third, usage: 0x06)
        keys.release(id: third)
        keys.release(id: second)
        XCTAssertEqual(sink.failures, 2)
        XCTAssertEqual(sink.events, [.down(0xA2, .ctrl), .up(0xA2, [])])
        XCTAssertFalse(input.hasHeldInputs)
    }
}
