// SPDX-License-Identifier: GPL-3.0-only

@testable import FlashLinkApplePlayer
import Foundation
import ImageIO
import XCTest

final class AppleDeviceCoverTests: XCTestCase {
    private let host = AppleDiscoveredHost(id: String(repeating: "e", count: 64), name: "Cover",
                                           address: "192.168.1.8", port: 47989)

    private func encoded(animated: Bool = false) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 4, bitsPerComponent: 8,
                                             bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        let data = NSMutableData()
        let count = animated ? 2 : 1
        let type = animated ? "com.compuserve.gif" : "public.png"
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, type as CFString, count, nil))
        for index in 0..<count {
            context.setFillColor(red: CGFloat(index), green: 0, blue: 1, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 4))
            let frame = try XCTUnwrap(context.makeImage())
            let properties = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.125]]
            CGImageDestinationAddImage(destination, frame, animated ? properties as CFDictionary : nil)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private actor Remote {
        var sent: [CoverTags] = []
        var messages: [LANControlReply] = []
        var pending: CheckedContinuation<LANControlReply, Never>?

        func add(_ reply: CoverReply) { messages.append(.cover(reply)) }

        func fetch(_ request: LANControlAction, _ target: LANControlTarget) async throws -> LANControlReply {
            guard case let .cover(tags) = request else { throw LANFailure.invalid }
            sent.append(tags)
            if messages.isEmpty {
                return await withCheckedContinuation { pending = $0 }
            }
            return messages.removeFirst()
        }

        func complete(_ reply: CoverReply) {
            pending?.resume(returning: .cover(reply))
            pending = nil
        }
    }

    func testOnlyPairedLANOrPlayingAttemptCanRequestCoversAndWireLengthsAreExact() throws {
        typealias Wire = AppleLANControlTransport
        let lan = LANControlTarget(host: host, request: 0, attempt: 0)
        let wan = AppleDiscoveredHost(id: host.id, name: host.name, address: "", port: host.port)
        let data = try encoded()
        let hash = CoverTags.digest(data)
        let tags = CoverTags(poster: hash)
        let command = LANControlAction.cover(tags)
        XCTAssertNoThrow(try Wire.request(command, to: lan))
        XCTAssertThrowsError(try Wire.request(.cover(.init(poster: "bad")), to: lan))
        XCTAssertThrowsError(try Wire.request(command, to: .init(host: wan, request: 0, attempt: 0)))
        XCTAssertThrowsError(try Wire.request(command, to: .init(host: host, request: 1, attempt: 0)))
        XCTAssertNoThrow(try Wire.request(command, to: .init(host: wan, request: 1, attempt: 1)))
        let packet = Data("OK \(hash) \(data.count) - 0\n".utf8) + data
        XCTAssertEqual(try Wire.decode(packet, for: .cover(.init())), .cover(.assets(tags, data, nil)))
        XCTAssertEqual(try Wire.decode(Data("OK \(hash) 0 - 0\n".utf8), for: command), .cover(.assets(tags, nil, nil)))
        for bad in ["DENIED\nx", "OK - 0 - 0\n", "OK \(hash) 0 - 0\n", "OK \(hash) 3 - 0\n1",
                    "OK \(hash) -1 - 0\n", "OK \(hash) 1 - 0\nxx", "OK \(hash) 524289 - 0\n"] {
            XCTAssertThrowsError(try Wire.decode(Data(bad.utf8), for: .cover(.init())))
        }
        XCTAssertThrowsError(try Wire.decode(packet, for: .query))
    }

    func testConditionalArtworkSurvivesReopenAndWithdrawnAnimationBecomesAStill() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let remote = Remote()
        let poster = try encoded()
        let motion = try encoded(animated: true)
        let tags = CoverTags(poster: CoverTags.digest(poster), motion: CoverTags.digest(motion))
        await remote.add(.assets(tags, poster, motion))
        let store = AppleDeviceCovers(directory: url) { try await remote.fetch($0, $1) }
        let result = await store.refresh(host)
        XCTAssertEqual(result?.poster.width, 8)
        XCTAssertEqual(result?.motion, motion)
        let animation = await AppleCoverAnimation.open(motion)
        let decoder = try XCTUnwrap(animation)
        for _ in 0..<3 {
            let frame = await decoder.next()
            XCTAssertEqual(frame?.image.height, 4)
            XCTAssertGreaterThan(try XCTUnwrap(frame?.delay), 0)
        }
        let reopened = AppleDeviceCovers(directory: url) { try await remote.fetch($0, $1) }
        let thumbnail = await reopened.thumbnail(for: host.id)
        XCTAssertEqual(thumbnail?.width, 8)
        await remote.add(.assets(tags, nil, nil))
        let cached = await reopened.refresh(host)
        XCTAssertEqual(cached?.motion, motion)
        let still = CoverTags(poster: tags.poster)
        await remote.add(.assets(still, nil, nil))
        let replacement = await reopened.refresh(host)
        XCTAssertNotNil(replacement)
        XCTAssertNil(replacement?.motion)
        await remote.add(.denied)
        let denied = await reopened.refresh(host)
        XCTAssertNil(denied)
        let saved = await store.cached(for: host.id)
        XCTAssertNil(saved)
        let deleted = await store.thumbnail(for: host.id)
        XCTAssertNil(deleted)
        let requests = await remote.sent
        XCTAssertEqual(requests, [CoverTags(), tags, tags, still])
    }

    func testVerifiedPosterSurvivesBadAnimationButCorruptCacheAndStaleRepliesCannotReturn() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let remote = Remote()
        let poster = try encoded()
        let invalid = Data("file:///ignore".utf8)
        let tags = CoverTags(poster: CoverTags.digest(poster), motion: CoverTags.digest(invalid))
        let store = AppleDeviceCovers(directory: url) { try await remote.fetch($0, $1) }
        await remote.add(.assets(tags, poster, invalid))
        let first = await store.refresh(host)
        XCTAssertNotNil(first)
        XCTAssertNil(first?.motion)
        var wrong = tags
        wrong.poster = String(repeating: "0", count: 64)
        await remote.add(.assets(wrong, poster, nil))
        let rejected = await store.refresh(host)
        XCTAssertEqual(rejected?.id, first?.id)
        let path = try XCTUnwrap(try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).first)
        try invalid.write(to: path)
        let corrupt = await store.cached(for: host.id)
        XCTAssertNil(corrupt)
        let late = Task { await store.refresh(host) }
        for _ in 0..<1000 {
            if await remote.pending != nil { break }
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        await store.remove(host.id)
        await remote.complete(.assets(tags, poster, invalid))
        let stale = await late.value
        XCTAssertNil(stale)
        let gone = await store.cached(for: host.id)
        XCTAssertNil(gone)
    }
}
