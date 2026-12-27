// SPDX-License-Identifier: GPL-3.0-only

/// The 75% layout used by the Android player. Widths are measured in
/// key units, including the four function-row gaps and arrow separation.
public struct AppleDesktopKey: Hashable, Sendable {
    public let label: String
    public let vk: UInt16
    public let width: Double
    public let gap: Double
    public let shifted: String?
    public let alternateLabel: String?
    public let alternateVK: UInt16?

    public var isFunction: Bool { label == "Fn" }
    public var isDock: Bool { label == "收起" }
    public var modifier: RemoteKeyModifiers { Self.modifier(vk) }
    public var isModifier: Bool { isFunction || !modifier.isEmpty }

    static func modifier(_ vk: UInt16) -> RemoteKeyModifiers {
        switch vk {
        case 0xA0, 0xA1: return .shift
        case 0xA2, 0xA3: return .ctrl
        case 0xA4, 0xA5: return .alt
        case 0x5B, 0x5C: return .meta
        default: return []
        }
    }

    private init(_ label: String, _ vk: UInt16, _ width: Double = 1, gap: Double = 0,
                 shift: String? = nil, fn: (String, UInt16)? = nil) {
        self.label = label
        self.vk = vk
        self.width = width
        self.gap = gap
        shifted = shift
        alternateLabel = fn?.0
        alternateVK = fn?.1
    }

    public static let rows: [[Self]] = {
        func letters(_ text: String) -> [Self] {
            text.utf8.map { Self(String(Unicode.Scalar($0)), UInt16($0)) }
        }
        var functions = [Self("Esc", 0x1B)]
        for i in 0..<12 {
            functions.append(Self("F\(i + 1)", UInt16(0x70 + i), gap: i % 4 == 0 ? 0.25 : 0))
        }
        functions += [Self("Del", 0x2E, gap: 0.25, fn: ("Ins", 0x2D)), Self("收起", 0)]
        var digits = [Self("\u{60}", 0xC0, shift: "~")]
        for (digit, shift) in zip("1234567890".utf8, "!@#$%^&*()") {
            digits.append(Self(String(Unicode.Scalar(digit)), UInt16(digit), shift: String(shift)))
        }
        digits += [Self("-", 0xBD, shift: "_"), Self("=", 0xBB, shift: "+"),
                   Self("⌫", 8, 2), Self("Home", 0x24, fn: ("End", 0x23))]
        let top = [Self("Tab", 9, 1.5)] + letters("QWERTYUIOP") + [
            Self("[", 0xDB, shift: "{"), Self("]", 0xDD, shift: "}"), Self("\\", 0xDC, 1.5, shift: "|"),
            Self("PgUp", 0x21, fn: ("PrtSc", 0x2C))
        ]
        let home = [Self("Caps", 0x14, 1.75)] + letters("ASDFGHJKL") + [
            Self(";", 0xBA, shift: ":"), Self("'", 0xDE, shift: "\""), Self("Enter", 13, 2.25),
            Self("PgDn", 0x22, fn: ("Pause", 0x13))
        ]
        let bottom = [Self("Shift", 0xA0, 2.25)] + letters("ZXCVBNM") + [
            Self(",", 0xBC, shift: "<"), Self(".", 0xBE, shift: ">"), Self("/", 0xBF, shift: "?"),
            Self("Shift", 0xA1, 1.75), Self("↑", 0x26, fn: ("PgUp", 0x21))
        ]
        let space = [
            Self("Ctrl", 0xA2, 1.25), Self("Win", 0x5B, 1.25), Self("Alt", 0xA4, 1.25),
            Self("Space", 0x20, 6.25), Self("Alt", 0xA5, 1.25, fn: ("Menu", 0x5D)), Self("Fn", 0, 1.25),
            Self("←", 0x25, gap: 0.5, fn: ("Home", 0x24)), Self("↓", 0x28, fn: ("PgDn", 0x22)),
            Self("→", 0x27, fn: ("End", 0x23))
        ]
        return [functions, digits, top, home, bottom, space]
    }()

    public static let all = rows.flatMap { $0 }

    public static func label(for vk: UInt16) -> String? {
        guard vk != 0 else { return nil }
        return all.first { $0.vk == vk }?.label ?? all.first { $0.alternateVK == vk }?.alternateLabel
    }
}
