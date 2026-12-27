// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// Reference counts belong to one overlay. A second finger on the same key
/// must not send another DOWN, or release it when the first finger lifts.
@MainActor
final class OverlayKeySender {
    private let input: AppleInputController
    private var held: [UInt16: (owner: UInt64, count: Int)] = [:]
    private var order: [UInt16] = []

    init(_ input: AppleInputController) { self.input = input }

    var modifiers: RemoteKeyModifiers {
        held.keys.reduce(into: RemoteKeyModifiers()) { $0.formUnion(AppleDesktopKey.modifier($1)) }
    }

    var valid: Bool {
        input.isInputEnabled && held.allSatisfy {
            input.ownsKey(RemoteVirtualKey.moonlightKeyCode(windowsVirtualKey: $0.key), owner: $0.value.owner)
        }
    }

    func press(_ vk: UInt16) -> Bool {
        guard vk != 0, valid else { return false }
        if var existing = held[vk] {
            existing.count += 1
            held[vk] = existing
            return true
        }
        let code = RemoteVirtualKey.moonlightKeyCode(windowsVirtualKey: vk)
        let flags = modifiers.union(AppleDesktopKey.modifier(vk))
        guard let owner = input.claimKey(code, modifiers: flags), input.ownsKey(code, owner: owner) else {
            return false
        }
        held[vk] = (owner, 1)
        order.append(vk)
        return true
    }

    func release(_ vk: UInt16) {
        guard let key = held[vk] else { return }
        if key.count > 1 {
            held[vk] = (key.owner, key.count - 1)
            return
        }
        held[vk] = nil
        order.removeAll { $0 == vk }
        input.releaseKey(RemoteVirtualKey.moonlightKeyCode(windowsVirtualKey: vk),
                         owner: key.owner, modifiers: modifiers)
    }

    func reset() {
        for vk in order.reversed() {
            held[vk]?.count = 1
            release(vk)
        }
    }
}

/// Windows key state, independent of UIKit hit testing and the text IME.
/// A modifier can be held physically, latched for one chord, or locked.
/// Fn is resolved once on DOWN and never goes over the wire.
@MainActor
public final class AppleDesktopKeyboard {
    public enum Latch { case off, once, locked }

    private struct Modifier {
        var fingers = 0
        var latch = Latch.off
        var next = Latch.off
        var consumed = false
        var lastTap = 0
        var owner: Int?
        var active: Bool { fingers > 0 || latch != .off || owner != nil }
    }

    private struct Touch {
        let key: AppleDesktopKey
        let modifier: Bool
        let vk: UInt16
    }

    private let sender: OverlayKeySender
    private let modifiers = AppleDesktopKey.all.filter(\.isModifier)
    private var states: [AppleDesktopKey: Modifier] = [:]
    private var touches: [Int: Touch] = [:]
    private var skipUnmodifiedKey = false
    var now: () -> Int = { Int(DispatchTime.now().uptimeNanoseconds / 1_000_000) }

    public init(input: AppleInputController) {
        sender = OverlayKeySender(input)
    }

    public var functionActive: Bool {
        states.contains { $0.key.isFunction && $0.value.active }
    }

    public var shiftActive: Bool { sender.modifiers.contains(.shift) }

    public func isDown(_ key: AppleDesktopKey) -> Bool {
        touches.values.contains { $0.key == key }
    }

    public func latch(_ key: AppleDesktopKey) -> Latch { states[key]?.latch ?? .off }

    public func press(_ key: AppleDesktopKey, touch: Int) {
        guard !key.isDock else { return }
        if touches[touch] != nil { release(touch: touch, cancelled: true) }
        guard sender.valid else { reset(); return }
        let alternate = functionActive ? key.alternateVK : nil
        let vk = alternate ?? key.vk
        let isModifier = alternate == nil && key.isModifier
        if isModifier {
            var state = states[key] ?? Modifier()
            if state.fingers == 0 {
                if !state.active && !key.isFunction && !sender.press(vk) {
                    // Never send an unmodified letter after a failed Ctrl, Alt or Win.
                    reset()
                    skipUnmodifiedKey = true
                    return
                }
                state.owner = nil
                state.consumed = false
                if state.latch == .off {
                    state.next = .once
                } else if state.latch == .once && now() - state.lastTap <= 400 {
                    state.next = .locked
                } else {
                    state.next = .off
                }
            }
            state.fingers += 1
            states[key] = state
        } else {
            guard !skipUnmodifiedKey else { reset(); return }
            for modifier in modifiers.reversed() {
                guard var state = states[modifier] else { continue }
                // A user can roll to the next key before releasing a one-shot chord.
                state.owner = nil
                if state.fingers > 0 {
                    state.consumed = true
                } else if state.latch == .once {
                    state.latch = .off
                    if !modifier.isFunction { state.owner = touch }
                }
                update(modifier, state)
            }
            guard sender.press(vk) else { reset(); return }
        }
        touches[touch] = Touch(key: key, modifier: isModifier, vk: vk)
    }

    public func release(touch: Int, cancelled: Bool = false) {
        guard let down = touches.removeValue(forKey: touch) else { return }
        if down.modifier, var state = states[down.key] {
            state.fingers -= 1
            if state.fingers == 0 {
                if !cancelled && !state.consumed {
                    state.latch = state.next
                    if state.latch == .once { state.lastTap = now() }
                } else if state.consumed && state.latch == .once {
                    state.latch = .off
                }
            }
            update(down.key, state)
        } else {
            sender.release(down.vk)
            for key in modifiers.reversed() {
                guard var state = states[key], state.owner == touch else { continue }
                state.owner = nil
                update(key, state)
            }
        }
    }

    private func update(_ key: AppleDesktopKey, _ state: Modifier) {
        if !state.active && !key.isFunction { sender.release(key.vk) }
        states[key] = state.active ? state : nil
    }

    public func reset() {
        touches.removeAll()
        states.removeAll()
        sender.reset()
        skipUnmodifiedKey = false
    }
}
