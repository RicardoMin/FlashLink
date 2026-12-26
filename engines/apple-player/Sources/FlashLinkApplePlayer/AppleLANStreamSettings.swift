// SPDX-License-Identifier: GPL-3.0-only

/// Wire names shared with the native LAN request in crates/client/src/lan_ffi.rs.
public enum AppleLANQuality: String, CaseIterable, Codable, Sendable {
    case economy, balanced, clarity
}

/// A snapshot for one launch or resume. Only the preset and the Windows audio
/// preference cross the FFI boundary. The Rust client resolves the video mode.
public struct AppleLANStreamSettings: Equatable, Codable, Sendable {
    public var quality: AppleLANQuality
    /// Play through the Windows speakers as well as streaming to this device.
    public var playLocalAudio: Bool

    public init(quality: AppleLANQuality = .balanced, playLocalAudio: Bool = true) {
        self.quality = quality
        self.playLocalAudio = playLocalAudio
    }

    public var width: Int32 { video.width }
    public var height: Int32 { video.height }
    public var fps: Int32 { video.fps }
    public var bitrateKbps: Int32 { video.bitrateKbps }

    private var video: (width: Int32, height: Int32, fps: Int32, bitrateKbps: Int32) {
        switch quality {
        case .economy: return (1280, 720, 30, 5_000)
        case .balanced: return (1920, 1080, 60, 15_000)
        case .clarity: return (1920, 1080, 60, 30_000)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case quality
        case playLocalAudio = "play_local_audio"
    }
}
