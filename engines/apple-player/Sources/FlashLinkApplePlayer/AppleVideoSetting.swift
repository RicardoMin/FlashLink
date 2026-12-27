// SPDX-License-Identifier: GPL-3.0-only

/// Encoder control messages travel on the active stream, not the pairing socket.
public enum AppleVideoSetting: UInt32, CaseIterable, Sendable {
    case bitrate = 1, frameRate = 2, resolution = 3, cursor = 4

    func accepts(_ value: UInt32) -> Bool {
        switch self {
        case .bitrate: return (500...150_000).contains(value)
        case .frameRate: return (1...240).contains(value)
        case .resolution: return AppleVideoSize(packed: value) != nil
        case .cursor: return value == 1 || value == 2
        }
    }
}

enum AppleVideoFeedback: Equatable, Sendable {
    case result(AppleVideoSetting, id: UInt32, status: UInt32, value: UInt32)
    case presented(AppleVideoSize)
}

public struct AppleVideoSize: Equatable, Hashable, Sendable, Codable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    /// PRIMARY may describe a larger or odd-sized Windows desktop. Only sizes
    /// satisfying the shared live encoder and virtual display limits can be sent.
    var isValidMode: Bool {
        (64...4096).contains(width) && (64...4096).contains(height)
            && width.isMultiple(of: 2) && height.isMultiple(of: 2) && width * height <= 4096 * 2160
    }

    init?(packed: UInt32) {
        self.init(width: Int(packed >> 16), height: Int(packed & 0xffff))
        guard isValidMode else { return nil }
    }

    var packed: UInt32? {
        guard isValidMode else { return nil }
        return UInt32(width) << 16 | UInt32(height)
    }

    /// Rank only advertised modes which fit the actual window in pixels.
    /// Keep orientation: an iPad in Split View need not have the panel's aspect.
    public static func bestFit(in window: AppleVideoSize, modes: [AppleVideoSize]) -> AppleVideoSize? {
        guard window.width > 0, window.height > 0 else { return nil }
        let aspect = Double(window.width) / Double(window.height)
        let choices = modes.filter {
            $0.isValidMode && $0.width <= window.width && $0.height <= window.height
        }
        func coverage(_ size: AppleVideoSize) -> Double {
            let ratio = Double(size.width) / Double(size.height) / aspect
            return min(ratio, 1 / ratio)
        }
        guard let best = choices.map(coverage).max() else { return nil }
        return choices.filter { coverage($0) >= best - 0.01 }.max {
            $0.width * $0.height < $1.width * $1.height
        }
    }
}
