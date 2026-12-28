// SPDX-License-Identifier: GPL-3.0-only

/// Hardware input uses USB keyboard page 0x07 positions. Text and IME
/// composition belong to VirtualKeyboardBridge, never to this path.
@MainActor
final class AppleHardwareKeyboard {
    private struct HeldKey {
        let code: Int16
        let owner: UInt64
        let modifier: RemoteKeyModifiers
        var owners: Set<ObjectIdentifier>
        var synthetic: Bool
    }

    private let input: AppleInputController
    var swapCommandAndControl = false {
        didSet {
            if oldValue != swapCommandAndControl { reset() }
        }
    }
    // Several presses can own one Windows VK (e.g. Return and keypad Enter).
    // Keep insertion order for unwinding a chord on cancellation.
    private var held: [HeldKey] = []
    private var rejected: [ObjectIdentifier: RemoteKeyModifiers] = [:]

    init(inputController: AppleInputController) {
        input = inputController
    }

    // A UIKeyCommand has no matching pressesEnded. Turn it into one
    // balanced tap using the same ownership and modifier mapping as HID.
    // UIKit may already have sent a physical down for the main key.
    private final class CommandPress {}

    func sendCommand(usage: Int, modifiers: RemoteKeyModifiers) {
        guard !Self.isModifier(usage: usage), let vk = Self.virtualKey(usage: usage),
              let epoch = input.inputEpoch else { return }
        input.performIfCurrent(epoch) {
            guard !input.isKeyPressed(RemoteVirtualKey.moonlightKeyCode(windowsVirtualKey: vk)) else { return }
            reconcileModifiers(modifiers)
            let press = CommandPress()
            withExtendedLifetime(press) {
                let id = ObjectIdentifier(press)
                if self.press(id: id, usage: usage, modifiers: modifiers) { release(id: id) }
            }
        }
    }

    // Match physical positions before optional Command/Control remapping.
    nonisolated static func opensControls(usage: Int, modifiers: RemoteKeyModifiers) -> Bool {
        usage == 0x37 && modifiers == [.ctrl, .shift] // Control + Shift + period
    }

    nonisolated static func isModifier(usage: Int) -> Bool {
        (0xE0...0xE7).contains(usage)
    }

    /// UIKit can deliver a previous modifier's UP after the next shortcut.
    /// Reconcile the whole pressesBegan batch first. Retire only modifiers
    /// excluded by its current flags and consume their eventual late UP.
    func reconcileModifiers(_ flags: RemoteKeyModifiers) {
        let current = remap(0, flags).1
        func stale(_ key: HeldKey) -> Bool {
            !key.modifier.isEmpty && !current.contains(key.modifier)
        }
        for key in held where !key.synthetic && stale(key) {
            for id in key.owners { rejected[id] = [] }
        }
        releaseKeys(where: stale)
    }

    /// True means consume this press, including repeats and rejected sends.
    /// The Windows host repeats held keys. Replaying a rejected down could
    /// convert a failed shortcut into a different command.
    @discardableResult
    func press(id: ObjectIdentifier, usage: Int, modifiers: RemoteKeyModifiers = []) -> Bool {
        guard input.isInputEnabled else {
            reset()
            return false
        }
        // The controller can release everything before UIKit reports focus loss.
        held.removeAll { !input.ownsKey($0.code, owner: $0.owner) }
        if rejected[id] != nil || held.contains(where: { $0.owners.contains(id) }) { return true }
        // Apply the same mapping to both USB modifier positions and the
        // aggregate UIKit flags used by keyboards without modifier presses.
        let (usage, modifiers) = remap(usage, modifiers)
        guard let vk = Self.virtualKey(usage: usage) else { return false }
        let modifier = Self.modifier(usage: usage)
        if !modifier.isEmpty {
            if acquire(vk, modifier, id: id, synthetic: false) {
                // A real right-side down supersedes a flags-only left-side key.
                releaseKeys { $0.synthetic && $0.modifier == modifier }
            } else {
                rejected[id] = modifier
            }
            return true
        }

        // Some keyboards report only aggregate flags on ordinary keys. Use
        // real modifier downs (including Win) so repeats and chords work even
        // when the host ignores a modifier bit. Drop flags no longer present.
        releaseKeys { $0.synthetic && !modifiers.contains($0.modifier) }
        let code = RemoteVirtualKey.moonlightKeyCode(windowsVirtualKey: vk)
        if input.isKeyPressed(code) {
            // An alias cannot send a second down. Do not synthesize an
            // orphaned Win/Alt for it or take a key from another input source.
            guard let index = held.firstIndex(where: { $0.code == code }) else {
                rejected[id] = []
                return true
            }
            held[index].owners.insert(id)
            for i in held.indices where held[i].synthetic { held[i].owners.insert(id) }
            return true
        }
        let physical = held.reduce(into: RemoteKeyModifiers()) { mask, key in
            if !key.synthetic { mask.formUnion(key.modifier) }
        }
        if rejected.values.contains(where: { !$0.isSubset(of: physical) }) {
            rejected[id] = []
            return true
        }
        let needed = modifiers.subtracting(physical)
        for (flag, key) in Self.fallback where needed.contains(flag) {
            guard acquire(key.rawValue, flag, id: id, synthetic: true) else {
                rejectChord(id)
                return true
            }
        }
        if !acquire(vk, [], id: id, synthetic: false) { rejectChord(id) }
        return true
    }

    @discardableResult
    func release(id: ObjectIdentifier) -> Bool {
        if rejected.removeValue(forKey: id) != nil { return true }
        guard held.contains(where: { $0.owners.contains(id) }) else { return false }
        for index in held.indices { held[index].owners.remove(id) }
        releaseKeys { $0.owners.isEmpty }
        return true
    }

    /// Call on focus loss, input mode change or stream replacement. Only
    /// release our own keys. Mouse buttons and other input sources are separate.
    func reset() {
        rejected.removeAll()
        releaseKeys { $0.modifier.isEmpty }
        releaseKeys { _ in true }
    }

    private func rejectChord(_ id: ObjectIdentifier) {
        release(id: id)
        rejected[id] = []
    }

    private var activeModifiers: RemoteKeyModifiers {
        held.reduce(into: RemoteKeyModifiers()) { $0.formUnion($1.modifier) }
    }

    private func acquire(_ vk: UInt16, _ modifier: RemoteKeyModifiers, id: ObjectIdentifier, synthetic: Bool) -> Bool {
        let code = RemoteVirtualKey.moonlightKeyCode(windowsVirtualKey: vk)
        if let index = held.firstIndex(where: { $0.code == code }) {
            if !synthetic && held[index].synthetic {
                // Transfer the already-sent left modifier to its physical press.
                held[index].owners.removeAll()
                held[index].synthetic = false
            }
            held[index].owners.insert(id)
            return true
        }
        guard let owner = input.claimKey(code, modifiers: activeModifiers.union(modifier)) else { return false }
        held.append(HeldKey(code: code, owner: owner, modifier: modifier, owners: [id], synthetic: synthetic))
        return true
    }

    private func releaseKeys(where shouldRelease: (HeldKey) -> Bool) {
        for index in held.indices.reversed() where shouldRelease(held[index]) {
            let key = held.remove(at: index)
            input.releaseKey(key.code, owner: key.owner, modifiers: activeModifiers)
        }
    }

    private func remap(_ usage: Int, _ flags: RemoteKeyModifiers) -> (Int, RemoteKeyModifiers) {
        Self.remap(usage, flags, swapCommandAndControl: swapCommandAndControl)
    }

    static func remap(_ usage: Int, _ flags: RemoteKeyModifiers,
                      swapCommandAndControl: Bool) -> (Int, RemoteKeyModifiers) {
        guard swapCommandAndControl else { return (usage, flags) }
        let mapped: Int
        switch usage {
        case 0xE0, 0xE4: mapped = usage + 3 // Left/right Control to Win
        case 0xE3, 0xE7: mapped = usage - 3 // Left/right Command to Control
        default: mapped = usage
        }
        var result = flags.subtracting([.ctrl, .meta])
        if flags.contains(.ctrl) { result.insert(.meta) }
        if flags.contains(.meta) { result.insert(.ctrl) }
        return (mapped, result)
    }

    private static let fallback: [(RemoteKeyModifiers, RemoteVirtualKey)] = [
        (.ctrl, .leftControl), (.shift, .leftShift), (.alt, .leftAlt), (.meta, .leftWin)
    ]

    static func modifier(usage: Int) -> RemoteKeyModifiers {
        switch usage {
        case 0xE0, 0xE4: return .ctrl
        case 0xE1, 0xE5: return .shift
        case 0xE2, 0xE6: return .alt
        case 0xE3, 0xE7: return .meta
        default: return []
        }
    }

    static func virtualKey(usage: Int) -> UInt16? {
        switch usage {
        case 0x04...0x1D: return UInt16(usage - 0x04 + 0x41) // A-Z
        case 0x1E...0x26: return UInt16(usage - 0x1E + 0x31) // 1-9
        case 0x3A...0x45: return UInt16(usage - 0x3A + 0x70) // F1-F12
        case 0x59...0x61: return UInt16(usage - 0x59 + 0x61) // keypad 1-9
        case 0x68...0x73: return UInt16(usage - 0x68 + 0x7C) // F13-F24
        default: return specialKeys[usage]
        }
    }

    private static let specialKeys: [Int: UInt16] = [
        0x27: 0x30, 0x28: 0x0D, 0x29: 0x1B, 0x2A: 0x08, 0x2B: 0x09, 0x2C: 0x20,
        // US physical punctuation positions, including ISO hash and backslash.
        0x2D: 0xBD, 0x2E: 0xBB, 0x2F: 0xDB, 0x30: 0xDD, 0x31: 0xDC, 0x32: 0xDC,
        0x33: 0xBA, 0x34: 0xDE, 0x35: 0xC0, 0x36: 0xBC, 0x37: 0xBE, 0x38: 0xBF,
        0x39: 0x14, 0x46: 0x2C, 0x47: 0x91, 0x48: 0x13, // Caps, Print, Scroll, Pause
        0x49: 0x2D, 0x4A: 0x24, 0x4B: 0x21, 0x4C: 0x2E, 0x4D: 0x23, 0x4E: 0x22,
        0x4F: 0x27, 0x50: 0x25, 0x51: 0x28, 0x52: 0x26, // Right, Left, Down, Up
        0x53: 0x90, 0x54: 0x6F, 0x55: 0x6A, 0x56: 0x6D, 0x57: 0x6B, 0x58: 0x0D,
        0x62: 0x60, 0x63: 0x6E, 0x64: 0xE2, 0x65: 0x5D,
        // Control, Shift, Option/Alt, Command/Win on each side.
        0xE0: 0xA2, 0xE1: 0xA0, 0xE2: 0xA4, 0xE3: 0x5B,
        0xE4: 0xA3, 0xE5: 0xA1, 0xE6: 0xA5, 0xE7: 0x5C
    ]
}
