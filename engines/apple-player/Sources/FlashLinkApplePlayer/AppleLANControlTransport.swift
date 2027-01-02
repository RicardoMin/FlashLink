// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import Foundation

struct LANControlTarget: Equatable, Sendable {
    let host: AppleDiscoveredHost
    let request: Int64
    let attempt: Int64
}

enum LANControlAction: Equatable, Sendable {
    case heartbeat, query, on, off, leaveRestore, leaveLock, list, select(String)
    case desktop, virtual(AppleVideoSize)
    case audio(LANAudioPhase, AppleAudioSample)
    case shortcut(ShortcutRequest)
    case cover(CoverTags)

    var isCover: Bool {
        if case .cover = self { return true }
        return false
    }
}

/// Windows primary desktop pixels, independent of the encoded frame size.
/// A physical secondary monitor may be the current capture instead.
public struct AppleLANDesktop: Equatable, Sendable, Decodable {
    public let size: AppleVideoSize
    public let isVirtual: Bool
    public let modes: [AppleVideoSize]

    public init(size: AppleVideoSize, isVirtual: Bool, modes: [AppleVideoSize]) {
        self.size = size
        self.isVirtual = isVirtual
        self.modes = modes
    }
}

public struct AppleLANDisplay: Identifiable, Equatable, Sendable, Decodable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

enum LANControlReply: Equatable, Sendable {
    enum LiveStatus: String, Sendable {
        case ok, denied
        case inUse = "in_use"
    }

    // Older hosts acknowledge the lease without reporting desktop access.
    static let heartbeat = Self.live(.ok, desktopRestricted: nil)
    static let audioInUse = Self.live(.inUse, desktopRestricted: nil)
    case live(LiveStatus, desktopRestricted: Bool?)
    case off, preparing, on, unavailable(String), leaving
    case displays(current: String?, items: [AppleLANDisplay])
    case privateDisplay, legacy
    case desktop(AppleLANDesktop)
    case shortcut(ShortcutReply)
    case cover(CoverReply)
}

enum AppleLANControlTransport {
    private static let capacity = 32_768

    static func send(_ action: LANControlAction, to target: LANControlTarget) async throws -> LANControlReply {
        try await send(action, to: target, store: { LANKeychain() }) { target, input, pair, token, output in
            withDataBytes(input) { packet, length in
                withDataBytes(pair.identity) { key, keyLength in
                    withDataBytes(pair.record) { record, recordLength in
                        output.withUnsafeMutableBytes { buffer in
                            fl_client_lan_control(
                                target.request, target.attempt, packet, length, key, keyLength, record, recordLength,
                                Unmanaged.passUnretained(token).toOpaque(), { context in
                                    guard let context else { return 1 }
                                    let token = Unmanaged<Cancellation>.fromOpaque(context).takeUnretainedValue()
                                    return token.isCancelled ? 1 : 0
                                }, buffer.bindMemory(to: UInt8.self).baseAddress, buffer.count
                            )
                        }
                    }
                }
            }
        }
    }

    // The caller can cancel a menu request while this stream's independent
    // heartbeat remains live. Rust borrows this token only during the call.
    final class Cancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func cancel() { lock.withLock { cancelled = true } }
        func check() throws { if isCancelled { throw CancellationError() } }
    }

    static func send(
        _ action: LANControlAction, to target: LANControlTarget, store: @escaping @Sendable () -> LANKeychain,
        invoke: @escaping @Sendable (LANControlTarget, Data, LANKeychain.Credentials, Cancellation, inout Data) -> Int32
    ) async throws -> LANControlReply {
        try Task.checkCancellation()
        let input = try request(action, to: target)
        let token = Cancellation()
        let reply: LANControlReply = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // Keychain reads and blocking TLS exchanges never run on the main
                // actor or the cooperative pool. No credentials survive the call.
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(with: Result {
                        try token.check()
                        let pair = try store().credentials(id: target.host.id, pairing: false)
                        try token.check()
                        var output = Data(count: action.isCover ? CoverReply.capacity : capacity)
                        let size = invoke(target, input, pair, token, &output)
                        try token.check()
                        guard size > 0 else { throw LANFailure.from(size) }
                        guard Int(size) <= output.count else { throw LANFailure.protocolError }
                        return try decode(output.prefix(Int(size)), for: action)
                    })
                }
            }
        } onCancel: {
            token.cancel()
        }
        try Task.checkCancellation()
        return reply
    }

    private static func validID(_ id: String) -> Bool {
        (1...128).contains(id.utf8.count) && id != "-" && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    static func request(_ action: LANControlAction, to target: LANControlTarget) throws -> Data {
        struct Request: Encodable {
            let id: String
            let address: String
            let port: UInt16
            let action: String
            let display_id: String?
            let width: Int?
            let height: Int?
            var sample: AppleAudioSample?
            var capture: ShortcutRequest?
            var known: CoverTags?
        }

        let host = target.host
        let home = action.isCover && target.request == 0 && target.attempt == 0
        guard home || (target.request > 0 && target.attempt > 0),
              LANKeychain.validHint(host, allowWANOnly: !home) else {
            throw LANFailure.invalid
        }
        let verb: String
        var displayID: String?
        var size: AppleVideoSize?
        var sample: AppleAudioSample?
        var capture: ShortcutRequest?
        var known: CoverTags?
        switch action {
        case let .audio(phase, report):
            verb = phase.rawValue
            sample = report
        case .shortcut(let request):
            guard request.isValid else { throw LANFailure.invalid }
            verb = "shortcut"
            capture = request
        case .cover(let tags):
            guard tags.isValid else { throw LANFailure.invalid }
            verb = "cover"
            known = tags
        case .heartbeat: verb = "heartbeat"
        case .query: verb = "query"
        case .on: verb = "on"
        case .off: verb = "off"
        case .leaveRestore: verb = "leave_restore"
        case .leaveLock: verb = "leave_lock"
        case .list: verb = "list"
        case .desktop: verb = "desktop"
        case .virtual(let requested):
            guard requested.isValidMode else { throw LANFailure.invalid }
            verb = "virtual"
            size = requested
        case .select(let id):
            guard validID(id) else { throw LANFailure.invalid }
            verb = "select"
            displayID = id
        }
        return try JSONEncoder().encode(Request(id: host.id, address: host.address, port: host.port,
                                                action: verb, display_id: displayID,
                                                width: size?.width, height: size?.height,
                                                sample: sample, capture: capture, known: known))
    }

    private static func validText(_ text: String) -> Bool {
        !text.isEmpty && text == text.trimmingCharacters(in: .whitespacesAndNewlines) &&
            !text.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0) ||
                    $0.properties.generalCategory == .format || $0.value == 0xFFFD
            }
    }

    static func decode(_ data: Data, for action: LANControlAction) throws -> LANControlReply {
        struct Response: Decodable {
            let status: String
            let reason: String?
            let current: String?
            let displays: [AppleLANDisplay]?
            let desktop: AppleLANDesktop?
            let desktop_restricted: Bool?
            let vk: UInt8?
            let modifiers: UInt8?
        }

        if case .cover(let known) = action { return .cover(try CoverReply(data, known: known)) }
        guard data.count <= capacity, let response = try? JSONDecoder().decode(Response.self, from: data) else {
            throw LANFailure.protocolError
        }
        if let restricted = response.desktop_restricted {
            guard let status = LANControlReply.LiveStatus(rawValue: response.status),
                  response.reason == nil, response.current == nil, response.displays == nil,
                  response.desktop == nil, response.vk == nil, response.modifiers == nil else {
                throw LANFailure.protocolError
            }
            switch action {
            case .heartbeat where status != .inUse, .audio(.live, _):
                return .live(status, desktopRestricted: restricted)
            default: throw LANFailure.protocolError
            }
        }
        if case .shortcut = action, response.status != "legacy" {
            guard response.desktop == nil, response.displays == nil, response.reason == nil, response.current == nil
            else { throw LANFailure.protocolError }
            return .shortcut(try ShortcutReply(status: response.status, vk: response.vk, flags: response.modifiers))
        }
        guard response.vk == nil, response.modifiers == nil else { throw LANFailure.protocolError }
        if let desktop = response.desktop {
            let size = desktop.size
            guard response.status == "ok", response.reason == nil, response.displays == nil,
                  response.current == nil, (1...65_535).contains(size.width), (1...65_535).contains(size.height),
                  desktop.isVirtual || desktop.modes.isEmpty else { throw LANFailure.protocolError }
            switch action {
            case .desktop: break
            case .virtual(let requested) where desktop.isVirtual && size == requested && requested.isValidMode: break
            default: throw LANFailure.protocolError
            }
            // Use the Windows wire limit even when decoding a larger FFI buffer.
            var bytes = "DESKTOP/1 OK \(size.width) \(size.height) VIRTUAL\n".utf8.count
            var seen = Set<AppleVideoSize>()
            for mode in desktop.modes {
                bytes += " \(mode.width)x\(mode.height)".utf8.count
                guard bytes <= 512, mode.isValidMode, seen.insert(mode).inserted else { throw LANFailure.protocolError }
            }
            return .desktop(desktop)
        }
        if let displays = response.displays {
            guard response.status == "ok", response.reason == nil, (1...32).contains(displays.count) else {
                throw LANFailure.protocolError
            }
            switch action {
            case .list, .select: break
            default: throw LANFailure.protocolError
            }
            var ids = Set<String>()
            for display in displays {
                guard validID(display.id), ids.insert(display.id).inserted,
                      display.name.unicodeScalars.count <= 64, validText(display.name) else {
                    throw LANFailure.protocolError
                }
            }
            if let current = response.current, !validID(current) || !ids.contains(current) {
                throw LANFailure.protocolError
            }
            return .displays(current: response.current, items: displays)
        }
        guard response.current == nil else { throw LANFailure.protocolError }
        if let reason = response.reason {
            guard response.status == "unavailable", reason.utf8.count <= 489, validText(reason) else {
                throw LANFailure.protocolError
            }
            switch action {
            case .query, .on, .off, .leaveLock, .leaveRestore: return .unavailable(reason)
            default: throw LANFailure.protocolError
            }
        }
        switch (action, response.status) {
        case (_, "legacy"): return .legacy
        case (.heartbeat, "ok"), (.audio, "ok"): return .heartbeat
        case (.audio, "in_use"): return .audioInUse
        case (.list, "private"), (.select, "private"): return .privateDisplay
        case (.list, "unavailable"), (.select, "unavailable"): return .unavailable("")
        case (.desktop, "unavailable"), (.virtual, "unavailable"): return .unavailable("")
        case (.query, "on"), (.on, "on"), (.off, "on"): return .on
        case (.query, "off"), (.on, "off"), (.off, "off"): return .off
        case (.query, "preparing"), (.on, "preparing"), (.off, "preparing"): return .preparing
        case (.leaveLock, "leaving"), (.leaveRestore, "leaving"): return .leaving
        default: throw LANFailure.protocolError
        }
    }
}
