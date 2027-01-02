// SPDX-License-Identifier: GPL-3.0-only

import Combine
@testable import FlashLinkApplePlayer
import XCTest

final class AppleLANVideoControlsTests: XCTestCase {
    private typealias Size = AppleVideoSize

    func testBestFitUsesOnlyValidAdvertisedModesWithinTheCurrentWindow() {
        let tablet = Size(width: 2048, height: 1536)
        let standard = Size(width: 1600, height: 1200)
        let wide = Size(width: 1920, height: 1080)
        let tall = Size(width: 1080, height: 1920)
        let modes = [wide, standard, tall, tablet, Size(width: 2001, height: 1500)]
        XCTAssertEqual(Size.bestFit(in: tablet, modes: modes), tablet)
        XCTAssertEqual(Size.bestFit(in: Size(width: 2002, height: 1500), modes: modes), standard)
        XCTAssertEqual(Size.bestFit(in: Size(width: 1180, height: 2100), modes: modes), tall)
        XCTAssertNil(Size.bestFit(in: Size(width: 600, height: 800), modes: modes))
        XCTAssertNil(Size.bestFit(in: tablet, modes: []))
        XCTAssertNil(Size.bestFit(in: Size(width: 4096, height: 4096),
                                  modes: [Size(width: 4096, height: 2162)]))
    }

    func testWireBoundsDoNotTruncateDimensionsOrTreatProbesAsValues() {
        let max = Size(width: 4096, height: 2160)
        XCTAssertEqual(max.packed, 0x10000870)
        XCTAssertEqual(Size(packed: 0x10000870), max)
        XCTAssertNil(Size(width: Int.max, height: 80).packed)
        XCTAssertNil(Size(packed: 0x00400041))
        for kind in AppleVideoSetting.allCases { XCTAssertFalse(kind.accepts(0)) }
        XCTAssertTrue(AppleVideoSetting.bitrate.accepts(500))
        XCTAssertTrue(AppleVideoSetting.bitrate.accepts(150_000))
        XCTAssertFalse(AppleVideoSetting.bitrate.accepts(150_001))
        XCTAssertTrue(AppleVideoSetting.frameRate.accepts(240))
        XCTAssertFalse(AppleVideoSetting.frameRate.accepts(241))
    }

    @MainActor
    private final class Peer {
        struct Command {
            let kind: AppleVideoSetting
            let id: UInt32
            let value: UInt32
        }
        let controls = AppleLANVideoControls()
        let wide = Size(width: 1920, height: 1080)
        let tablet = Size(width: 1600, height: 1200)
        private(set) var commands: [Command] = []
        private(set) var actions: [LANControlAction] = []
        var hold: LANControlAction?
        private var pending: CheckedContinuation<LANControlReply, Never>?
        var waiting: Bool { pending != nil }
        private(set) var returned = false

        func activate() {
            controls.activate(send: { [weak self] kind, id, value in
                self?.commands.append(Command(kind: kind, id: id, value: value))
                return true
            }, host: { [weak self] action in
                guard let self else { throw CancellationError() }
                self.actions.append(action)
                // Simulate a TLS call that finishes even after the scene is suspended.
                if self.hold == action {
                    self.hold = nil
                    let result: LANControlReply = await withCheckedContinuation { self.pending = $0 }
                    self.returned = true
                    return result
                }
                switch action {
                case .desktop:
                    return .desktop(AppleLANDesktop(size: self.wide, isVirtual: true, modes: [self.tablet]))
                case .virtual(let size):
                    return .desktop(AppleLANDesktop(size: size, isVirtual: true, modes: []))
                default:
                    XCTFail("Unexpected control action \(action)")
                    return .legacy
                }
            })
        }

        func release(_ reply: LANControlReply) {
            pending?.resume(returning: reply)
            pending = nil
        }

        func finish() {
            controls.suspend()
            hold = nil
            release(.legacy)
        }

        func last(_ kind: AppleVideoSetting) throws -> Command {
            try XCTUnwrap(commands.last { $0.kind == kind })
        }

        func reply(_ command: Command, status: UInt32 = 0, value: UInt32? = nil) {
            controls.receive(.result(command.kind, id: command.id, status: status, value: value ?? command.value))
        }

        func open(virtual: Bool = false) throws {
            activate()
            controls.receive(.presented(wide))
            controls.setVirtualAccess(virtual)
            controls.setPanelVisible(true)
            try reply(last(.bitrate), value: 15_000)
            try reply(last(.frameRate), value: 60)
            try reply(last(.resolution), value: wide.packed)
        }
    }

    @MainActor
    private func waitFor(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<1000 {
            if condition() { return }
            await Task.yield()
        }
        XCTFail("Video controls did not settle", file: file, line: line)
    }

    @MainActor
    func testRelayHandoffRetainsEvidenceDuringAutomaticCutButWaitsForConfirmation() async throws {
        let peer = Peer()
        defer { peer.finish() }
        peer.activate()
        let video = peer.controls
        var time = 0
        var handoffs = 0
        video.now = { time }
        video.monitor(profile: AppleLANQuality.balanced.video, automatic: true,
                      sample: { nil }, busy: { false }, maySwitchRoute: { true },
                      switchRoute: { handoffs += 1; return true }) { _, _ in XCTFail("Unexpected preference write") }
        try peer.reply(peer.last(.bitrate), value: 15_000)
        for second in 1...8 {
            time = second * 1_000
            video.observe(.trace(missing: 12, poor: true))
        }
        XCTAssertTrue(video.isBusy)
        XCTAssertEqual(handoffs, 0)
        time += 1
        try peer.reply(peer.last(.bitrate))
        time = 9_000
        video.observe(.trace(missing: 12, poor: true))
        XCTAssertEqual(handoffs, 0)
        time = 10_000
        video.observe(.trace(missing: 12, poor: true))
        XCTAssertEqual(handoffs, 1)
        XCTAssertFalse(video.isBusy)
        XCTAssertEqual(peer.commands.count, 2)
    }

    @MainActor
    func testAutomaticWriteUsesTwoBoundedReadbacksWithoutPanelOrPersistence() async throws {
        let peer = Peer()
        defer { peer.finish() }
        peer.activate()
        let video = peer.controls
        var time = 0
        video.now = { time }
        video.monitor(profile: AppleLANQuality.balanced.video, automatic: true,
                      sample: { nil }, busy: { false }) { _, _ in XCTFail("Unexpected preference write") }
        XCTAssertEqual(peer.commands.count, 1)
        try peer.reply(peer.last(.bitrate), value: 15_000)
        for second in 1...2 {
            time = second * 1_000
            video.observe(.trace(missing: 10))
        }
        let cut = try peer.last(.bitrate)
        XCTAssertEqual(cut.value, 9_000)
        video.timeout(.bitrate, id: cut.id)
        let verify = try peer.last(.bitrate)
        video.timeout(.bitrate, id: verify.id)
        peer.reply(cut)
        XCTAssertNil(video.values[.bitrate])
        for second in 3...17 {
            time = second * 1_000
            video.observe(.trace(missing: 10))
            if second == 7 {
                XCTAssertEqual(peer.commands.count, 4)
                video.timeout(.bitrate, id: try peer.last(.bitrate).id)
            }
        }
        XCTAssertEqual(peer.commands.map(\.value), [0, 9_000, 0, 0, 0])
        try peer.reply(peer.last(.bitrate), value: 9_000)
        XCTAssertEqual(video.automaticCuts, 1)
        XCTAssertEqual(video.values[.bitrate], 9_000)
        XCTAssertEqual(video.profile.bitrateKbps, 15_000)
        video.suspend()
        video.observe(.trace(missing: 10))
        XCTAssertNil(video.window)
        XCTAssertEqual(peer.commands.count, 5)
        XCTAssertEqual(video.automaticCuts, 1)
        XCTAssertEqual(video.lastWindow?.missing, 10)
        video.startSession(recovering: true)
        XCTAssertNil(video.lastWindow)
        XCTAssertEqual(video.automaticCuts, 1)
        video.startSession()
        XCTAssertNil(video.lastWindow)
        XCTAssertEqual(video.automaticCuts, 0)
    }

    @MainActor
    func testOnlyAcceptedManualSettingsBecomeNextLaunchDefaults() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        var saved: [(AppleVideoProfile, Bool)] = []
        video.monitor(profile: AppleLANQuality.balanced.video, automatic: false,
                      sample: { nil }, busy: { false }) { active, next in
            XCTAssertEqual(active, next)
            saved.append((next.profile, next.automaticBitrate))
        }
        video.setAutomaticBitrate(true)
        video.setFrameRate(120)
        try peer.reply(peer.last(.frameRate))
        XCTAssertEqual(saved.last?.0.fps, 120)
        XCTAssertEqual(saved.last?.1, true)
        video.setResolution(peer.tablet)
        try peer.reply(peer.last(.resolution))
        XCTAssertEqual(saved.count, 2)
        video.receive(.presented(peer.tablet))
        XCTAssertEqual(saved.last?.0.size, peer.tablet)
        video.setBitrate(20_000)
        try peer.reply(peer.last(.bitrate), status: 3, value: 15_000)
        XCTAssertTrue(video.automaticBitrate)
        XCTAssertEqual(saved.count, 3)
        video.setBitrate(32_125)
        try peer.reply(peer.last(.bitrate))
        XCTAssertEqual(saved.last?.0.bitrateKbps, 32_125)
        XCTAssertEqual(saved.last?.1, false)
        XCTAssertEqual(saved.count, 4)
    }

    @MainActor
    func testMultiEditIsOrderedAndRequiresFreshFrameBeforeRaisingFpsOrRate() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        let profile = try XCTUnwrap(video.profile.changing(size: peer.tablet, fps: 120, bitrateKbps: 40_000))
        let next = AppleVideoPreferences(profile: profile, fitDisplay: true, automaticBitrate: true)
        video.apply(next)
        try peer.reply(peer.last(.resolution))
        XCTAssertEqual(peer.commands.count, 4)
        XCTAssertFalse(video.preferred.fitDisplay)
        video.receive(.presented(peer.tablet))
        XCTAssertEqual(peer.commands.last?.value, 120)
        XCTAssertTrue(video.preferred.fitDisplay)
        try peer.reply(peer.last(.frameRate))
        XCTAssertEqual(peer.commands.last?.value, 40_000)
        try peer.reply(peer.last(.bitrate))
        XCTAssertEqual(video.preferred, next)
        XCTAssertTrue(video.automaticBitrate)
        XCTAssertFalse(video.isBusy)

        let lower = AppleVideoPreferences(profile: AppleLANQuality.balanced.video)
        video.apply(lower)
        XCTAssertEqual(peer.commands.last?.kind, .frameRate)
        try peer.reply(peer.last(.frameRate))
        XCTAssertEqual(peer.commands.last?.kind, .resolution)
        try peer.reply(peer.last(.resolution), status: 2, value: peer.tablet.packed)
        XCTAssertEqual(peer.commands.filter { $0.kind == .bitrate }.count, 2)
        XCTAssertEqual(video.profile.fps, 60)
        XCTAssertEqual(video.profile.size, peer.tablet)
        XCTAssertTrue(video.automaticBitrate)
        XCTAssertFalse(video.isBusy)
    }

    @MainActor
    func testAConfirmedEditContinuesAfterDismissalButStopsAtDisplayChange() async throws {
        for changeDisplay in [false, true] {
            let peer = Peer()
            defer { peer.finish() }
            try peer.open()
            let video = peer.controls
            let profile = try XCTUnwrap(video.profile.changing(size: peer.tablet, fps: 30))
            let next = AppleVideoPreferences(profile: profile, automaticBitrate: true)
            video.apply(next)
            video.setPanelVisible(false)
            if changeDisplay { video.displayChanged() }
            try peer.reply(peer.last(.frameRate))
            if changeDisplay {
                XCTAssertFalse(video.isBusy)
                XCTAssertEqual(video.profile.size, peer.wide)
                XCTAssertTrue(video.values.isEmpty)
                XCTAssertEqual(peer.commands.count, 4)
            } else {
                XCTAssertEqual(peer.commands.last?.value, peer.tablet.packed)
                video.setPanelVisible(true)
                video.setPanelVisible(false)
                try peer.reply(peer.last(.resolution))
                video.receive(.presented(peer.tablet))
                XCTAssertEqual(video.preferred, next)
                XCTAssertFalse(video.isBusy)
                XCTAssertTrue(video.automaticBitrate)
                XCTAssertFalse(video.canSet(.resolution))
            }
        }
    }

    @MainActor
    func testAnOpenEditorPausesAutomaticWritesAndDiscardsPartialLossWindows() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        var time = 0
        video.now = { time }
        video.setAutomaticBitrate(true)
        for second in 1...7 {
            time = second * 1_000
            if second == 2 { video.setEditorVisible(true) }
            if second == 6 { video.setEditorVisible(false) }
            video.observe(.trace(missing: 10))
            XCTAssertEqual(peer.commands.count, second == 7 ? 4 : 3)
        }
        let cut = try peer.last(.bitrate)
        XCTAssertEqual(cut.value, 9_000)
        peer.reply(cut)
        XCTAssertEqual(video.automaticCuts, 1)
    }

    @MainActor
    func testEditorCoalescesStatsUntilDismissalButKeepsSampling() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        let initial = AppleVideoWindow.trace(rtt: 10)
        let latest = AppleVideoWindow.trace(rtt: 25)
        video.observe(initial)
        video.setEditorVisible(true)
        var updates = 0
        let listener = video.objectWillChange.sink { updates += 1 }
        defer { listener.cancel() }
        video.observe(.trace(rtt: 40))
        video.observe(latest)
        XCTAssertEqual(updates, 0)
        XCTAssertEqual(video.window, initial)
        XCTAssertEqual(video.lastWindow, latest)
        video.setEditorVisible(false)
        XCTAssertEqual(updates, 1)
        XCTAssertEqual(video.window, latest)

        video.setEditorVisible(true)
        video.observe(nil)
        video.setPanelVisible(false)
        XCTAssertNil(video.window)
        XCTAssertEqual(video.lastWindow, latest)
        video.observe(initial)
        XCTAssertEqual(video.window, initial)
        video.setPanelVisible(true)
        video.setEditorVisible(true)
        video.observe(latest)
        video.suspend()
        video.setEditorVisible(false)
        XCTAssertNil(video.window)
    }

    @MainActor
    func testEditorRetainsTheRTTFloorWithoutCountingBusySamplesAsPressure() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        var time = 0
        video.now = { time }
        video.setAutomaticBitrate(true)
        video.setEditorVisible(true)
        for rtt in [5, 55, 55] {
            time += 1_000
            video.observe(.trace(rtt: rtt))
        }
        video.setEditorVisible(false)
        time += 1_000
        video.observe(.trace(rtt: 55))
        XCTAssertEqual(peer.commands.count, 3)
        time += 1_000
        video.observe(.trace(rtt: 55))
        XCTAssertEqual(peer.commands.count, 4)
        XCTAssertEqual(try peer.last(.bitrate).value, 9_000)
    }

    @MainActor
    func testContradictoryResizeRejectionWaitsForRollbackWithoutSavingTheRequestedSize() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        video.setResolution(peer.tablet)
        try peer.reply(peer.last(.resolution), status: 2, value: peer.tablet.packed)
        video.receive(.presented(peer.tablet))
        XCTAssertTrue(video.resizing)
        video.resizeTimeout()
        let restore = try peer.last(.resolution)
        XCTAssertEqual(restore.value, peer.wide.packed)
        peer.reply(restore)
        video.receive(.presented(peer.wide))
        XCTAssertEqual(video.profile.size, peer.wide)
        XCTAssertFalse(video.isBusy)
    }

    @MainActor
    func testUnknownHostCanSaveDeferredEditsWithoutSendingACommand() async throws {
        let peer = Peer()
        defer { peer.finish() }
        peer.activate()
        let video = peer.controls
        var saved: AppleVideoPreferences?
        video.monitor(profile: AppleLANQuality.balanced.video, automatic: false,
                      sample: { nil }, busy: { false }) { active, next in
            XCTAssertEqual(active.profile, AppleLANQuality.balanced.video)
            saved = next
        }
        video.setPanelVisible(true)
        for kind in AppleVideoSetting.allCases where kind != .cursor { try peer.reply(peer.last(kind), status: 1) }
        let next = AppleVideoPreferences(profile: AppleLANQuality.clarity.video, automaticBitrate: true)
        XCTAssertFalse(video.canApply(next))
        video.saveForNextConnection(next)
        XCTAssertEqual(saved, next)
        XCTAssertEqual(video.deferred, next)
        XCTAssertFalse(video.canApply(next))
        XCTAssertEqual(video.profile, AppleLANQuality.balanced.video)
        XCTAssertFalse(video.automaticBitrate)
        XCTAssertTrue(peer.commands.allSatisfy { $0.value == 0 })
        video.suspend()
        XCTAssertEqual(video.deferred, next)
        video.startSession()
        XCTAssertNil(video.deferred)
    }

    @MainActor
    func testDeferredResizeAllowsAnIndependentLiveRateEditAndCanBeReverted() async throws {
        let peer = Peer()
        defer { peer.finish() }
        peer.activate()
        let video = peer.controls
        var saved: [(AppleVideoPreferences, AppleVideoPreferences)] = []
        video.monitor(profile: AppleLANQuality.balanced.video, automatic: false,
                      sample: { nil }, busy: { false }) { saved.append(($0, $1)) }
        video.setPanelVisible(true)
        try peer.reply(peer.last(.resolution), status: 1)
        try peer.reply(peer.last(.bitrate), value: 15_000)
        try peer.reply(peer.last(.frameRate), value: 60)
        let tablet = try XCTUnwrap(video.profile.changing(size: peer.tablet))
        let pending = AppleVideoPreferences(profile: tablet, fitDisplay: true)
        XCTAssertFalse(video.canApply(pending))
        video.saveForNextConnection(pending)

        let edited = AppleVideoPreferences(profile: try XCTUnwrap(tablet.changing(bitrateKbps: 21_125)),
                                           fitDisplay: true, automaticBitrate: true)
        XCTAssertTrue(video.canApply(edited))
        video.apply(edited)
        let change = try peer.last(.bitrate)
        XCTAssertEqual(change.value, 21_125)
        peer.reply(change, status: 3, value: 15_000)
        XCTAssertEqual(video.deferred, pending)
        XCTAssertEqual(saved.count, 1)
        video.apply(edited)
        try peer.reply(peer.last(.bitrate))
        XCTAssertEqual(saved.count, 2)
        let active = try XCTUnwrap(saved.last?.0)
        XCTAssertEqual(active.profile.size, peer.wide)
        XCTAssertFalse(active.fitDisplay)
        XCTAssertEqual(active.profile.bitrateKbps, 21_125)
        XCTAssertTrue(active.automaticBitrate)
        XCTAssertEqual(saved.last?.1, edited)
        XCTAssertEqual(video.deferred, edited)
        XCTAssertFalse(video.canApply(edited))

        video.apply(active)
        XCTAssertNil(video.deferred)
        XCTAssertEqual(saved.last?.1, active)
        XCTAssertEqual(peer.commands.count, 5)
    }

    @MainActor
    func testHighRateLaunchChecksHostCeilingWithoutOverwritingSavedPreference() async throws {
        let peer = Peer()
        defer { peer.finish() }
        peer.activate()
        let video = peer.controls
        let profile = try XCTUnwrap(video.profile.changing(fps: 120))
        video.monitor(profile: profile, automatic: false, sample: { nil }, busy: { false }) { _, _ in
            XCTFail("A read-only FPS response must not save a change")
        }
        XCTAssertEqual(video.streamFPS, 120)
        let query = try peer.last(.frameRate)
        XCTAssertEqual(query.value, 0)
        peer.reply(query, value: 60)
        XCTAssertEqual(video.streamFPS, 60)
        XCTAssertEqual(video.profile.fps, 120)
        video.displayChanged()
        let afterSwitch = try peer.last(.frameRate)
        XCTAssertNotEqual(afterSwitch.id, query.id)
        peer.reply(afterSwitch, value: 90)
        peer.reply(query, value: 120)
        XCTAssertEqual(video.streamFPS, 90)
        XCTAssertEqual(video.profile.fps, 120)
        video.setPanelVisible(true)
        XCTAssertNil(video.values[.frameRate])
        XCTAssertEqual(video.streamFPS, 90)
        try peer.reply(peer.last(.frameRate), value: 60)
        XCTAssertEqual(video.streamFPS, 60)
        video.suspend()
        XCTAssertEqual(video.streamFPS, 120)
    }

    @MainActor
    func testCodecOnlyTakesEffectOnNewLaunchWhileConfirmedFPSUpdatesDisplay() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        var next = video.preferred
        next.codec = .h264
        XCTAssertFalse(video.canApply(next))
        video.apply(next)
        XCTAssertNil(video.deferred)
        video.saveForNextConnection(next)
        XCTAssertEqual(peer.commands.count, 3)
        next.profile = try XCTUnwrap(next.profile.changing(fps: 120))
        XCTAssertTrue(video.canApply(next))
        video.apply(next)
        XCTAssertEqual(video.streamFPS, 60)
        try peer.reply(peer.last(.frameRate), status: 2, value: 60)
        XCTAssertEqual(video.streamFPS, 60)
        video.apply(next)
        try peer.reply(peer.last(.frameRate))
        XCTAssertEqual(video.streamFPS, 120)
        XCTAssertEqual(video.preferred.codec, .automatic)
        XCTAssertEqual(video.deferred, next)
        XCTAssertEqual(peer.commands.count, 5)
    }

    @MainActor
    func testDeferredBitrateDoesNotChangeALiveCeilingOnAnUnrelatedFrameRateEdit() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        let next = AppleVideoPreferences(profile: try XCTUnwrap(video.profile.changing(bitrateKbps: 10_000)),
                                          automaticBitrate: true)
        video.saveForNextConnection(next)
        var edit = next
        edit.profile = try XCTUnwrap(edit.profile.changing(fps: 120))
        video.apply(edit)
        try peer.reply(peer.last(.frameRate))
        XCTAssertEqual(video.preferred.profile.fps, 120)
        XCTAssertEqual(video.ceilingKbps, 15_000)
        XCTAssertFalse(video.automaticBitrate)
        XCTAssertEqual(video.deferred, edit)
        XCTAssertEqual(peer.commands.count, 4)
    }

    @MainActor
    func testProbeAndHostCapabilitiesGateWritesIndependently() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        peer.activate()
        XCTAssertTrue(peer.commands.isEmpty)
        video.setPanelVisible(true)
        XCTAssertEqual(peer.commands.count, 3)
        XCTAssertTrue(peer.commands.allSatisfy { $0.value == 0 && $0.id != 0 })
        try peer.reply(peer.last(.frameRate), status: 1)
        try peer.reply(peer.last(.bitrate), value: 15_000)
        try peer.reply(peer.last(.resolution), value: peer.wide.packed)
        XCTAssertTrue(video.unsupported.contains(.frameRate))
        video.setFrameRate(30)
        video.setBitrate(499)
        video.setResolution(peer.tablet) // No presentation to validate the current mode yet.
        XCTAssertEqual(peer.commands.count, 3)
        video.receive(.presented(peer.wide))
        video.setBitrate(20_000)
        let edit = try peer.last(.bitrate)
        XCTAssertEqual(edit.value, 20_000)
        video.receive(.result(.bitrate, id: edit.id &+ 100, status: 0, value: edit.value))
        XCTAssertTrue(video.isBusy)
        peer.reply(edit, status: 3, value: 15_000)
        XCTAssertEqual(video.values[.bitrate], 15_000)
        XCTAssertNotNil(video.notice)
        XCTAssertFalse(video.isBusy)
    }

    @MainActor
    func testTimedOutWriteVerifiesWithANewQueryAndIgnoresTheLateWriteReply() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open()
        video.setFrameRate(30)
        let edit = try peer.last(.frameRate)
        XCTAssertEqual(edit.value, 30)
        video.timeout(.frameRate, id: edit.id)
        let verification = try peer.last(.frameRate)
        XCTAssertNotEqual(verification.id, edit.id)
        XCTAssertEqual(verification.value, 0)
        peer.reply(edit)
        XCTAssertTrue(video.isBusy)
        peer.reply(verification, value: 30)
        XCTAssertEqual(video.values[.frameRate], 30)
        XCTAssertFalse(video.isBusy)
        XCTAssertEqual(peer.commands.filter { $0.value != 0 }.count, 1)
    }

    @MainActor
    func testUnknownRateAfterLostVerificationRequiresFreshProbeBeforeEditing() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open()
        video.setBitrate(25_000)
        let edit = try peer.last(.bitrate)
        peer.reply(edit, status: 4)
        peer.reply(edit, value: 400)
        XCTAssertTrue(video.isBusy)
        video.timeout(.bitrate, id: edit.id)
        let probe = try peer.last(.bitrate)
        video.timeout(.bitrate, id: probe.id)
        peer.reply(probe, value: 25_000)
        XCTAssertFalse(video.isBusy)
        XCTAssertNil(video.values[.bitrate])
        XCTAssertFalse(video.canSet(.bitrate))
        video.setBitrate(10_000)
        XCTAssertEqual(peer.commands.filter { $0.value != 0 }.count, 1)
    }

    @MainActor
    func testTemporaryDisplayFitWaitsForConfirmationAndPreservesPreferences() throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open()
        let original = video.preferred
        let later = AppleVideoPreferences(profile: original.profile.changing(fps: 120)!, fitDisplay: true)
        video.saveForNextConnection(later)
        video.fitStream(to: peer.wide)
        video.fitStream(to: Size(width: 0, height: 640))
        XCTAssertFalse(video.isBusy)
        video.fitStream(to: Size(width: 1200, height: 1600))
        let command = try peer.last(.resolution)
        XCTAssertEqual(command.value, peer.tablet.packed)
        peer.reply(command)
        XCTAssertTrue(video.isBusy)
        video.fitStream(to: peer.wide)
        XCTAssertEqual(peer.commands.filter { $0.value != 0 }.count, 1)
        video.receive(.presented(peer.tablet))
        XCTAssertEqual(video.resolution, peer.tablet)
        XCTAssertFalse(video.isBusy)
        XCTAssertEqual(video.preferred, original)
        XCTAssertEqual(video.deferred, later)
        XCTAssertTrue(peer.actions.isEmpty)
    }

    @MainActor
    func testFullScreenGameRefitsViewportOnEachPresentedSizeChangeWithoutEditingSettings() throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        let revision = video.viewportRevision
        try peer.open()
        video.setFrameRate(30)
        try peer.reply(peer.last(.frameRate))
        XCTAssertEqual(video.streamFPS, 30)
        video.setPanelVisible(false)
        video.receive(.presented(peer.wide))
        video.receive(.presented(Size(width: 0, height: 0)))
        XCTAssertEqual(video.viewportRevision, revision)

        let settings = video.preferred
        let count = peer.commands.count
        video.receive(.presented(peer.tablet))
        video.receive(.presented(peer.tablet))
        XCTAssertEqual(video.viewportRevision, revision + 1)
        XCTAssertEqual(video.presented, peer.tablet)
        XCTAssertEqual(video.resolution, peer.wide)
        video.receive(.presented(peer.wide))
        XCTAssertEqual(video.viewportRevision, revision + 2)
        XCTAssertEqual(video.preferred, settings)
        XCTAssertEqual(peer.commands.count, count)

        video.suspend()
        video.receive(.presented(peer.tablet))
        peer.activate()
        video.receive(.presented(peer.tablet))
        XCTAssertEqual(video.viewportRevision, revision + 2)
    }

    @MainActor
    func testResolutionRequiresBothReplyAndPresentationInEitherOrder() async throws {
        for replyFirst in [true, false] {
            let peer = Peer()
            defer { peer.finish() }
            let video = peer.controls
            try peer.open()
            let revision = video.viewportRevision
            video.setResolution(peer.tablet)
            let edit = try peer.last(.resolution)
            XCTAssertEqual(edit.value, peer.tablet.packed)
            if replyFirst { peer.reply(edit) } else { video.receive(.presented(peer.tablet)) }
            XCTAssertTrue(video.isBusy)
            XCTAssertEqual(video.viewportRevision, revision)
            video.setBitrate(30_000)
            XCTAssertEqual(peer.commands.filter { $0.value != 0 }.count, 1)
            if replyFirst { video.receive(.presented(peer.tablet)) } else { peer.reply(edit) }
            XCTAssertEqual(video.resolution, peer.tablet)
            XCTAssertEqual(video.presented, peer.tablet)
            XCTAssertFalse(video.isBusy)
            video.receive(.presented(peer.tablet))
            XCTAssertEqual(video.viewportRevision, revision + 1)
            XCTAssertTrue(peer.actions.isEmpty)
        }
    }

    @MainActor
    func testRestoreCannotUseAnOldPresentationAndDoesNotLoop() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open()
        let revision = video.viewportRevision
        video.setResolution(peer.tablet)
        let first = try peer.last(.resolution)
        peer.reply(first)
        video.resizeTimeout()
        let restore = try peer.last(.resolution)
        XCTAssertNotEqual(restore.id, first.id)
        XCTAssertEqual(restore.value, peer.wide.packed)
        peer.reply(restore)
        XCTAssertTrue(video.isBusy)
        video.receive(.presented(peer.tablet))
        XCTAssertTrue(video.isBusy)
        XCTAssertEqual(video.viewportRevision, revision)
        video.resizeTimeout()
        video.resizeTimeout()
        XCTAssertFalse(video.isBusy)
        XCTAssertEqual(video.viewportRevision, revision + 1)
        XCTAssertNil(video.resolution)
        XCTAssertNotNil(video.notice)
        XCTAssertEqual(peer.commands.filter { $0.value != 0 }.count, 2)
    }

    @MainActor
    func testRestoredSizeRequiresANewFrameAndNeverSynchronizesTheVirtualDesktop() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open(virtual: true)
        await waitFor { video.virtualDesktop != nil }
        video.matchVirtual(peer.tablet)
        let edit = try peer.last(.resolution)
        video.receive(.presented(peer.tablet))
        video.resizeTimeout()
        let restore = try peer.last(.resolution)
        peer.reply(edit)
        video.receive(.presented(peer.wide))
        XCTAssertTrue(video.isBusy)
        peer.reply(restore)
        XCTAssertFalse(video.isBusy)
        XCTAssertEqual(video.resolution, peer.wide)
        XCTAssertFalse(video.changingVirtual)
        XCTAssertEqual(peer.actions, [.desktop])
    }

    @MainActor
    func testReopeningAfterDisplaySwitchDoesNotReuseThePreviousEncoderProbe() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        peer.activate()
        video.setPanelVisible(true)
        let stale = try peer.last(.frameRate)
        try peer.reply(peer.last(.bitrate), status: 1)
        video.setPanelVisible(false)
        video.setPanelVisible(true)
        XCTAssertEqual(peer.commands.count, 6)
        XCTAssertTrue(video.unsupported.isEmpty)
        peer.reply(stale, value: 60)
        XCTAssertNil(video.values[.frameRate])
        try peer.reply(peer.last(.frameRate), value: 30)
        XCTAssertEqual(video.values[.frameRate], 30)
    }

    @MainActor
    func testSuspendClearsProbesAndInFlightCallbacksCannotCompleteNewRequests() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open()
        video.setBitrate(35_000)
        let old = try peer.last(.bitrate)
        video.suspend()
        XCTAssertFalse(video.isBusy)
        XCTAssertNil(video.presented)
        XCTAssertTrue(video.values.isEmpty)
        video.receive(.presented(peer.tablet))
        XCTAssertNil(video.presented)
        peer.activate()
        video.setPanelVisible(true)
        let current = try peer.last(.bitrate)
        XCTAssertNotEqual(current.id, old.id)
        peer.reply(old)
        video.timeout(.bitrate, id: old.id)
        XCTAssertNil(video.values[.bitrate])
        peer.reply(current, value: 15_000)
        XCTAssertEqual(video.values[.bitrate], 15_000)
    }

    @MainActor
    func testVirtualMatchRequiresAnAdvertisedModeAndConfirmedStreamBeforeDesktopWrite() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open(virtual: true)
        await waitFor { video.virtualDesktop != nil }
        video.matchVirtual(Size(width: 1440, height: 900))
        XCTAssertFalse(video.isBusy)
        XCTAssertEqual(peer.commands.count, 3)
        video.matchVirtual(peer.tablet)
        let edit = try peer.last(.resolution)
        XCTAssertEqual(edit.value, peer.tablet.packed)
        peer.reply(edit)
        XCTAssertFalse(video.changingVirtual)
        XCTAssertEqual(peer.actions, [.desktop])
        video.receive(.presented(peer.tablet))
        await waitFor { !video.isBusy }
        XCTAssertEqual(peer.actions, [.desktop, .virtual(peer.tablet)])
        XCTAssertEqual(video.resolution, peer.tablet)
        XCTAssertEqual(video.virtualDesktop?.size, peer.tablet)
        XCTAssertEqual(video.virtualDesktop?.modes, [peer.tablet])
        XCTAssertEqual(video.matchedVirtualSize, peer.tablet)
        video.setVirtualAccess(false)
        XCTAssertNil(video.matchedVirtualSize)
        XCTAssertNil(video.notice)
    }

    @MainActor
    func testVirtualReplyCannotConfirmAMatchAfterThePresentedSizeChanged() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open(virtual: true)
        await waitFor { video.virtualDesktop != nil }
        peer.hold = .virtual(peer.tablet)
        video.matchVirtual(peer.tablet)
        try peer.reply(peer.last(.resolution))
        video.receive(.presented(peer.tablet))
        await waitFor { peer.waiting }
        video.receive(.presented(peer.wide))
        peer.release(.desktop(AppleLANDesktop(size: peer.tablet, isVirtual: true, modes: [])))
        await waitFor { !video.isBusy }
        XCTAssertEqual(video.virtualDesktop?.size, peer.tablet)
        XCTAssertNil(video.matchedVirtualSize)
        XCTAssertNil(video.notice)
        video.receive(.presented(peer.tablet))
        XCTAssertEqual(video.matchedVirtualSize, peer.tablet)
        video.receive(.presented(peer.wide))
        XCTAssertNil(video.matchedVirtualSize)
    }

    @MainActor
    func testExplicitStreamResizeDoesNotChangeVirtualDisplayAndRefusalKeepsStreamSize() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open(virtual: true)
        await waitFor { video.virtualDesktop != nil }
        video.setResolution(peer.tablet)
        video.receive(.presented(peer.tablet))
        try peer.reply(peer.last(.resolution))
        XCTAssertFalse(video.isBusy)
        XCTAssertEqual(peer.actions, [.desktop])
        peer.hold = .virtual(peer.tablet)
        video.matchVirtual(peer.tablet)
        await waitFor { peer.waiting }
        peer.release(.unavailable(""))
        await waitFor { peer.returned && !video.isBusy }
        XCTAssertNotNil(video.notice)
        XCTAssertEqual(video.resolution, peer.tablet)
        XCTAssertEqual(peer.commands.filter { $0.value != 0 }.count, 1)
        XCTAssertEqual(peer.actions.filter { $0 == .virtual(peer.tablet) }.count, 1)
    }

    @MainActor
    func testLosingPrivacyBeforePresentationInvalidatesTheDesktopEditEvenAfterReentry() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open(virtual: true)
        await waitFor { video.virtualDesktop != nil }
        video.matchVirtual(peer.tablet)
        try peer.reply(peer.last(.resolution))
        video.setVirtualAccess(false)
        XCTAssertNil(video.virtualDesktop)
        video.setVirtualAccess(true)
        await waitFor { video.virtualDesktop != nil }
        video.receive(.presented(peer.tablet))
        await waitFor { !video.isBusy }
        XCTAssertEqual(video.resolution, peer.tablet)
        XCTAssertEqual(peer.actions, [.desktop, .desktop])
    }

    @MainActor
    func testDesktopQueryOnlyRunsWithAccessAndAnOpenPanelAndDropsLateReply() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open()
        XCTAssertFalse(video.loadingDesktop)
        video.setPanelVisible(false)
        video.setVirtualAccess(true)
        XCTAssertFalse(video.loadingDesktop)
        peer.hold = .desktop
        video.setPanelVisible(true)
        await waitFor { peer.waiting }
        video.suspend()
        peer.release(.desktop(AppleLANDesktop(size: peer.wide, isVirtual: true, modes: [peer.tablet])))
        await waitFor { peer.returned }
        XCTAssertNil(video.virtualDesktop)
        XCTAssertFalse(video.loadingDesktop)
        XCTAssertEqual(peer.actions, [.desktop])
    }
}
