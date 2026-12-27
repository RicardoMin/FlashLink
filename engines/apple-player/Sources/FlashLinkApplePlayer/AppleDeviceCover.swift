// SPDX-License-Identifier: GPL-3.0-only

import CryptoKit
import Foundation
import ImageIO

struct CoverTags: Codable, Sendable, Equatable {
    var poster = "-"
    var motion = "-"

    var isValid: Bool {
        (poster == "-" || LANKeychain.validID(poster)) && (motion == "-" || LANKeychain.validID(motion))
            && (poster != "-" || motion == "-")
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Binary on both sides of the ABI. Unchanged assets consume no payload bytes.
/// A missing motion asset explicitly replaces an older animation with a still.
enum CoverReply: Equatable, Sendable {
    static let posterLimit = 512 * 1024
    static let motionLimit = 2 * 1024 * 1024
    static let capacity = posterLimit + motionLimit + 512
    case pending, empty, denied
    case assets(CoverTags, Data?, Data?)

    init(_ data: Data, known: CoverTags) throws {
        guard data.count <= Self.capacity, let lf = data.prefix(256).firstIndex(of: 10),
              let header = String(data: data[..<lf], encoding: .ascii) else { throw LANFailure.protocolError }
        var start = lf + 1
        if start == data.endIndex {
            switch header {
            case "PENDING": self = .pending; return
            case "EMPTY": self = .empty; return
            case "DENIED": self = .denied; return
            default: break
            }
        }
        let words = header.components(separatedBy: " ")
        guard words.count == 5, words[0] == "OK" else { throw LANFailure.protocolError }
        let tags = CoverTags(poster: words[1], motion: words[3])
        guard tags.isValid, tags.poster != "-" else { throw LANFailure.protocolError }
        func read(_ length: String, limit: Int, tag: String, old: String) throws -> Data? {
            guard let n = Int(length), String(n) == length, (0...limit).contains(n),
                  n <= data.endIndex - start else { throw LANFailure.protocolError }
            if n == 0 {
                guard tag == "-" || tag == old else { throw LANFailure.protocolError }
                return nil
            }
            guard tag != "-" else { throw LANFailure.protocolError }
            defer { start += n }
            return data.subdata(in: start..<(start + n))
        }
        let poster = try read(words[2], limit: Self.posterLimit, tag: tags.poster, old: known.poster)
        let motion = try read(words[4], limit: Self.motionLimit, tag: tags.motion, old: known.motion)
        guard start == data.endIndex else { throw LANFailure.protocolError }
        self = .assets(tags, poster, motion)
    }
}

/// Only authenticated image bytes are decoded. ImageIO never receives a path,
/// executable content, a URL or an unbounded sequence of predecoded frames.
public struct AppleDeviceCover: Identifiable, Sendable {
    public let id: String
    public let poster: CGImage
    public let motion: Data?

    static func source(_ data: Data, animated: Bool) -> CGImageSource? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              let type = CGImageSourceGetType(source) as String?,
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = size[kCGImagePropertyPixelWidth] as? Int,
              let h = size[kCGImagePropertyPixelHeight] as? Int,
              (1...4096).contains(w), (1...4096).contains(h), w * h <= 4096 * 1024 else { return nil }
        let count = CGImageSourceGetCount(source)
        if animated {
            guard ["com.compuserve.gif", "org.webmproject.webp"].contains(type),
                  w <= 960, h <= 960, (2...240).contains(count) else { return nil }
        } else {
            guard ["public.jpeg", "public.png"].contains(type), count == 1 else { return nil }
        }
        return source
    }

    static func image(_ source: CGImageSource, index: Int, maxPixels: Int = 960) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, index, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels
        ] as CFDictionary)
    }
}

/// Decode only the next displayed frame, off the main actor. The view owns
/// this decoder for as long as its selected, foreground card is animated.
public actor AppleCoverAnimation {
    private let source: CGImageSource
    private var index = 0

    /// ImageIO's format and metadata reads can be expensive even before
    /// frame zero is decoded. Keep them off the caller's main actor.
    public static func open(_ data: Data) async -> AppleCoverAnimation? {
        guard !Task.isCancelled else { return nil }
        return AppleCoverAnimation(data)
    }

    init?(_ data: Data) {
        guard data.count <= CoverReply.motionLimit,
              let source = AppleDeviceCover.source(data, animated: true) else { return nil }
        self.source = source
    }

    public func next() -> (image: CGImage, delay: UInt64)? {
        guard !Task.isCancelled, let image = AppleDeviceCover.image(source, index: index) else { return nil }
        let fields = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let gif = fields?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let webp = fields?[kCGImagePropertyWebPDictionary] as? [CFString: Any]
        let seconds = (gif?[kCGImagePropertyGIFDelayTime] ?? webp?[kCGImagePropertyWebPDelayTime]) as? Double
        index = (index + 1) % CGImageSourceGetCount(source)
        let delay = seconds.flatMap { $0.isFinite ? min(10, max(0.05, $0)) : nil } ?? 0.125
        return (image, UInt64(delay * 1_000_000_000))
    }
}

public actor AppleDeviceCovers {
    public static let shared = AppleDeviceCovers()
    typealias Fetch = @Sendable (LANControlAction, LANControlTarget) async throws -> LANControlReply

    private struct Cached: Codable {
        let tags: CoverTags
        let poster: Data
        let motion: Data?

        func decoded(thumbnail: Bool = false) -> AppleDeviceCover? {
            guard tags.isValid, (1...CoverReply.posterLimit).contains(poster.count),
                  (motion?.count ?? 0) <= CoverReply.motionLimit, CoverTags.digest(poster) == tags.poster,
                  (motion.map(CoverTags.digest) ?? "-") == tags.motion,
                  let source = AppleDeviceCover.source(poster, animated: false),
                  let image = AppleDeviceCover.image(source, index: 0, maxPixels: thumbnail ? 128 : 960) else { return nil }
            if thumbnail { return AppleDeviceCover(id: tags.poster, poster: image, motion: nil) }
            // Keep an invalid animation's digest to avoid repeated downloads.
            let playable = motion.flatMap { AppleDeviceCover.source($0, animated: true) == nil ? nil : $0 }
            return AppleDeviceCover(id: tags.poster + tags.motion, poster: image, motion: playable)
        }
    }

    private let directory: URL
    private let fetch: Fetch
    private var requests: [String: UUID] = [:]

    init(directory: URL? = nil, fetch: @escaping Fetch = { try await AppleLANControlTransport.send($0, to: $1) }) {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        self.directory = directory ?? caches.appendingPathComponent("FlashLinkDeviceCovers", isDirectory: true)
        self.fetch = fetch
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".plist") }

    private func load(_ id: String, thumbnail: Bool = false) -> (Cached, AppleDeviceCover)? {
        guard LANKeychain.validID(id),
              let handle = try? FileHandle(forReadingFrom: file(id)) else { return nil }
        defer { try? handle.close() }
        let limit = CoverReply.capacity + 4096
        guard let data = try? handle.read(upToCount: limit + 1), data.count <= limit,
              let entry = try? PropertyListDecoder().decode(Cached.self, from: data),
              let cover = entry.decoded(thumbnail: thumbnail) else {
            try? FileManager.default.removeItem(at: file(id))
            return nil
        }
        return (entry, cover)
    }

    public func cached(for id: String) -> AppleDeviceCover? { load(id)?.1 }

    /// Rows never keep an animation or a full-size poster in memory.
    public func thumbnail(for id: String) -> CGImage? { load(id, thumbnail: true)?.1.poster }

    public func remove(_ id: String) {
        guard LANKeychain.validID(id) else { return }
        requests[id] = nil
        try? FileManager.default.removeItem(at: file(id))
    }

    /// The home screen cannot initiate a WAN connection. A WAN-only computer
    /// can refresh through its own bridge after playback has been committed.
    public func refresh(_ host: AppleDiscoveredHost) async -> AppleDeviceCover? {
        guard !host.isWANOnly else { return cached(for: host.id) }
        return await refresh(LANControlTarget(host: host, request: 0, attempt: 0))
    }

    func refresh(_ target: LANControlTarget) async -> AppleDeviceCover? {
        let id = target.host.id
        guard LANKeychain.validHint(target.host, allowWANOnly: target.request > 0) else { return nil }
        let token = UUID()
        requests[id] = token
        defer { if requests[id] == token { requests[id] = nil } }
        let old = load(id)
        let known = old?.0.tags ?? CoverTags()
        for attempt in 0...1 {
            guard !Task.isCancelled, requests[id] == token else { return nil }
            let reply: LANControlReply
            do {
                reply = try await fetch(.cover(known), target)
            } catch {
                guard !Task.isCancelled, requests[id] == token else { return nil }
                if (error as? LANFailure) == .revoked { remove(id); return nil }
                return old?.1
            }
            guard !Task.isCancelled, requests[id] == token else { return nil }
            switch reply {
            case .cover(.denied), .cover(.empty):
                remove(id)
                return nil
            case .cover(.pending) where old == nil && attempt == 0:
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            case let .cover(.assets(tags, poster, motion)):
                if tags == known { return old?.1 }
                guard let image = poster ?? old?.0.poster else { return old?.1 }
                let entry = Cached(tags: tags, poster: image, motion: tags.motion == "-" ? nil : motion ?? old?.0.motion)
                guard let cover = entry.decoded() else { return old?.1 }
                do {
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let encoder = PropertyListEncoder()
                    encoder.outputFormat = .binary
                    #if os(iOS)
                    try encoder.encode(entry).write(to: file(id), options: [.atomic, .completeFileProtection])
                    #else
                    try encoder.encode(entry).write(to: file(id), options: .atomic)
                    #endif
                } catch {
                    // Display the verified result even if the cache volume is full.
                }
                return cover
            default: return old?.1
            }
        }
        return old?.1
    }
}
