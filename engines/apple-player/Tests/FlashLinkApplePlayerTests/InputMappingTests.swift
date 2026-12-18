// SPDX-License-Identifier: GPL-3.0-only

import CFlashLinkClientCore
import CoreGraphics
import FlashLinkApplePlayer
import Foundation
import XCTest

final class InputMappingTests: XCTestCase {
    private enum RecordedInput: Equatable, Sendable {
        case mousePos(x: Int16, y: Int16, refW: Int16, refH: Int16)
        case mouseMove(dx: Int16, dy: Int16)
        case mouseButton(pressed: Bool, button: RemoteMouseButton)
        case scroll(v: Int16)
        case hscroll(h: Int16)
        case touch(type: UInt8, pointerId: UInt32, x: Float, y: Float)
        case key(code: Int16, pressed: Bool, mods: RemoteKeyModifiers)
        case text(String)
        case gamepad(controller: Int16, mask: Int16, state: RemoteGamepadState)
    }

    private final class MockInputForwarder: StreamingInputForwarding, @unchecked Sendable {
        let lock = NSLock()
        var events: [RecordedInput] = []
        var featureFlags: UInt32 = 0
        var touchReturnCode: Int32 = 0

        func snapshot() -> [RecordedInput] {
            lock.lock()
            defer { lock.unlock() }
            return events
        }

        func clear() {
            lock.lock()
            events.removeAll()
            lock.unlock()
        }

        @discardableResult
        func sendMousePosition(x: Int16, y: Int16, referenceWidth: Int16, referenceHeight: Int16) -> Int32 {
            lock.lock()
            events.append(.mousePos(x: x, y: y, refW: referenceWidth, refH: referenceHeight))
            lock.unlock()
            return 0
        }

        @discardableResult
        func sendMouseMove(deltaX: Int16, deltaY: Int16) -> Int32 {
            lock.lock()
            events.append(.mouseMove(dx: deltaX, dy: deltaY))
            lock.unlock()
            return 0
        }

        @discardableResult
        func sendMouseButton(pressed: Bool, button: RemoteMouseButton) -> Int32 {
            lock.lock()
            events.append(.mouseButton(pressed: pressed, button: button))
            lock.unlock()
            return 0
        }

        @discardableResult
        func sendHighResScroll(vertical: Int16) -> Int32 {
            lock.lock()
            events.append(.scroll(v: vertical))
            lock.unlock()
            return 0
        }

        @discardableResult
        func sendHighResHScroll(horizontal: Int16) -> Int32 {
            lock.lock()
            events.append(.hscroll(h: horizontal))
            lock.unlock()
            return 0
        }

        @discardableResult
        func sendTouchEvent(
            eventType: UInt8,
            pointerId: UInt32,
            x: Float,
            y: Float,
            pressure: Float,
            contactAreaMajor: Float,
            contactAreaMinor: Float,
            rotation: UInt16
        ) -> Int32 {
            lock.lock()
            let code = touchReturnCode
            if code == 0 {
                events.append(.touch(type: eventType, pointerId: pointerId, x: x, y: y))
            }
            lock.unlock()
            return code
        }

        @discardableResult
        func sendKeyboardEvent(keyCode: Int16, pressed: Bool, modifiers: RemoteKeyModifiers, flags: Int8) -> Int32 {
            lock.lock()
            events.append(.key(code: keyCode, pressed: pressed, mods: modifiers))
            lock.unlock()
            return 0
        }

        @discardableResult
        func sendUtf8Text(_ text: String) -> Int32 {
            lock.lock()
            events.append(.text(text))
            lock.unlock()
            return 0
        }

        @discardableResult
        func sendMultiControllerEvent(controllerNumber: Int16, activeGamepadMask: Int16, state: RemoteGamepadState) -> Int32 {
            lock.lock()
            events.append(.gamepad(controller: controllerNumber, mask: activeGamepadMask, state: state))
            lock.unlock()
            return 0
        }

        func hostFeatureFlags() -> UInt32 {
            lock.lock()
            defer { lock.unlock() }
            return featureFlags
        }
    }

    func testCornersAndCenterMappingWithPillarboxLetterboxOffsetAndRotation() throws {
        // 1. Landscape wide phone (2000x900) showing 16:9 (1920x1080) -> pillarbox [200..1800] x [0..900]
        let mapper = VideoCoordinateMapper(layout: VideoViewportLayout(
            containerSize: CGSize(width: 2000, height: 900),
            videoSize: CGSize(width: 1920, height: 1080),
            viewportOffset: CGPoint(x: 40, y: 10),
            scaleMode: .aspectFit,
            originMode: .topLeft
        ))

        XCTAssertEqual(mapper.videoDisplayRect, CGRect(x: 200, y: 0, width: 1600, height: 900))

        // Black bar left of video -> nil when unclamped.
        XCTAssertNil(mapper.mapPoint(CGPoint(x: 40 + 50, y: 10 + 450), clampToVideoBounds: false))

        // Four corners + center (accounting for viewportOffset (40, 10)).
        let topLeft = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 240, y: 10), clampToVideoBounds: false))
        XCTAssertEqual(topLeft.referenceX, 0)
        XCTAssertEqual(topLeft.referenceY, 0)
        XCTAssertEqual(topLeft.referenceWidth, 1920)
        XCTAssertEqual(topLeft.referenceHeight, 1080)

        let topRight = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 1840, y: 10), clampToVideoBounds: false))
        XCTAssertEqual(topRight.referenceX, 1919)
        XCTAssertEqual(topRight.referenceY, 0)

        let bottomLeft = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 240, y: 910), clampToVideoBounds: false))
        XCTAssertEqual(bottomLeft.referenceX, 0)
        XCTAssertEqual(bottomLeft.referenceY, 1079)

        let bottomRight = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 1840, y: 910), clampToVideoBounds: false))
        XCTAssertEqual(bottomRight.referenceX, 1919)
        XCTAssertEqual(bottomRight.referenceY, 1079)

        let center = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 1040, y: 460), clampToVideoBounds: false))
        XCTAssertEqual(center.normalizedX, 0.5, accuracy: 0.001)
        XCTAssertEqual(center.normalizedY, 0.5, accuracy: 0.001)
        XCTAssertTrue(center.isInsideVideoRect)

        // 2. Rotate to portrait iPad (1600x1200, no offset) -> letterbox [0..1600] x [150..1050]
        mapper.updateContainerSize(CGSize(width: 1600, height: 1200), viewportOffset: .zero)
        XCTAssertEqual(mapper.videoDisplayRect, CGRect(x: 0, y: 150, width: 1600, height: 900))
        XCTAssertNil(mapper.mapPoint(CGPoint(x: 800, y: 50), clampToVideoBounds: false))

        let portraitTopLeft = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 0, y: 150), clampToVideoBounds: false))
        XCTAssertEqual(portraitTopLeft.referenceX, 0)
        XCTAssertEqual(portraitTopLeft.referenceY, 0)

        let portraitBottomRight = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 1600, y: 1050), clampToVideoBounds: false))
        XCTAssertEqual(portraitBottomRight.referenceX, 1919)
        XCTAssertEqual(portraitBottomRight.referenceY, 1079)

        // 3. Dynamic stream resolution change (1920x1080 -> 1280x720) updates reference plane immediately.
        mapper.updateVideoSize(CGSize(width: 1280, height: 720))
        let afterResize = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 1600, y: 1050), clampToVideoBounds: false))
        XCTAssertEqual(afterResize.referenceWidth, 1280)
        XCTAssertEqual(afterResize.referenceHeight, 720)
        XCTAssertEqual(afterResize.referenceX, 1279)
        XCTAssertEqual(afterResize.referenceY, 719)
    }

    func testBottomLeftOriginModeForAppKitFlipsYAxisCorrectly() throws {
        // macOS NSView 1280x720 with bottom-left origin: y=720 is visual top, y=0 is visual bottom.
        let mapper = VideoCoordinateMapper(layout: VideoViewportLayout(
            containerSize: CGSize(width: 1280, height: 720),
            videoSize: CGSize(width: 1920, height: 1080),
            originMode: .bottomLeft
        ))

        let visualTopLeft = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 0, y: 720), clampToVideoBounds: false))
        XCTAssertEqual(visualTopLeft.referenceX, 0)
        XCTAssertEqual(visualTopLeft.referenceY, 0)

        let visualBottomRight = try XCTUnwrap(mapper.mapPoint(CGPoint(x: 1280, y: 0), clampToVideoBounds: false))
        XCTAssertEqual(visualBottomRight.referenceX, 1919)
        XCTAssertEqual(visualBottomRight.referenceY, 1079)
    }

    func testDirectTouchClickDragAndClampAcrossLetterbox() {
        let forwarder = MockInputForwarder()
        let mapper = VideoCoordinateMapper(layout: VideoViewportLayout(
            containerSize: CGSize(width: 1600, height: 1200),
            videoSize: CGSize(width: 1920, height: 1080)
        ))
        let input = AppleInputController(coordinateMapper: mapper, forwarder: forwarder)
        input.setInputEnabled(true)

        // Starting in top black bar is ignored.
        XCTAssertNil(input.handleTouchBegan(pointerId: 1, at: CGPoint(x: 800, y: 50)))
        XCTAssertTrue(forwarder.snapshot().isEmpty)

        // Touch down at center -> absolute mouse move + left press.
        let down = input.handleTouchBegan(pointerId: 2, at: CGPoint(x: 800, y: 600))
        XCTAssertNotNil(down)

        // Drag into bottom black bar -> clamps to bottom edge (y = 1079) without breaking drag.
        let dragged = input.handleTouchMoved(pointerId: 2, to: CGPoint(x: 1600, y: 1180))
        XCTAssertEqual(dragged?.referenceX, 1919)
        XCTAssertEqual(dragged?.referenceY, 1079)
        XCTAssertEqual(dragged?.isInsideVideoRect, false)

        // Lift finger -> releases left button.
        _ = input.handleTouchEnded(pointerId: 2, at: CGPoint(x: 1600, y: 1180))

        XCTAssertEqual(forwarder.snapshot(), [
            .mousePos(x: 960, y: 540, refW: 1920, refH: 1080),
            .mouseButton(pressed: true, button: .left),
            .mousePos(x: 1919, y: 1079, refW: 1920, refH: 1080),
            .mousePos(x: 1919, y: 1079, refW: 1920, refH: 1080),
            .mouseButton(pressed: false, button: .left),
        ])
        XCTAssertFalse(input.hasHeldInputs)
    }

    func testNativeTouchFallsBackToDirectMouseWhenHostReturnsUnsupported() {
        let forwarder = MockInputForwarder()
        forwarder.featureFlags = UInt32(FL_FF_PEN_TOUCH_EVENTS)
        forwarder.touchReturnCode = FL_ERR_UNSUPPORTED

        let mapper = VideoCoordinateMapper(layout: VideoViewportLayout(
            containerSize: CGSize(width: 1920, height: 1080),
            videoSize: CGSize(width: 1920, height: 1080)
        ))
        let input = AppleInputController(coordinateMapper: mapper, forwarder: forwarder)
        input.touchInputMode = .nativeMultiTouchWithFallback
        input.setInputEnabled(true)

        _ = input.handleTouchBegan(pointerId: 1, at: CGPoint(x: 960, y: 540))
        _ = input.handleTouchEnded(pointerId: 1, at: CGPoint(x: 960, y: 540))

        XCTAssertEqual(forwarder.snapshot(), [
            .mousePos(x: 960, y: 540, refW: 1920, refH: 1080),
            .mouseButton(pressed: true, button: .left),
            .mousePos(x: 960, y: 540, refW: 1920, refH: 1080),
            .mouseButton(pressed: false, button: .left),
        ])
    }

    func testFocusLossReleasesHeldMouseKeyboardTouchesAndNonNeutralGamepadsIdempotently() {
        let forwarder = MockInputForwarder()
        forwarder.featureFlags = UInt32(FL_FF_PEN_TOUCH_EVENTS)

        let mapper = VideoCoordinateMapper(layout: VideoViewportLayout(
            containerSize: CGSize(width: 1920, height: 1080),
            videoSize: CGSize(width: 1920, height: 1080)
        ))
        let input = AppleInputController(coordinateMapper: mapper, forwarder: forwarder)
        input.touchInputMode = .nativeMultiTouchWithFallback
        input.setInputEnabled(true)

        // Hold mouse buttons, keys, native touch, one active gamepad, and one already-neutral gamepad.
        input.handleMouseButton(.left, pressed: true)
        input.handleMouseButton(.right, pressed: true)
        input.handleKey(keyCode: 0x41, pressed: true, modifiers: [.shift])
        input.handleKey(keyCode: 0x57, pressed: true, modifiers: [.shift])
        _ = input.handleTouchBegan(pointerId: 9, at: CGPoint(x: 100, y: 100))
        input.handleGamepad(
            controllerNumber: 0,
            activeGamepadMask: 0x3,
            state: RemoteGamepadState(buttonFlags: 0x1000, leftTrigger: 200, leftStickX: 12000)
        )
        input.handleGamepad(
            controllerNumber: 1,
            activeGamepadMask: 0x3,
            state: .neutral
        )

        XCTAssertTrue(input.hasHeldInputs)
        forwarder.clear()

        // Simulate focus loss: must release all held inputs and ignore the already-neutral gamepad 1.
        input.releaseAllInputs()

        XCTAssertFalse(input.hasHeldInputs)
        XCTAssertEqual(forwarder.snapshot(), [
            .mouseButton(pressed: false, button: .left),
            .mouseButton(pressed: false, button: .right),
            .key(code: 0x41, pressed: false, mods: []),
            .key(code: 0x57, pressed: false, mods: []),
            .touch(type: UInt8(FL_TOUCH_EVENT_CANCEL_ALL), pointerId: 0, x: 0, y: 0),
            .gamepad(controller: 0, mask: 0x3, state: .neutral),
        ])

        // Second releaseAllInputs call must be a complete no-op.
        forwarder.clear()
        input.releaseAllInputs()
        XCTAssertTrue(forwarder.snapshot().isEmpty)
    }

    func testPlayerStopReleasesHeldInputsAndBlocksSubsequentInput() throws {
        let forwarder = MockInputForwarder()
        let inputController = AppleInputController(
            coordinateMapper: VideoCoordinateMapper(layout: VideoViewportLayout(
                containerSize: CGSize(width: 1920, height: 1080),
                videoSize: CGSize(width: 1920, height: 1080)
            )),
            forwarder: forwarder
        )

        final class SimpleBackend: StreamingCoreBackend, @unchecked Sendable {
            func startConnection(token: UInt64, params: AppleStreamLaunchParameters, callbacks: StreamingCoreCallbacks) -> Int32 {
                _ = callbacks.onVideoSetup(token, params.codec.limelightFormatMask, params.width, params.height, params.fps)
                callbacks.onConnectionStarted(token)
                return 0
            }
            func interruptConnection() {}
            func stopConnection() {}
            func detachCallbacks(token: UInt64) {}
            func requestIdrFrame() {}
            func stageName(for stage: Int32) -> String { "ok" }
        }

        let player = AppleStreamPlayer(
            backend: SimpleBackend(),
            audioRenderer: AVAudioEngineAudioRenderer(enableHardwareOutput: false),
            inputController: inputController,
            sessionGate: ProcessStreamingSessionGate()
        )

        let connected = expectation(description: "connected")
        player.setEventHandler { event in
            if case .connectionStarted = event { connected.fulfill() }
        }

        let params = AppleStreamLaunchParameters(
            attemptId: 901,
            address: "192.168.1.88",
            remoteInputAesKey: Data(repeating: 0x55, count: 16),
            remoteInputAesIv: AppleStreamLaunchParameters.makeAesIv(rikeyId: 901)
        )
        try player.start(with: params)
        wait(for: [connected], timeout: 2.0)

        XCTAssertTrue(player.inputController.isInputEnabled)
        player.inputController.handleKey(keyCode: 0x20, pressed: true)
        XCTAssertTrue(player.inputController.hasHeldInputs)

        forwarder.clear()
        player.stopAndWait()

        XCTAssertFalse(player.inputController.isInputEnabled)
        XCTAssertFalse(player.inputController.hasHeldInputs)
        XCTAssertEqual(forwarder.snapshot(), [.key(code: 0x20, pressed: false, mods: [])])

        // Post-stop input must be dropped.
        forwarder.clear()
        player.inputController.handleKey(keyCode: 0x20, pressed: true)
        XCTAssertTrue(forwarder.snapshot().isEmpty)
    }
}
