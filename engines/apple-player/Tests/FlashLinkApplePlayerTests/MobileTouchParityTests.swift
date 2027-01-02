// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
@testable import FlashLinkApplePlayer
import Foundation
import XCTest

/// Replay the Android chord and motion sequences with UIKit-independent contact IDs
/// and monotonic seconds. No view, system timers or actual host input are required.
final class MobileTouchParityTests: XCTestCase {
    private enum Event: Equatable {
        case button(RemoteMouseButton, Bool)
        case move(Int16, Int16)
        case wheel(Int16)
        case haptic
        case keyboard
    }

    private final class Recorder: StreamingInputForwarding, MobileGestureFeedbackDelegate, @unchecked Sendable {
        let clock = TapReleaseClock()
        var events: [Event] = []
        var rejectDown = false
        var dx = 0, dy = 0

        func mobileGestureDidRequestKeyboardToggle() { events.append(.keyboard) }
        func mobileGestureDidTriggerLongPressFeedback() { events.append(.haptic) }
        func sendMouseMove(deltaX: Int16, deltaY: Int16) -> Int32 {
            XCTAssertTrue(deltaX != 0 || deltaY != 0)
            dx += Int(deltaX)
            dy += Int(deltaY)
            events.append(.move(deltaX, deltaY))
            return 0
        }
        func sendMouseButton(pressed: Bool, button: RemoteMouseButton) -> Int32 {
            events.append(.button(button, pressed))
            return pressed && rejectDown ? -1 : 0
        }
        func sendHighResScroll(vertical: Int16) -> Int32 {
            events.append(.wheel(vertical))
            return 0
        }
        func sendMousePosition(x: Int16, y: Int16, referenceWidth: Int16, referenceHeight: Int16) -> Int32 { 0 }
        func sendHighResHScroll(horizontal: Int16) -> Int32 { 0 }
        func sendTouchEvent(eventType: UInt8, pointerId: UInt32, x: Float, y: Float, pressure: Float,
                            contactAreaMajor: Float, contactAreaMinor: Float, rotation: UInt16) -> Int32 {
            XCTFail("A chord must not start a Windows contact")
            return -1
        }
        func sendKeyboardEvent(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers, flags: Int8) -> Int32 { 0 }
        func sendUtf8Text(_ text: String) -> Int32 { 0 }
        func sendMultiControllerEvent(controllerNumber: Int16, activeGamepadMask: Int16,
                                      state: RemoteGamepadState) -> Int32 { 0 }
        func hostFeatureFlags() -> UInt32 { 0 }
    }

    private func makeEngine(_ mode: ApplePointerInteractionMode = .trackpad) -> (MobileTouchGestureEngine, Recorder) {
        let recorder = Recorder()
        let mapper = VideoCoordinateMapper(layout: VideoViewportLayout(
            containerSize: CGSize(width: 1280, height: 720), videoSize: CGSize(width: 1920, height: 1080)
        ))
        let input = AppleInputController(coordinateMapper: mapper, forwarder: recorder,
                                         scheduleRelease: recorder.clock.schedule)
        input.setInputEnabled(true)
        let engine = MobileTouchGestureEngine(inputController: input, interactionMode: mode,
                                              configuration: MobileGestureConfiguration(tapSlopPoints: 8))
        engine.feedbackDelegate = recorder
        return (engine, recorder)
    }

    private let first = CGPoint(x: 50, y: 130)
    private let second = CGPoint(x: 100, y: 180)
    private let third = CGPoint(x: 150, y: 230)

    private func beginChord(_ engine: MobileTouchGestureEngine, at time: TimeInterval = 0) {
        engine.touchBegan(id: 9, at: first, timestamp: time)
        engine.touchBegan(id: 3, at: second, timestamp: time + 0.02)
        engine.touchBegan(id: 14, at: third, timestamp: time + 0.04)
        XCTAssertNil(engine.pendingLongPressDeadline)
    }

    private func moveChord(_ engine: MobileTouchGestureEngine, dx: CGFloat, dy: CGFloat = 0, at time: TimeInterval) {
        engine.touchesMoved([
            (14, CGPoint(x: third.x + dx, y: third.y + dy)),
            (9, CGPoint(x: first.x + dx, y: first.y + dy)),
            (3, CGPoint(x: second.x + dx, y: second.y + dy))
        ], timestamp: time)
    }

    func testThreeFingerTapUsesFirstDownAndLastLiftInBothModes() {
        for mode in ApplePointerInteractionMode.allCases {
            let (engine, output) = makeEngine(mode)
            beginChord(engine)
            engine.touchesMoved([(14, CGPoint(x: 152, y: 231)), (9, CGPoint(x: 49, y: 130))], timestamp: 0.09)
            engine.touchEnded(id: 3, at: second, timestamp: 0.12)
            engine.touchEnded(id: 14, at: third, timestamp: 0.15)
            XCTAssertTrue(output.events.isEmpty)
            engine.touchEnded(id: 9, at: first, timestamp: 0.300)
            engine.touchEnded(id: 9, at: first, timestamp: 0.300)
            beginChord(engine, at: 0.4)
            engine.touchEnded(id: 9, at: first, timestamp: 0.52)
            engine.touchEnded(id: 3, at: second, timestamp: 0.55)
            engine.touchEnded(id: 14, at: third, timestamp: 0.701)
            XCTAssertEqual(output.events, [.keyboard])
            XCTAssertFalse(engine.inputController.hasHeldInputs)
        }
    }

    func testOneFingerExcursionOrMovementAfterLiftSuppressesKeyboard() {
        for mode in ApplePointerInteractionMode.allCases {
            let (engine, output) = makeEngine(mode)
            beginChord(engine)
            engine.touchMoved(id: 9, to: CGPoint(x: 60, y: 130), timestamp: 0.06)
            engine.touchEnded(id: 9, at: first, timestamp: 0.1)
            engine.touchEnded(id: 3, at: second, timestamp: 0.12)
            engine.touchEnded(id: 14, at: third, timestamp: 0.13)
            beginChord(engine, at: 1)
            engine.touchEnded(id: 14, at: third, timestamp: 1.08)
            engine.touchMoved(id: 3, to: CGPoint(x: 150, y: 180), timestamp: 1.1)
            engine.touchEnded(id: 3, at: second, timestamp: 1.11)
            engine.touchEnded(id: 9, at: first, timestamp: 1.12)
            XCTAssertTrue(output.events.isEmpty)
        }
    }

    func testThreeFingerCentroidReordersContactsAndReleasesOnFirstLift() {
        for mode in ApplePointerInteractionMode.allCases {
            let (engine, output) = makeEngine(mode)
            beginChord(engine)
            moveChord(engine, dx: 8, at: 0.07)
            XCTAssertTrue(output.events.isEmpty)
            moveChord(engine, dx: 10, at: 0.09)
            moveChord(engine, dx: 13, dy: 3, at: 0.11)
            engine.touchEnded(id: 9, at: CGPoint(x: 63, y: 133), timestamp: 0.12)
            XCTAssertFalse(engine.inputController.hasHeldInputs)
            engine.touchesMoved([(3, CGPoint(x: 160, y: 190)), (14, CGPoint(x: 210, y: 240))], timestamp: 0.14)
            engine.touchEnded(id: 3, at: second, timestamp: 0.165)
            engine.touchEnded(id: 14, at: third, timestamp: 0.18)
            XCTAssertEqual(output.events, mode == .trackpad ? [
                .button(.left, true), .move(10, 0), .move(3, 3), .button(.left, false)
            ] : [])
        }
    }

    func testThreeFingerInterruptionReleasesOnceAndDrainsLateContacts() {
        enum Interruption: CaseIterable { case fourth, unknownID, cancelled, modeChange, focusLoss }
        for reason in Interruption.allCases {
            let (engine, output) = makeEngine()
            beginChord(engine)
            moveChord(engine, dx: 0, dy: 30, at: 0.06)
            XCTAssertTrue(engine.inputController.hasHeldInputs)
            switch reason {
            case .fourth:
                engine.touchBegan(id: 22, at: third, timestamp: 0.1)
                engine.touchEnded(id: 22, at: third, timestamp: 0.11)
            case .unknownID: engine.touchMoved(id: 88, to: first, timestamp: 0.1)
            case .cancelled: engine.touchCancelled(id: 3, at: second, timestamp: 0.1)
            case .modeChange: engine.interactionMode = .directTouch
            case .focusLoss:
                engine.inputController.releaseAllInputs()
                engine.cancelAllGestures()
            }
            XCTAssertFalse(engine.inputController.hasHeldInputs)
            engine.touchEnded(id: 3, at: second, timestamp: 0.12)
            engine.touchEnded(id: 14, at: third, timestamp: 0.13)
            engine.touchEnded(id: 9, at: first, timestamp: 0.15)
            engine.cancelAllGestures()
            XCTAssertEqual(output.events, [.button(.left, true), .move(0, 30), .button(.left, false)])
        }
    }

    func testNewContactAfterFirstLiftAndCommittedScrollCannotBecomeKeyboardTap() {
        let (engine, output) = makeEngine()
        beginChord(engine)
        engine.touchEnded(id: 3, at: second, timestamp: 0.06)
        engine.touchBegan(id: 22, at: second, timestamp: 0.07)
        engine.touchEnded(id: 22, at: second, timestamp: 0.1)
        engine.touchEnded(id: 9, at: first, timestamp: 0.12)
        engine.touchEnded(id: 14, at: third, timestamp: 0.15)
        XCTAssertTrue(output.events.isEmpty)
        engine.touchBegan(id: 9, at: first, timestamp: 1)
        engine.touchBegan(id: 3, at: second, timestamp: 1.02)
        engine.touchesMoved([(3, CGPoint(x: 100, y: 212)), (9, CGPoint(x: 50, y: 162))], timestamp: 1.04)
        engine.touchBegan(id: 14, at: third, timestamp: 1.05)
        moveChord(engine, dx: 30, at: 1.06)
        engine.touchEnded(id: 9, at: first, timestamp: 1.1)
        engine.touchEnded(id: 3, at: second, timestamp: 1.12)
        engine.touchEnded(id: 14, at: third, timestamp: 1.15)
        XCTAssertEqual(output.events, [.wheel(120)])
    }

    func testRejectedThreeFingerPressCannotMoveClickOrToggle() {
        let (engine, output) = makeEngine()
        output.rejectDown = true
        beginChord(engine)
        moveChord(engine, dx: 12, at: 0.07)
        moveChord(engine, dx: 16, at: 0.08)
        engine.touchEnded(id: 3, at: second, timestamp: 0.12)
        engine.touchEnded(id: 9, at: first, timestamp: 0.13)
        engine.touchEnded(id: 14, at: third, timestamp: 0.15)
        XCTAssertEqual(output.events, [.button(.left, true)])
        XCTAssertFalse(engine.inputController.hasHeldInputs)
    }

    func testTrackpadMotionAccumulatesSmallSamplesAtEverySpeedAndZoom() {
        for tenths in [3, 10, 17, 30, 45, 60] {
            for zoom: CGFloat in [1, 2] {
                let (engine, output) = makeEngine()
                engine.configuration.trackpadSensitivity = CGFloat(tenths) / 10
                _ = engine.inputController.coordinateMapper.applyPinch(from: first, to: first, scaleFactor: zoom)
                engine.touchBegan(id: 9, at: first, timestamp: 0)
                for step in 1...160 {
                    let n = CGFloat(min(step, 160 - step))
                    engine.touchMoved(id: 9, to: CGPoint(x: first.x + n / 4, y: first.y - n / 8),
                                      timestamp: Double(step) / 1000)
                    if step == 80 {
                        XCTAssertEqual(output.dx, tenths * 2)
                        XCTAssertEqual(output.dy, -tenths)
                    }
                }
                engine.touchEnded(id: 9, at: first, timestamp: 0.2)
                XCTAssertEqual(output.dx, 0)
                XCTAssertEqual(output.dy, 0)
                XCTAssertNil(engine.pendingLongPressDeadline)
            }
        }
    }

    func testHalfStepRoundingAndChangingSpeedDuringThreeFingerDrag() {
        let (engine, output) = makeEngine()
        engine.touchBegan(id: 9, at: first, timestamp: 0)
        engine.touchMoved(id: 9, to: CGPoint(x: 50.25, y: 129.75), timestamp: 0.01)
        engine.configuration.trackpadSensitivity = 1
        engine.touchMoved(id: 9, to: CGPoint(x: 50.5, y: 129.5), timestamp: 0.02)
        engine.touchCancelled(id: 9, at: first, timestamp: 0.03)
        XCTAssertEqual(output.events, [.move(1, 0)])
        output.events.removeAll()
        beginChord(engine, at: 1)
        engine.configuration.trackpadSensitivity = 0.3
        moveChord(engine, dx: 9, at: 1.05)
        engine.configuration.trackpadSensitivity = 6
        moveChord(engine, dx: 9.25, at: 1.06)
        moveChord(engine, dx: 10, at: 1.07)
        engine.cancelAllGestures()
        XCTAssertEqual(output.events, [
            .button(.left, true), .move(3, 0), .move(2, 0), .move(4, 0), .button(.left, false)
        ])
    }

    func testLongPressAtFiveHundredMillisecondsAndCancellation() {
        for mode in ApplePointerInteractionMode.allCases {
            let (engine, output) = makeEngine(mode)
            engine.touchBegan(id: 9, at: first, timestamp: 0)
            XCTAssertEqual(engine.pendingLongPressDeadline, 0.5)
            engine.checkLongPress(at: 0.499)
            engine.touchCancelled(id: 9, at: first, timestamp: 0.499)
            engine.checkLongPress(at: 0.5)
            XCTAssertTrue(output.events.isEmpty)
            engine.touchBegan(id: 9, at: first, timestamp: 1)
            engine.checkLongPress(at: 1.5)
            engine.checkLongPress(at: 1.51)
            engine.touchEnded(id: 9, at: first, timestamp: 1.52)
            if mode == .directTouch { output.clock.fire() }
            let expected: [Event] = mode == .trackpad
                ? [.button(.left, true), .haptic, .button(.left, false)]
                : [.button(.right, true), .haptic, .button(.right, false)]
            XCTAssertEqual(output.events, expected)
            output.events.removeAll()
            engine.touchBegan(id: 9, at: first, timestamp: 2)
            engine.touchEnded(id: 9, at: first, timestamp: 2.5)
            if mode == .directTouch { output.clock.fire() }
            XCTAssertEqual(output.events, expected)
        }
    }

    func testSmallBackAndForthMotionDisarmsHoldBeforeReturningToOrigin() {
        let (engine, output) = makeEngine()
        engine.touchBegan(id: 9, at: first, timestamp: 0)
        for (index, x) in [57, 50, 57, 50].enumerated() {
            engine.touchMoved(id: 9, to: CGPoint(x: x, y: 130), timestamp: Double(index + 1) / 20)
        }
        XCTAssertNil(engine.pendingLongPressDeadline)
        engine.checkLongPress(at: 0.5)
        engine.touchEnded(id: 9, at: first, timestamp: 0.6)
        XCTAssertEqual(output.events, [.move(7, 0), .move(-7, 0), .move(7, 0), .move(-7, 0)])
    }

    func testThreeFingerDragAfterTapDeadlineUsesLastSampleBeforeRelease() {
        let (engine, output) = makeEngine()
        beginChord(engine)
        engine.checkLongPress(at: 0.5)
        moveChord(engine, dx: 10, at: 0.55)
        engine.touchEnded(id: 9, at: CGPoint(x: 63, y: 130), timestamp: 0.56)
        engine.touchEnded(id: 3, at: second, timestamp: 0.57)
        engine.touchEnded(id: 14, at: third, timestamp: 0.58)
        XCTAssertEqual(output.events, [
            .button(.left, true), .move(10, 0), .move(1, 0), .button(.left, false)
        ])
        XCTAssertFalse(engine.inputController.hasHeldInputs)
    }

    func testTrackpadDoubleTapIgnoresJitterButPreservesIntentionalDrag() {
        for drag in [false, true] {
            let (engine, output) = makeEngine()
            engine.touchBegan(id: 9, at: first, timestamp: 0)
            engine.touchEnded(id: 9, at: first, timestamp: 0.05)
            output.clock.fire()
            engine.touchBegan(id: 3, at: first, timestamp: 0.15)
            engine.touchMoved(id: 3, to: CGPoint(x: 54, y: 131), timestamp: 0.18)
            engine.touchEnded(id: 3, at: CGPoint(x: drag ? 70 : 55, y: 130), timestamp: 0.22)
            var expected: [Event] = [.button(.left, true), .button(.left, false), .button(.left, true)]
            if drag { expected.append(.move(20, 0)) }
            expected.append(.button(.left, false))
            XCTAssertEqual(output.events, expected)
            XCTAssertFalse(engine.inputController.hasHeldInputs)
        }
    }

    func testTrackpadTapWindowsAndFinalMotionDoNotGeneratePhantomClicks() {
        let (engine, output) = makeEngine()
        engine.touchBegan(id: 9, at: first, timestamp: 0)
        engine.touchEnded(id: 9, at: first, timestamp: 0.25)
        engine.touchBegan(id: 9, at: first, timestamp: 1)
        engine.touchEnded(id: 9, at: first, timestamp: 1.251)
        engine.touchBegan(id: 9, at: first, timestamp: 2)
        engine.touchEnded(id: 9, at: CGPoint(x: 70, y: 130), timestamp: 2.05)
        for start in [3.0, 4.0] {
            engine.touchBegan(id: 9, at: first, timestamp: start)
            engine.touchBegan(id: 3, at: second, timestamp: start + 0.02)
            engine.touchEnded(id: 3, at: second, timestamp: start + 0.1)
            engine.touchEnded(id: 9, at: first, timestamp: start + (start == 3 ? 0.32 : 0.321))
        }
        XCTAssertEqual(output.events, [
            .button(.left, true), .button(.left, false), .move(20, 0),
            .button(.right, true), .button(.right, false)
        ])
    }
}
