// SPDX-License-Identifier: GPL-3.0-only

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
    func testAutomaticWriteUsesTwoBoundedReadbacksWithoutPanelOrPersistence() async throws {
        let peer = Peer()
        defer { peer.finish() }
        peer.activate()
        let video = peer.controls
        var time = 0
        video.now = { time }
        video.monitor(profile: AppleLANQuality.balanced.video, automatic: true,
                      sample: { nil }, busy: { false }) { _ in XCTFail("Unexpected preference write") }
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
    }

    @MainActor
    func testOnlyAcceptedManualSettingsBecomeNextLaunchDefaults() async throws {
        let peer = Peer()
        defer { peer.finish() }
        try peer.open()
        let video = peer.controls
        var saved: [(AppleVideoProfile, Bool)] = []
        video.monitor(profile: AppleLANQuality.balanced.video, automatic: false,
                      sample: { nil }, busy: { false }) { saved.append(($0.profile, $0.automaticBitrate)) }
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
        video.setPanelVisible(true)
        for kind in AppleVideoSetting.allCases where kind != .cursor { try peer.reply(peer.last(kind), status: 1) }
        let next = AppleVideoPreferences(profile: AppleLANQuality.clarity.video, automaticBitrate: true)
        XCTAssertFalse(video.canApply(next))
        video.saveForNextConnection(next)
        XCTAssertEqual(video.preferred, next)
        XCTAssertFalse(video.automaticBitrate)
        XCTAssertTrue(peer.commands.allSatisfy { $0.value == 0 })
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
            video.setBitrate(30_000)
            XCTAssertEqual(peer.commands.filter { $0.value != 0 }.count, 1)
            if replyFirst { video.receive(.presented(peer.tablet)) } else { peer.reply(edit) }
            XCTAssertEqual(video.resolution, peer.tablet)
            XCTAssertEqual(video.presented, peer.tablet)
            XCTAssertFalse(video.isBusy)
            XCTAssertGreaterThan(video.viewportRevision, revision)
            XCTAssertTrue(peer.actions.isEmpty)
        }
    }

    @MainActor
    func testRestoreCannotUseAnOldPresentationAndDoesNotLoop() async throws {
        let peer = Peer()
        defer { peer.finish() }
        let video = peer.controls
        try peer.open()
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
        video.resizeTimeout()
        video.resizeTimeout()
        XCTAssertFalse(video.isBusy)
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
