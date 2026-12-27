// SPDX-License-Identifier: GPL-3.0-only

import Foundation

/// HEVC is offered alongside H.264 only when both endpoints support it.
public enum AppleVideoCodecPreference: String, Codable, Sendable {
    case automatic, h264
}

/// Local choices. The host only sees the resolved numbers at launch. Separate
/// flags keep a fitted size and an adaptive ceiling distinct from live values.
public struct AppleVideoPreferences: Equatable, Codable, Sendable {
    public var profile: AppleVideoProfile
    public var fitDisplay: Bool
    public var automaticBitrate: Bool
    public var codec: AppleVideoCodecPreference

    public init(profile: AppleVideoProfile, fitDisplay: Bool = false, automaticBitrate: Bool = false,
                codec: AppleVideoCodecPreference = .automatic) {
        self.profile = profile
        self.fitDisplay = fitDisplay
        self.automaticBitrate = automaticBitrate
        self.codec = codec
    }

    private enum CodingKeys: String, CodingKey { case profile, fitDisplay, automaticBitrate, codec }

    public init(from decoder: Decoder) throws {
        let items = try decoder.container(keyedBy: CodingKeys.self)
        profile = try items.decode(AppleVideoProfile.self, forKey: .profile)
        fitDisplay = try items.decode(Bool.self, forKey: .fitDisplay)
        automaticBitrate = try items.decode(Bool.self, forKey: .automaticBitrate)
        // Preserve custom settings written before codec selection was added.
        codec = try items.decodeIfPresent(AppleVideoCodecPreference.self, forKey: .codec) ?? .automatic
    }

    public init(stored: Data?, legacy: AppleLANQuality?) {
        if let stored, let saved = try? JSONDecoder().decode(Self.self, from: stored) {
            self = saved
        } else if let legacy {
            self.init(profile: legacy.video)
        } else {
            self.init(profile: AppleLANQuality.balanced.video.changing(bitrateKbps: 20_000)!, fitDisplay: true)
        }
    }

    public static let sizes: [AppleVideoSize] = [
        (1280, 720), (1920, 1080), (2560, 1440), (3840, 2160),
        (1280, 800), (1920, 1200), (2560, 1600),
        (1280, 960), (1600, 1200), (2048, 1536), (2560, 1920)
    ].map { AppleVideoSize(width: $0.0, height: $0.1) }

    public static func fittedSize(in window: AppleVideoSize) -> AppleVideoSize {
        // iPhone enters landscape for playback. Preserve a 4:3 desktop on iPad
        // and avoid selecting a larger desktop just because the panel is tall.
        let landscape = AppleVideoSize(width: max(window.width, window.height),
                                       height: min(window.width, window.height))
        return AppleVideoSize.bestFit(in: landscape, modes: sizes) ?? sizes[0]
    }

    public func resolved(in window: AppleVideoSize) -> Self {
        guard fitDisplay, let fitted = profile.changing(size: Self.fittedSize(in: window)) else { return self }
        return Self(profile: fitted, fitDisplay: true, automaticBitrate: automaticBitrate, codec: codec)
    }

    /// Copy only the fields edited since the form opened. A deferred resize
    /// must not block a bitrate change, or leak into this stream's recovery.
    func applyingChanges(from original: Self, to edit: Self) -> Self {
        let resize = original.profile.size != edit.profile.size || original.fitDisplay != edit.fitDisplay
        let rate = original.profile.bitrateKbps != edit.profile.bitrateKbps || original.automaticBitrate != edit.automaticBitrate
        let fps = original.profile.fps != edit.profile.fps
        guard let changed = profile.changing(
            size: resize ? edit.profile.size : nil, fps: fps ? edit.profile.fps : nil,
            bitrateKbps: rate ? edit.profile.bitrateKbps : nil
        ) else { return self }
        return Self(profile: changed, fitDisplay: resize ? edit.fitDisplay : fitDisplay,
                    automaticBitrate: rate ? edit.automaticBitrate : automaticBitrate,
                    codec: original.codec != edit.codec ? edit.codec : codec)
    }

    /// Decimal entry without floating-point rounding, including keyboards
    /// which use a comma for the decimal separator. One kbps is the wire unit.
    public static func parseMbps(_ text: String) -> Int? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
        guard value.utf8.count <= 7, value.utf8.allSatisfy({ $0 == 46 || (48...57).contains($0) }) else {
            return nil
        }
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let whole = Int(parts[0].isEmpty ? "0" : String(parts[0])) else { return nil }
        let fraction = parts.count == 1 ? "" : String(parts[1])
        guard fraction.count <= 3 else { return nil }
        let kbps = whole * 1000 + (Int((fraction + "000").prefix(3)) ?? 0)
        return (500...150_000).contains(kbps) ? kbps : nil
    }

    public static func mbps(_ kbps: Int) -> String {
        let remainder = kbps % 1000
        if remainder == 0 { return String(kbps / 1000) }
        var digits = String(1000 + remainder).dropFirst()
        while digits.last == "0" { digits.removeLast() }
        return "\(kbps / 1000).\(digits)"
    }
}

extension AppleVideoProfile: Codable {
    private enum CodingKeys: String, CodingKey { case size, fps, bitrateKbps }

    public init(from decoder: Decoder) throws {
        let items = try decoder.container(keyedBy: CodingKeys.self)
        let size = try items.decode(AppleVideoSize.self, forKey: .size)
        guard let profile = try Self(width: size.width, height: size.height,
                                     fps: items.decode(Int.self, forKey: .fps),
                                     bitrateKbps: items.decode(Int.self, forKey: .bitrateKbps)) else {
            throw DecodingError.dataCorruptedError(forKey: .size, in: items, debugDescription: "Invalid profile")
        }
        self = profile
    }

    public func encode(to encoder: Encoder) throws {
        var items = encoder.container(keyedBy: CodingKeys.self)
        try items.encode(size, forKey: .size)
        try items.encode(fps, forKey: .fps)
        try items.encode(bitrateKbps, forKey: .bitrateKbps)
    }
}
