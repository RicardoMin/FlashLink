// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// One virtual key plus zero or more Windows modifiers. Persist key codes,
/// never text pasted or typed through the system keyboard.
public struct AppleShortcut: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let vk: UInt16
    private let flags: Int8
    public var pinned: Bool
    public var x: Double
    public var y: Double

    public static let maximumCount = 24
    public static let maximumPinned = 12
    public static let modifierKeys: [(RemoteKeyModifiers, UInt16, String)] = [
        (.ctrl, 0xA2, "Ctrl"), (.alt, 0xA4, "Alt"), (.shift, 0xA0, "Shift"), (.meta, 0x5B, "Win")
    ]
    public var modifiers: RemoteKeyModifiers { RemoteKeyModifiers(rawValue: flags) }
    var chord: [UInt16] {
        Self.modifierKeys.filter { modifiers.contains($0.0) }.map { $0.1 } + [vk]
    }
    public var label: String {
        chord.compactMap { AppleDesktopKey.label(for: $0) }.joined(separator: "+")
    }

    public init?(vk: UInt16, modifiers: RemoteKeyModifiers = [], pinned: Bool = false, slot: Int = 0) {
        id = UUID()
        self.vk = vk
        flags = modifiers.rawValue
        self.pinned = pinned
        let index = max(0, slot) % Self.maximumPinned
        x = 0.04 + Double(index / 4) * 0.24
        y = 0.25 + Double(index % 4) * 0.19
        guard valid else { return nil }
    }

    private var valid: Bool {
        let allowed: RemoteKeyModifiers = [.shift, .alt, .meta, .ctrl]
        return AppleDesktopKey.label(for: vk) != nil && modifiers.isSubset(of: allowed)
            && modifiers.intersection(AppleDesktopKey.modifier(vk)).isEmpty
            && (0...1).contains(x) && (0...1).contains(y)
    }

    public static func load(_ data: Data) -> [Self] {
        guard let decoded = try? JSONDecoder().decode([Self].self, from: data) else {
            return [Self(vk: 0x43, modifiers: .ctrl), Self(vk: 0x56, modifiers: .ctrl),
                    Self(vk: 0x09, modifiers: .alt), Self(vk: 0x44, modifiers: .meta)].compactMap { $0 }
        }
        var result: [Self] = []
        for var entry in decoded where entry.valid {
            if result.count == maximumCount { break }
            guard !result.contains(where: { $0.id == entry.id || $0.chord == entry.chord }) else { continue }
            if result.filter(\.pinned).count >= maximumPinned { entry.pinned = false }
            result.append(entry)
        }
        return result
    }
}

/// Multiple pinned buttons can share a modifier. Roll back just this chord
/// when a key is owned elsewhere or the input queue rejects a send.
@MainActor
public final class AppleShortcutController {
    private let sender: OverlayKeySender
    private var active: [UUID: [UInt16]] = [:]

    public init(input: AppleInputController) { sender = OverlayKeySender(input) }

    @discardableResult
    public func press(_ shortcut: AppleShortcut) -> Bool {
        if !sender.valid { reset() }
        guard active[shortcut.id] == nil else { return false }
        var acquired: [UInt16] = []
        for vk in shortcut.chord {
            guard sender.press(vk) else {
                for previous in acquired.reversed() { sender.release(previous) }
                return false
            }
            acquired.append(vk)
        }
        active[shortcut.id] = acquired
        return true
    }

    public func release(_ shortcut: AppleShortcut) {
        guard let chord = active.removeValue(forKey: shortcut.id) else { return }
        for vk in chord.reversed() { sender.release(vk) }
    }

    public func reset() {
        sender.reset()
        active.removeAll()
    }
}
