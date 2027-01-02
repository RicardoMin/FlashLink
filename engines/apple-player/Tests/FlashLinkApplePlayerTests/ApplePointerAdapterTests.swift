// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
@testable import FlashLinkApplePlayer
import Foundation
import XCTest
#if canImport(UIKit)
import AVFoundation
import UIKit
#endif

final class ApplePointerAdapterTests: XCTestCase {
    private enum Event: Equatable {
        case position(Int16, Int16)
        case move(Int16, Int16)
        case button(RemoteMouseButton, Bool)
        case vertical(Int16)
        case horizontal(Int16)
    }

    // Synchronous test sink. No networking, system mouse, or simulated UIKit contacts.
    private final class Sink: StreamingInputForwarding, @unchecked Sendable {
        var events: [Event] = []
        var rejectDown = false

        func sendMousePosition(x: Int16, y: Int16, referenceWidth: Int16, referenceHeight: Int16) -> Int32 {
            events.append(.position(x, y))
            return 0
        }
        func sendMouseButton(pressed: Bool, button: RemoteMouseButton) -> Int32 {
            events.append(.button(button, pressed))
            return pressed && rejectDown ? -1 : 0
        }
        func sendHighResScroll(vertical: Int16) -> Int32 {
            events.append(.vertical(vertical))
            return 0
        }
        func sendHighResHScroll(horizontal: Int16) -> Int32 {
            events.append(.horizontal(horizontal))
            return 0
        }
        func sendMouseMove(deltaX: Int16, deltaY: Int16) -> Int32 {
            events.append(.move(deltaX, deltaY))
            return 0
        }
        func sendTouchEvent(eventType: UInt8, pointerId: UInt32, x: Float, y: Float, pressure: Float,
                            contactAreaMajor: Float, contactAreaMinor: Float, rotation: UInt16) -> Int32 {
            XCTFail("An indirect pointer must not generate native touches")
            return -1
        }
        func sendKeyboardEvent(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers, flags: Int8) -> Int32 { 0 }
        func sendUtf8Text(_ text: String) -> Int32 { 0 }
        func sendMultiControllerEvent(controllerNumber: Int16, activeGamepadMask: Int16,
                                      state: RemoteGamepadState) -> Int32 { 0 }
        func hostFeatureFlags() -> UInt32 { 0 }
    }

    private let first = ObjectIdentifier(ApplePointerAdapter.self)
    private let second = ObjectIdentifier(ApplePointerAdapterTests.self)
    private let center = CGPoint(x: 100, y: 100)

    private func makePointer(clock: TapReleaseClock = TapReleaseClock()) -> (ApplePointerAdapter, AppleInputController, Sink) {
        let sink = Sink()
        let mapper = VideoCoordinateMapper(layout: VideoViewportLayout(
            containerSize: CGSize(width: 200, height: 200), videoSize: CGSize(width: 200, height: 100)
        ))
        let input = AppleInputController(coordinateMapper: mapper, forwarder: sink, scheduleRelease: clock.schedule)
        input.setInputEnabled(true)
        return (ApplePointerAdapter(input: input), input, sink)
    }

    func testDesktopDoubleClickAbsorbsFingerJitterButNotANewTarget() {
        let clock = TapReleaseClock()
        let (_, input, sink) = makePointer(clock: clock)
        input.coordinateMapper.updateVideoSize(CGSize(width: 2000, height: 1000))
        let engine = MobileTouchGestureEngine(inputController: input)
        func tap(_ point: CGPoint, _ time: Double) {
            engine.touchBegan(id: 1, at: point, timestamp: time)
            engine.touchEnded(id: 1, at: point, timestamp: time + 0.04)
        }
        tap(center, 0)
        XCTAssertEqual(sink.events, [.position(1000, 500), .button(.left, true)])
        clock.fire()
        tap(CGPoint(x: 105, y: 103), 0.2)
        clock.fire()
        let click: [Event] = [.position(1000, 500), .button(.left, true), .button(.left, false)]
        XCTAssertEqual(sink.events, click + click)
        sink.events = []
        tap(CGPoint(x: 105, y: 103), 0.35)
        clock.fire()
        tap(CGPoint(x: 130, y: 103), 0.5)
        clock.fire()
        tap(CGPoint(x: 136, y: 103), 1)
        clock.fire()
        // Map the inclusive pixel range 0...1999 and 0...999.
        XCTAssertEqual(sink.events.filter { if case .position = $0 { return true }; return false },
                       [.position(1049, 529), .position(1299, 529), .position(1359, 529)])
        XCTAssertFalse(input.hasHeldInputs)
    }

    func testDoubleClickDoesNotSpanFocusChangesViewportSwitchesOrOtherInput() {
        for interruption in 0...5 {
            let clock = TapReleaseClock()
            let (pointer, input, sink) = makePointer(clock: clock)
            let engine = MobileTouchGestureEngine(inputController: input)
            engine.touchBegan(id: 1, at: center, timestamp: 0)
            engine.touchEnded(id: 1, at: center, timestamp: 0.06)
            switch interruption {
            case 0: input.releaseAllInputs()
            case 1: input.coordinateMapper.updateVideoSize(CGSize(width: 400, height: 200))
            case 2: pointer.hover(at: center)
            case 3:
                engine.interactionMode = .trackpad
                engine.interactionMode = .directTouch
            case 4:
                engine.touchBegan(id: 2, at: center, timestamp: 0.08)
                engine.touchCancelled(id: 2, at: center, timestamp: 0.1)
            default:
                engine.touchBegan(id: 2, at: center, timestamp: 0.08)
                engine.touchBegan(id: 3, at: center, timestamp: 0.09)
                engine.touchEnded(id: 2, at: center, timestamp: 0.1)
                engine.touchEnded(id: 3, at: center, timestamp: 0.11)
            }
            let point = CGPoint(x: 106, y: 100)
            engine.touchBegan(id: 4, at: point, timestamp: 0.16)
            engine.touchEnded(id: 4, at: point, timestamp: 0.22)
            clock.fire()
            XCTAssertTrue(input.isMouseButtonPressed(.left))
            clock.fire()
            XCTAssertEqual(Array(sink.events.suffix(3)), [
                interruption == 1 ? .position(211, 100) : .position(105, 50),
                .button(.left, true), .button(.left, false)
            ])
            XCTAssertFalse(input.hasHeldInputs)
        }
    }

    func testExternalMouseCanClaimButtonDuringTapAndStaleTimerCannotReleaseIt() {
        for locked in [false, true] {
            let clock = TapReleaseClock()
            let (pointer, input, sink) = makePointer(clock: clock)
            let engine = MobileTouchGestureEngine(inputController: input)
            engine.touchBegan(id: 1, at: center, timestamp: 0)
            engine.touchEnded(id: 1, at: center, timestamp: 0.05)
            if locked {
                pointer.settings = .init(relative: true, lockPointer: true)
                pointer.beginLock(alreadyPressed: [])
                pointer.lockedButton(.left, down: true)
            } else {
                pointer.begin(first, buttons: [.left], at: center)
            }
            clock.fire()
            engine.cancelAllGestures()
            XCTAssertTrue(input.isMouseButtonPressed(.left))
            pointer.cancel()
            XCTAssertEqual(sink.events.filter { if case .button = $0 { return true }; return false }, [
                .button(.left, true), .button(.left, false), .button(.left, true), .button(.left, false)
            ])
            XCTAssertFalse(input.hasHeldInputs)
        }
    }

    func testFailedTapNeverClaimsAnExistingButtonOrAnchorsAnotherClick() {
        let clock = TapReleaseClock()
        let (_, input, sink) = makePointer(clock: clock)
        let engine = MobileTouchGestureEngine(inputController: input)
        sink.rejectDown = true
        engine.touchBegan(id: 1, at: center, timestamp: 0)
        engine.touchEnded(id: 1, at: center, timestamp: 0.04)
        XCTAssertFalse(input.hasHeldInputs)
        sink.rejectDown = false
        let point = CGPoint(x: 105, y: 100)
        engine.touchBegan(id: 2, at: point, timestamp: 0.15)
        engine.touchEnded(id: 2, at: point, timestamp: 0.18)
        clock.fire()
        XCTAssertEqual(Array(sink.events.suffix(3)), [.position(104, 50), .button(.left, true), .button(.left, false)])
        input.handleMouseButton(.left, pressed: true)
        sink.events = []
        engine.touchBegan(id: 3, at: center, timestamp: 0.3)
        engine.touchEnded(id: 3, at: center, timestamp: 0.35)
        engine.cancelAllGestures()
        XCTAssertTrue(sink.events.isEmpty)
        XCTAssertTrue(input.isMouseButtonPressed(.left))
        input.releaseAllInputs()
    }

    func testRelativeMovementAccumulatesFractionsAndDoesNotJumpOnReentryOrEpochChange() {
        let (pointer, input, sink) = makePointer()
        pointer.settings = ApplePointerSettings(relative: true, sensitivity: 0.5)
        pointer.hover(at: center)
        pointer.hover(at: CGPoint(x: 101, y: 99))
        pointer.hover(at: CGPoint(x: 102, y: 98))
        pointer.hover(at: CGPoint(x: 115, y: 10)) // bar
        pointer.hover(at: center)
        pointer.hover(at: CGPoint(x: 101, y: 100))
        pointer.endHover()
        pointer.hover(at: CGPoint(x: 163, y: 72))
        pointer.hover(at: CGPoint(x: 164, y: 72))
        input.releaseAllInputs()
        pointer.hover(at: center)
        pointer.hover(at: CGPoint(x: 104, y: 102))
        XCTAssertEqual(sink.events, [.move(1, -1), .move(2, 1)])
        XCTAssertEqual(ApplePointerSettings(sensitivity: .nan).sensitivity, 1)
        XCTAssertEqual(ApplePointerSettings(sensitivity: 1_000).sensitivity, 4)
    }

    func testRelativeDragUsesButtonEdgesWithoutWarpingAndCancelsOnModeChange() {
        let (pointer, input, sink) = makePointer()
        pointer.settings = ApplePointerSettings(relative: true, sensitivity: 2)
        pointer.begin(first, buttons: [.left], at: CGPoint(x: 50, y: 5))
        pointer.move(first, to: center)
        pointer.end(first, at: center)
        XCTAssertTrue(sink.events.isEmpty)
        pointer.begin(first, buttons: [.right], at: center)
        pointer.move(first, to: CGPoint(x: 101, y: 103), buttons: [.left, .right])
        pointer.end(first, at: CGPoint(x: 101, y: 104))
        pointer.begin(second, buttons: [.x1], at: center)
        pointer.settings = ApplePointerSettings()
        pointer.end(second, at: center)
        pointer.hover(at: center)
        XCTAssertFalse(input.hasHeldInputs)
        XCTAssertEqual(sink.events, [.button(.right, true), .move(2, 6), .button(.left, true),
                                     .move(0, 2), .button(.left, false), .button(.right, false),
                                     .button(.x1, true), .button(.x1, false), .position(100, 50)])
    }

    func testReverseWheelOnRelativePointerNeverSendsAnAbsolutePosition() {
        let (pointer, _, sink) = makePointer()
        pointer.settings = ApplePointerSettings(relative: true, reverseScroll: true)
        let config = MobileGestureConfiguration(scrollUnitsPerPoint: 1)
        pointer.beginScroll(at: center)
        pointer.scroll(by: CGPoint(x: 1, y: -1), discrete: true, configuration: config)
        pointer.endScroll()
        pointer.beginScroll(at: center)
        pointer.scroll(by: CGPoint(x: -3, y: 7), discrete: false, configuration: config)
        pointer.endScroll()
        pointer.beginScroll(at: CGPoint(x: 0, y: 0))
        pointer.scroll(by: CGPoint(x: 1, y: 1), discrete: true, configuration: config)
        XCTAssertEqual(sink.events, [.vertical(120), .horizontal(120), .vertical(-7), .horizontal(-3)])
    }

    func testHoverAndSecondaryDragReleaseAcrossBlackBar() {
        let (pointer, input, sink) = makePointer()
        pointer.hover(at: CGPoint(x: 0, y: 50))
        pointer.begin(first, buttons: [.right], at: center)
        pointer.hover(at: CGPoint(x: 10, y: 60))
        pointer.move(first, to: CGPoint(x: 200, y: 150))
        pointer.end(first, at: CGPoint(x: 200, y: 170))
        pointer.end(first, at: center)
        XCTAssertEqual(sink.events, [
            .position(0, 0), .position(100, 50), .button(.right, true),
            .position(199, 99), .position(199, 99), .button(.right, false)
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    func testBlackBarDoesNotAcquirePointerWhenDraggingIntoVideo() {
        let (pointer, _, sink) = makePointer()
        let bar = CGPoint(x: 90, y: 40)
        pointer.hover(at: bar)
        pointer.begin(first, buttons: [.left], at: bar)
        pointer.move(first, to: center)
        pointer.end(first, at: center)
        pointer.beginScroll(at: bar)
        pointer.scroll(by: CGPoint(x: 0, y: 3), discrete: true, configuration: .init())
        pointer.begin(second, buttons: [], at: center)
        pointer.end(second, at: center)
        XCTAssertTrue(sink.events.isEmpty)
    }

    func testZoomedDragClampsToVisiblePartOfDesktop() {
        let (pointer, input, sink) = makePointer()
        _ = input.coordinateMapper.updateZoomTransform(.init(scale: 2, translation: CGPoint(x: -100, y: -50)))
        pointer.begin(first, buttons: [.left], at: .zero)
        pointer.move(first, to: CGPoint(x: -70, y: 100))
        pointer.end(first, at: CGPoint(x: 310, y: 280))
        XCTAssertEqual(sink.events, [
            .position(50, 0), .button(.left, true), .position(50, 50),
            .position(149, 99), .button(.left, false)
        ])
    }

    func testCancelReleasesOnceAndStaleUpCannotEndNextDrag() {
        let (pointer, input, sink) = makePointer()
        pointer.begin(first, buttons: [.left], at: center)
        pointer.cancel()
        input.releaseAllInputs()
        pointer.begin(second, buttons: [.left], at: center)
        pointer.move(first, to: CGPoint(x: 30, y: 60))
        pointer.end(first, at: center)
        XCTAssertTrue(input.hasHeldInputs)
        input.setInputEnabled(false)
        pointer.cancel()
        pointer.hover(at: center)
        pointer.begin(first, buttons: [.right], at: center)
        XCTAssertFalse(pointer.isTracking)
        XCTAssertFalse(input.hasHeldInputs)
        let once: [Event] = [.position(100, 50), .button(.left, true), .button(.left, false)]
        XCTAssertEqual(sink.events, once + once)
    }

    func testRejectedPressAndExistingGestureDoNotSendExtraUp() {
        let (pointer, input, sink) = makePointer()
        sink.rejectDown = true
        pointer.begin(first, buttons: [.left], at: center)
        pointer.move(first, to: center)
        pointer.end(first, at: center)
        XCTAssertFalse(input.hasHeldInputs)
        sink.rejectDown = false
        input.handleMouseButton(.left, pressed: true)
        pointer.begin(second, buttons: [.left], at: center)
        pointer.cancel()
        XCTAssertTrue(input.hasHeldInputs)
        input.releaseAllInputs()
        XCTAssertEqual(sink.events, [
            .position(100, 50), .button(.left, true), .button(.left, true), .button(.left, false)
        ])
    }

    func testUIKitMaskOrderAndIndependentReleasesForChordsAndExtraButtons() {
        XCTAssertEqual(ApplePointerAdapter.buttons(mask: 1), [.left])
        XCTAssertEqual(ApplePointerAdapter.buttons(mask: 2), [.right])
        XCTAssertEqual(ApplePointerAdapter.buttons(mask: 4), [.middle])
        XCTAssertEqual(ApplePointerAdapter.buttons(mask: 8 | 16 | 32), [.x1, .x2])
        let (pointer, input, sink) = makePointer()
        pointer.begin(first, buttons: [.left], at: center)
        pointer.move(first, to: center, buttons: [.left, .right])
        pointer.move(first, to: center, buttons: [.left, .right])
        pointer.move(first, to: center, buttons: [.right, .middle, .x2])
        XCTAssertFalse(input.isMouseButtonPressed(.left))
        XCTAssertTrue(input.isMouseButtonPressed(.right))
        pointer.cancel()
        pointer.end(first, at: center)
        XCTAssertFalse(input.hasHeldInputs)
        XCTAssertEqual(sink.events.filter { if case .button = $0 { return true }; return false }, [
            .button(.left, true), .button(.right, true), .button(.left, false),
            .button(.middle, true), .button(.x2, true),
            .button(.x2, false), .button(.middle, false), .button(.right, false)
        ])
    }

    func testNewDragCanBeginAfterResetEvenIfUIKitNeverEndedOldContact() {
        let (pointer, input, _) = makePointer()
        pointer.begin(first, buttons: [.left], at: center)
        input.releaseAllInputs()
        XCTAssertFalse(pointer.isTracking)
        pointer.begin(second, buttons: [.left], at: center)
        pointer.end(first, at: center)
        XCTAssertTrue(input.isMouseButtonPressed(.left))
        pointer.end(second, at: center)
        XCTAssertFalse(input.hasHeldInputs)
    }

    func testRejectedSecondaryDownCannotReplayOnDragOrEmitUnmatchedUp() {
        let (pointer, input, sink) = makePointer()
        pointer.begin(first, buttons: [.left], at: center)
        sink.rejectDown = true
        pointer.move(first, to: center, buttons: [.left, .right])
        sink.rejectDown = false
        pointer.move(first, to: center, buttons: [.left, .right])
        XCTAssertFalse(input.isMouseButtonPressed(.right))
        pointer.cancel()
        XCTAssertEqual(sink.events.filter { if case .button = $0 { return true }; return false }, [
            .button(.left, true), .button(.right, true), .button(.left, false)
        ])
    }

    func testStaleScrollAndDragAfterFocusResetCannotMoveOrReleaseReplacementInput() {
        let (pointer, input, sink) = makePointer()
        pointer.beginScroll(at: center)
        input.releaseAllInputs()
        pointer.scroll(by: CGPoint(x: 0, y: 12), discrete: true, configuration: .init())
        XCTAssertEqual(sink.events, [.position(100, 50)])
        pointer.begin(first, buttons: [.left], at: center)
        input.setInputEnabled(false)
        input.setInputEnabled(true)
        input.handleMouseButton(.left, pressed: true)
        let before = sink.events
        pointer.move(first, to: center, buttons: [.left, .middle])
        pointer.end(first, at: center)
        XCTAssertEqual(before, sink.events)
        XCTAssertTrue(input.isMouseButtonPressed(.left))
        input.releaseAllInputs()
    }

    func testDiscreteWheelAndFractionalTrackpadScrollStopOnCancel() {
        let (pointer, _, sink) = makePointer()
        let sample = CGPoint(x: -0.2, y: 0.2)
        pointer.beginScroll(at: center)
        pointer.scroll(by: sample, discrete: false, configuration: .init())
        pointer.scroll(by: sample, discrete: false, configuration: .init())
        pointer.cancel()
        pointer.scroll(by: sample, discrete: true, configuration: .init())
        pointer.beginScroll(at: center)
        pointer.scroll(by: sample, discrete: false, configuration: .init())
        pointer.endScroll()
        pointer.beginScroll(at: center)
        pointer.scroll(by: CGPoint(x: 8, y: -31), discrete: true, configuration: .init())
        pointer.scroll(by: .zero, discrete: true, configuration: .init())
        XCTAssertEqual(sink.events, [
            .position(100, 50), .vertical(1), .horizontal(1),
            .position(100, 50), .position(100, 50), .vertical(-120), .horizontal(-120)
        ])
    }

    func testLockRequiresRelativeModeAndKeepsRawDeltasIndependentOfZoom() {
        let (pointer, input, sink) = makePointer()
        pointer.settings = ApplePointerSettings(lockPointer: true)
        pointer.beginLock(alreadyPressed: [])
        pointer.lockedMove(dx: 10, dy: 10)
        XCTAssertFalse(pointer.isLocked)
        _ = input.coordinateMapper.updateZoomTransform(.init(scale: 3))
        pointer.settings = ApplePointerSettings(relative: true, sensitivity: 0.5, reverseScroll: true,
                                                lockPointer: true)
        pointer.beginLock(alreadyPressed: [])
        XCTAssertTrue(pointer.isLocked)
        pointer.lockedMove(dx: 1, dy: -1)
        pointer.lockedMove(dx: .nan, dy: 90)
        pointer.lockedMove(dx: 1, dy: 5)
        pointer.lockedMove(dx: 2_000, dy: -6)
        pointer.lockedScroll(x: -0.5, y: 1)
        pointer.hover(at: center)
        pointer.hover(at: CGPoint(x: 143, y: 77))
        pointer.begin(first, buttons: [.right], at: center)
        pointer.beginScroll(at: center)
        pointer.scroll(by: center, discrete: true, configuration: .init())
        pointer.cancel()
        pointer.lockedMove(dx: 80, dy: -80)
        pointer.lockedButton(.left, down: true)
        XCTAssertEqual(sink.events, [.move(1, -2), .move(1_000, 3), .vertical(-120), .horizontal(60)])
    }

    func testLockIgnoresAlreadyDownAndRejectedButtonsAndUnwindsOnce() {
        let (pointer, input, sink) = makePointer()
        pointer.settings = ApplePointerSettings(relative: true, lockPointer: true)
        pointer.beginLock(alreadyPressed: [.left])
        pointer.lockedButton(.left, down: true)
        pointer.lockedButton(.left, down: false)
        sink.rejectDown = true
        pointer.lockedButton(.middle, down: true)
        sink.rejectDown = false
        pointer.lockedButton(.middle, down: true)
        pointer.lockedButton(.middle, down: false)
        XCTAssertFalse(pointer.isTracking)
        pointer.lockedButton(.left, down: true)
        pointer.lockedButton(.x1, down: true)
        pointer.lockedButton(.x1, down: true)
        XCTAssertTrue(pointer.isTracking)
        pointer.settings = ApplePointerSettings(relative: true)
        pointer.cancel()
        XCTAssertFalse(input.hasHeldInputs)
        XCTAssertEqual(sink.events, [.button(.middle, true), .button(.left, true), .button(.x1, true),
                                     .button(.x1, false), .button(.left, false)])
    }

    func testStaleLockCannotControlOrReleaseReplacementSession() {
        let (pointer, input, sink) = makePointer()
        pointer.settings = ApplePointerSettings(relative: true, lockPointer: true)
        pointer.beginLock(alreadyPressed: [])
        pointer.lockedButton(.right, down: true)
        input.releaseAllInputs()
        input.handleMouseButton(.right, pressed: true)
        let before = sink.events
        XCTAssertFalse(pointer.isLocked)
        pointer.lockedButton(.right, down: false)
        pointer.lockedButton(.left, down: true)
        pointer.lockedMove(dx: 8, dy: 3)
        pointer.lockedScroll(x: 0, y: 2)
        pointer.cancel()
        XCTAssertEqual(sink.events, before)
        XCTAssertTrue(input.isMouseButtonPressed(.right))
        input.releaseAllInputs()
    }

    func testIndirectPinchAnchorsAndContinuousPanClampsWithoutRemoteWheel() {
        let (pointer, input, sink) = makePointer()
        pointer.beginPinch(at: CGPoint(x: 70, y: 100))
        let zoom = pointer.pinch(to: CGPoint(x: 90, y: 100), factor: 2, maxScale: 4)
        XCTAssertEqual(zoom, .init(scale: 2, translation: CGPoint(x: -50, y: -50)))
        pointer.hover(at: center)
        pointer.endPinch()
        pointer.beginScroll(at: center, continuous: true)
        let pan = pointer.scroll(by: CGPoint(x: -700, y: 500), discrete: false, configuration: .init())
        XCTAssertEqual(pan, .init(scale: 2, translation: CGPoint(x: -200, y: -50)))
        pointer.hover(at: center)
        pointer.endScroll()
        XCTAssertTrue(sink.events.isEmpty)
        pointer.beginScroll(at: center)
        pointer.scroll(by: CGPoint(x: 0, y: -1), discrete: true, configuration: .init())
        // Three quarters of the 0...199 host X range.
        XCTAssertEqual(sink.events, [.position(149, 50), .vertical(-120)])
        pointer.beginPinch(at: center)
        XCTAssertEqual(pointer.pinch(to: center, factor: 0.2, maxScale: 4), .identity)
        XCTAssertEqual(input.coordinateMapper.currentLayout.zoomTransform, .identity)
    }

    func testTrackpadGestureOptOutPreservesRemoteScrollAtAnyZoom() {
        let (pointer, input, sink) = makePointer()
        pointer.settings = ApplePointerSettings(relative: true, trackpadGestures: false)
        _ = input.coordinateMapper.updateZoomTransform(.init(scale: 2))
        pointer.beginPinch(at: center)
        XCTAssertNil(pointer.pinch(to: center, factor: 2, maxScale: 4))
        pointer.beginScroll(at: center, continuous: true)
        pointer.scroll(by: CGPoint(x: 3, y: -4), discrete: false, configuration: .init(scrollUnitsPerPoint: 1))
        XCTAssertEqual(sink.events, [.vertical(-4), .horizontal(-3)])
        XCTAssertEqual(input.coordinateMapper.currentLayout.zoomTransform.scale, 2)
    }

    func testTrackpadPinchRejectsLetterboxAndCancelsOnFocusChange() {
        let (pointer, input, sink) = makePointer()
        pointer.beginPinch(at: .zero)
        XCTAssertNil(pointer.pinch(to: center, factor: 2, maxScale: 4))
        pointer.beginPinch(at: center)
        input.releaseAllInputs()
        XCTAssertNil(pointer.pinch(to: center, factor: 2, maxScale: 4))
        pointer.cancel()
        XCTAssertEqual(input.coordinateMapper.currentLayout.zoomTransform, .identity)
        XCTAssertTrue(sink.events.isEmpty)
    }

    #if canImport(UIKit)
    func testHostInstallsPointerWithoutEnablingFingerPan() async {
        await MainActor.run {
            let input = AppleInputController(forwarder: Sink())
            input.setInputEnabled(true)
            let view = DisplayLayerHostUIView(
                displayLayer: AVSampleBufferDisplayLayer(),
                inputController: input
            )
            let recognizers = view.gestureRecognizers ?? []
            let pans = recognizers.compactMap { $0 as? UIPanGestureRecognizer }
            XCTAssertTrue(pans.contains { $0.allowedScrollTypesMask == .discrete })
            XCTAssertTrue(pans.contains { $0.allowedScrollTypesMask == .continuous })
            XCTAssertTrue(pans.allSatisfy { !$0.cancelsTouchesInView && $0.delegate != nil })
            let pinch = recognizers.compactMap { $0 as? UIPinchGestureRecognizer }.first
            XCTAssertNotNil(pinch?.delegate)
            XCTAssertEqual(pinch?.cancelsTouchesInView, false)
            let hover = recognizers.compactMap { $0 as? UIHoverGestureRecognizer }.first
            XCTAssertEqual(hover?.allowedTouchTypes, [NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)])
            input.handleMouseButton(.left, pressed: true)
            XCTAssertTrue(input.hasHeldInputs)
            view.interactionMode = .trackpad
            XCTAssertFalse(input.hasHeldInputs)
            input.handleMouseButton(.right, pressed: true)
            view.allowsRemoteInput = false
            XCTAssertFalse(input.hasHeldInputs)
            XCTAssertFalse(view.isUserInteractionEnabled)
        }
    }
    #endif
}
