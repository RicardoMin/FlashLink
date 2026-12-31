// SPDX-License-Identifier: GPL-3.0-only

import Combine
import Foundation
#if os(iOS)
import AVFAudio
#endif

public struct AppleAudioPreference: Codable, Sendable, Equatable {
    public enum Route: String, Codable, Sendable, CaseIterable {
        case both, controller, host
    }

    public enum After: String, Codable, Sendable, CaseIterable {
        case sync, mute
    }

    public var route: Route
    public var after: After

    public init(route: Route = .both, after: After = .sync) {
        self.route = route
        self.after = after
    }

    public static func load(_ data: Data, legacyComputerAudio: Bool) -> Self {
        (try? JSONDecoder().decode(Self.self, from: data))
            ?? Self(route: legacyComputerAudio ? .both : .controller)
    }

    public var playLocalAudio: Bool { route != .controller }
}

/// A lost control reply from a capable computer must not offer a downgrade.
/// This flag belongs to the pairing, independent of any diagnostic history.
enum AppleManagedAudio {
    private static func key(_ id: String) -> String { "flashlink.mobile.managedAudio." + id }

    static func known(_ id: String, defaults: UserDefaults?) -> Bool {
        LANKeychain.validID(id) && defaults?.bool(forKey: key(id)) == true
    }

    static func remember(_ id: String, defaults: UserDefaults?) {
        guard LANKeychain.validID(id), !known(id, defaults: defaults) else { return }
        defaults?.set(true, forKey: key(id))
    }

    static func forget(_ id: String, defaults: UserDefaults = .standard) {
        if LANKeychain.validID(id) { defaults.removeObject(forKey: key(id)) }
    }
}

/// The disconnect policy samples the system's media level, independent of
/// the player's local mute and attenuation. Neither changes the system volume.
public struct AppleAudioSample: Encodable, Sendable, Equatable {
    let route: AppleAudioPreference.Route
    let after: AppleAudioPreference.After
    let volume: Int
    let muted: Bool

    init(_ choice: AppleAudioPreference, level: Float) {
        route = choice.route
        after = choice.after
        volume = level.isFinite ? Int((min(1, max(0, level)) * 100).rounded()) : 0
        muted = volume == 0
    }

    @MainActor static func current(_ choice: AppleAudioPreference) -> Self {
        #if os(iOS)
        return Self(choice, level: AVAudioSession.sharedInstance().outputVolume)
        #else
        // Non-iOS clients must explicitly opt in and supply their own level.
        return Self(choice, level: 1)
        #endif
    }
}

enum LANAudioPhase: String, Sendable {
    case live, end, handoff
}

/// Only one heartbeat is in flight. A user's requested change is applied
/// locally and saved only after the host acknowledges that exact report.
@MainActor
public final class AppleStreamAudio: ObservableObject {
    @Published public private(set) var preference = AppleAudioPreference()
    @Published public private(set) var pending: AppleAudioPreference?
    @Published public private(set) var managed = false
    @Published public private(set) var notice: String?
    @Published public private(set) var localMuted = false

    private weak var player: AppleStreamPlayer?
    private var commit: (@MainActor (AppleAudioPreference) -> Void)?
    var wake: (() -> Void)?
    private(set) var active = false
    private var paused = true
    private var rejectedChange = false

    public var silentHere: Bool { localMuted || preference.route == .host }

    public func setLocalMuted(_ muted: Bool) {
        localMuted = muted
        player?.setAudioMuted(silentHere)
    }

    public func apply(_ choice: AppleAudioPreference) {
        guard managed, !paused, pending == nil, preference != choice else { return }
        pending = choice
        rejectedChange = false
        notice = nil
        wake?()
    }

    func configure(_ choice: AppleAudioPreference?, capability: Int?, player: AppleStreamPlayer,
                   commit: @escaping @MainActor (AppleAudioPreference) -> Void) {
        // Preserve an independent player mute across retries. A host-only
        // route temporarily silences this renderer and must not become a mute.
        if !active || preference.route != .host { localMuted = player.isAudioMuted }
        self.player = player
        self.commit = commit
        preference = choice ?? .init()
        pending = nil
        notice = nil
        rejectedChange = false
        active = choice != nil
        managed = active && (capability ?? 0) > 0
        player.setAudioMuted(silentHere)
    }

    func resume() { paused = false }

    func suspend() {
        paused = true
        pending = nil
    }

    func end() {
        suspend()
        commit = nil
        if preference.route == .host { player?.setAudioMuted(localMuted) }
        player = nil
        active = false
        managed = false
        localMuted = false
        notice = nil
    }

    var live: LANControlAction {
        managed ? .audio(.live, .current(pending ?? preference)) : .heartbeat
    }

    func finish(_ phase: LANAudioPhase) -> LANControlAction? {
        managed ? .audio(phase, .current(preference)) : nil
    }

    func received(_ reply: LANControlReply?, for sent: LANControlAction) {
        guard !paused, case let .audio(.live, sample) = sent else { return }
        let choice = AppleAudioPreference(route: sample.route, after: sample.after)
        let applying = pending == choice
        if applying { pending = nil }
        switch reply {
        case .live(.ok, _):
            if applying {
                preference = choice
                player?.setAudioMuted(silentHere)
                commit?(choice)
            }
            // A subsequent heartbeat for the old route does not mean
            // the user's rejected change was accepted.
            if !rejectedChange, notice != nil { notice = nil }
        case .live(.inUse, _):
            if applying { rejectedChange = true }
            notice = "其他观看者正在控制电脑声音，未应用这次更改。"
        default:
            if applying { rejectedChange = true }
            notice = "电脑未确认声音控制，请检查网络后重试。"
        }
    }
}
