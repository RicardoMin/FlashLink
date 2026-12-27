// SPDX-License-Identifier: GPL-3.0-only

/// Existing installs and native clients can continue using the original three names.
public enum AppleLANQuality: String, CaseIterable, Codable, Sendable {
    case economy, balanced, clarity

    public var video: AppleVideoProfile {
        switch self {
        case .economy: return AppleVideoProfile(width: 1280, height: 720, fps: 30, bitrateKbps: 5_000)!
        case .balanced: return AppleVideoProfile(width: 1920, height: 1080, fps: 60, bitrateKbps: 15_000)!
        case .clarity: return AppleVideoProfile(width: 1920, height: 1080, fps: 60, bitrateKbps: 30_000)!
        }
    }
}

/// Validated on both sides of the native bridge. A change to the bitrate never
/// implies a change to the frame rate, capture display or desktop resolution.
public struct AppleVideoProfile: Equatable, Sendable {
    public let size: AppleVideoSize
    public let fps: Int
    public let bitrateKbps: Int

    public init?(width: Int, height: Int, fps: Int, bitrateKbps: Int) {
        let size = AppleVideoSize(width: width, height: height)
        guard size.isValidMode, min(width, height) >= 360,
              (1...240).contains(fps), (500...150_000).contains(bitrateKbps) else { return nil }
        self.size = size
        self.fps = fps
        self.bitrateKbps = bitrateKbps
    }

    public func changing(size: AppleVideoSize? = nil, fps: Int? = nil, bitrateKbps: Int? = nil) -> Self? {
        let size = size ?? self.size
        return Self(width: size.width, height: size.height, fps: fps ?? self.fps,
                    bitrateKbps: bitrateKbps ?? self.bitrateKbps)
    }
}

/// A snapshot for one launch or resume. Adaptive cuts never change this value.
public struct AppleLANStreamSettings: Equatable, Codable, Sendable {
    public var video: AppleVideoProfile
    public var playLocalAudio: Bool

    public init(quality: AppleLANQuality = .balanced, playLocalAudio: Bool = true) {
        self.init(video: quality.video, playLocalAudio: playLocalAudio)
    }

    public init(video: AppleVideoProfile, playLocalAudio: Bool = true) {
        self.video = video
        self.playLocalAudio = playLocalAudio
    }

    public var quality: AppleLANQuality? { AppleLANQuality.allCases.first { $0.video == video } }
    public var width: Int32 { Int32(video.size.width) }
    public var height: Int32 { Int32(video.size.height) }
    public var fps: Int32 { Int32(video.fps) }
    public var bitrateKbps: Int32 { Int32(video.bitrateKbps) }

    private enum CodingKeys: String, CodingKey {
        case quality, width, height, fps
        case bitrateKbps = "bitrate_kbps"
        case playLocalAudio = "play_local_audio"
    }

    public func encode(to encoder: Encoder) throws {
        var items = encoder.container(keyedBy: CodingKeys.self)
        try items.encode(playLocalAudio, forKey: .playLocalAudio)
        if let quality {
            try items.encode(quality, forKey: .quality)
        } else {
            try items.encode("custom", forKey: .quality)
            try items.encode(width, forKey: .width)
            try items.encode(height, forKey: .height)
            try items.encode(fps, forKey: .fps)
            try items.encode(bitrateKbps, forKey: .bitrateKbps)
        }
    }

    public init(from decoder: Decoder) throws {
        let items = try decoder.container(keyedBy: CodingKeys.self)
        let name = try items.decode(String.self, forKey: .quality)
        playLocalAudio = try items.decode(Bool.self, forKey: .playLocalAudio)
        if let preset = AppleLANQuality(rawValue: name), items.allKeys.count == 2 {
            video = preset.video
        } else if name == "custom", let profile = try AppleVideoProfile(
            width: items.decode(Int.self, forKey: .width), height: items.decode(Int.self, forKey: .height),
            fps: items.decode(Int.self, forKey: .fps), bitrateKbps: items.decode(Int.self, forKey: .bitrateKbps)
        ) {
            video = profile
        } else {
            throw DecodingError.dataCorruptedError(forKey: .quality, in: items, debugDescription: "Invalid video profile")
        }
    }
}
