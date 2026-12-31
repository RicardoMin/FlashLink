// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
import Foundation

/// High-level pointer interaction mode for touch-first devices (iPhone & iPad).
/// Both modes recognize a three-finger tap to toggle the keyboard.
public enum ApplePointerInteractionMode: String, Sendable, CaseIterable, Equatable {
    /// Direct touch: finger position maps directly to remote desktop coordinates,
    /// with native slides, long-press right-click, two-finger scroll, and pinch zoom.
    case directTouch
    /// Move one finger to position the cursor and tap to click. Drag with three fingers,
    /// a long press or a double-tap-and-hold. Two fingers tap to right-click,
    /// scroll (or pan while zoomed), and pinch to zoom.
    case trackpad
}

/// Tuning parameters for mobile touch, trackpad, scroll, and pinch-zoom recognition.
public struct MobileGestureConfiguration: Sendable, Equatable {
    public var tapSlopPoints: CGFloat
    public var longPressDuration: TimeInterval
    public var twoFingerTapMaxDuration: TimeInterval
    public var doubleTapDragMaxInterval: TimeInterval
    /// Relative cursor speed, clamped to 0.3...6.0 independently of viewport zoom.
    public var trackpadSensitivity: CGFloat
    public var scrollUnitsPerPoint: CGFloat
    public var naturalScrolling: Bool
    public var minPinchSpanDeltaPoints: CGFloat
    public var maxZoomScale: CGFloat

    public init(
        tapSlopPoints: CGFloat = 12,
        longPressDuration: TimeInterval = 0.5,
        twoFingerTapMaxDuration: TimeInterval = 0.32,
        doubleTapDragMaxInterval: TimeInterval = 0.28,
        trackpadSensitivity: CGFloat = 1.0,
        scrollUnitsPerPoint: CGFloat = 3.75,
        naturalScrolling: Bool = true,
        minPinchSpanDeltaPoints: CGFloat = 14,
        maxZoomScale: CGFloat = VideoViewportTransform.defaultMaxScale
    ) {
        self.tapSlopPoints = tapSlopPoints
        self.longPressDuration = longPressDuration
        self.twoFingerTapMaxDuration = twoFingerTapMaxDuration
        self.doubleTapDragMaxInterval = doubleTapDragMaxInterval
        self.trackpadSensitivity = trackpadSensitivity
        self.scrollUnitsPerPoint = scrollUnitsPerPoint
        self.naturalScrolling = naturalScrolling
        self.minPinchSpanDeltaPoints = minPinchSpanDeltaPoints
        self.maxZoomScale = maxZoomScale
    }
}

/// Optional UI feedback hooks driven by `MobileTouchGestureEngine`.
public protocol MobileGestureFeedbackDelegate: AnyObject {
    func mobileGestureDidUpdateViewport(_ transform: VideoViewportTransform)
    func mobileGestureDidTriggerLongPressFeedback()
    func mobileGestureDidMapPoint(_ point: MappedVideoPoint)
    func mobileGestureDidRequestKeyboardToggle()
}

public extension MobileGestureFeedbackDelegate {
    func mobileGestureDidUpdateViewport(_ transform: VideoViewportTransform) {}
    func mobileGestureDidTriggerLongPressFeedback() {}
    func mobileGestureDidMapPoint(_ point: MappedVideoPoint) {}
    func mobileGestureDidRequestKeyboardToggle() {}
}

/// Pure-Swift touch, trackpad, scroll, and pinch-zoom state machine shared between
/// UIKit host views on iOS/iPadOS and deterministic macOS unit tests.
///
/// Must be driven from a single UI/main-thread context. Switching modes, cancelling touches,
/// or resetting guarantees that no remote mouse button or gesture state remains held.
public final class MobileTouchGestureEngine {
    public let inputController: AppleInputController
    public weak var feedbackDelegate: MobileGestureFeedbackDelegate?

    public var configuration: MobileGestureConfiguration {
        didSet {
            if configuration.trackpadSensitivity != oldValue.trackpadSensitivity {
                trackpadRemainder = .zero
            }
        }
    }

    public var interactionMode: ApplePointerInteractionMode {
        didSet {
            if interactionMode != oldValue {
                cancelAllGestures()
            }
        }
    }

    private enum GestureState {
        case idle
        case outsideSingle(id: UInt32, point: CGPoint)
        case directCandidate(id: UInt32, start: CGPoint, last: CGPoint, startTime: TimeInterval)
        case directLongPressCompleted(id: UInt32)
        case directDrag(id: UInt32)
        case trackpadCandidate(id: UInt32, start: CGPoint, last: CGPoint, startTime: TimeInterval, travel: CGFloat)
        case trackpadMove(id: UInt32, last: CGPoint)
        case trackpadDrag(id: UInt32, last: CGPoint, awaitingMotion: Bool = false)
        case twoFingerPending(
            id1: UInt32, start1: CGPoint, id2: UInt32, start2: CGPoint,
            startMid: CGPoint, startSpan: CGFloat, tapStart: TimeInterval?
        )
        case twoFingerOneLeft(remainingId: UInt32, remainingStart: CGPoint, startTime: TimeInterval)
        case twoFingerScroll(id1: UInt32, id2: UInt32, lastMid: CGPoint)
        case twoFingerPan(id1: UInt32, id2: UInt32, lastMid: CGPoint, anchorSpan: CGFloat)
        case twoFingerViewport(id1: UInt32, id2: UInt32, lastMid: CGPoint, lastSpan: CGFloat)
        case threeFinger(ThreeFingerChord)
        case draining
    }

    /// Starts are keyed by contact ID because UIKit reports unordered subsets of moved touches.
    private struct ThreeFingerChord {
        let starts: [UInt32: CGPoint]
        let deadline: TimeInterval
        var canTap = true
        var dragging = false
        var lastOffset: CGPoint = .zero
    }

    private static let threeFingerTapWindow: TimeInterval = 0.3
    private static let trackpadTapWindow: TimeInterval = 0.25
    private static let trackpadTravelLimit: CGFloat = 25

    private var state: GestureState = .idle
    private var activePointers: [UInt32: CGPoint] = [:]
    private var firstDownTime: TimeInterval = 0
    private var trackpadRemainder: CGPoint = .zero
    private var scrollRemainderV: CGFloat = 0
    private var scrollRemainderH: CGFloat = 0
    private struct Tap {
        let point: CGPoint
        let time: TimeInterval
        let layout: VideoViewportLayout
        let generation: UInt64
    }
    private var lastTap: Tap?

    public init(
        inputController: AppleInputController,
        interactionMode: ApplePointerInteractionMode = .directTouch,
        configuration: MobileGestureConfiguration = MobileGestureConfiguration()
    ) {
        self.inputController = inputController
        self.interactionMode = interactionMode
        self.configuration = configuration
    }

    /// Monotonic timestamp at which the active single-finger candidate promotes to a long-press,
    /// or `nil` when no long-press timer is armed.
    public var pendingLongPressDeadline: TimeInterval? {
        switch state {
        case let .directCandidate(_, _, _, startTime),
             let .trackpadCandidate(_, _, _, startTime, _):
            return startTime + configuration.longPressDuration
        default:
            return nil
        }
    }

    public func touchBegan(id: UInt32, at point: CGPoint, timestamp: TimeInterval) {
        guard activePointers[id] == nil else { enterDraining(); return }
        if activePointers.isEmpty { inputController.finishTap() }
        firstDownTime = activePointers.isEmpty ? timestamp : min(firstDownTime, timestamp)
        activePointers[id] = point

        switch state {
        case .idle:
            guard activePointers.count == 1 else {
                enterDraining()
                return
            }
            beginSingleFinger(id: id, at: point, timestamp: timestamp)

        case let .outsideSingle(id1, p1) where id1 != id && activePointers.count == 2:
            beginTwoFinger(id1: id1, p1: p1, id2: id, p2: point)

        case let .directCandidate(id1, _, last1, _) where id1 != id && activePointers.count == 2:
            beginTwoFinger(id1: id1, p1: last1, id2: id, p2: point)

        case let .trackpadCandidate(id1, start, last1, _, _) where activePointers.count == 2:
            // Only a stationary trackpad finger is eligible for a two-finger right click.
            beginTwoFinger(id1: id1, p1: last1, id2: id, p2: point, tapOrigin: start)

        case .trackpadMove, .trackpadDrag, .directDrag, .directLongPressCompleted:
            guard activePointers.count == 2, let other = activePointers.first(where: { $0.key != id }) else {
                enterDraining()
                return
            }
            cancelActiveDrag()
            beginTwoFinger(id1: other.key, p1: other.value, id2: id, p2: point)

        case .twoFingerPending where activePointers.count == 3:
            // Never steal an established scroll, pan or pinch. The tap window
            // starts with the first finger, not when the third one arrives.
            state = .threeFinger(ThreeFingerChord(starts: activePointers, deadline: firstDownTime + Self.threeFingerTapWindow))

        default:
            enterDraining()
        }
    }

    public func touchMoved(id: UInt32, to point: CGPoint, timestamp: TimeInterval) {
        touchesMoved([(id: id, point: point)], timestamp: timestamp)
    }

    /// Processes all pointer movements belonging to the same display frame together so
    /// two-finger midpoint and pinch span never suffer single-finger skew mid-frame.
    public func touchesMoved(_ updates: [(id: UInt32, point: CGPoint)], timestamp: TimeInterval) {
        var appliedIds: [UInt32] = []
        appliedIds.reserveCapacity(updates.count)
        for update in updates {
            guard activePointers[update.id] != nil else {
                if case .threeFinger = state { enterDraining(); return }
                continue
            }
            activePointers[update.id] = update.point
            appliedIds.append(update.id)
        }
        guard !appliedIds.isEmpty else { return }

        switch state {
        case .idle, .directLongPressCompleted, .draining:
            return

        case let .threeFinger(chord):
            sampleThreeFinger(chord, at: timestamp)

        case let .outsideSingle(id1, _):
            guard let point = activePointers[id1], appliedIds.contains(id1) else { return }
            state = .outsideSingle(id: id1, point: point)

        case let .directCandidate(id1, start, _, startTime):
            guard let point = activePointers[id1], appliedIds.contains(id1) else { return }
            if timestamp >= startTime + configuration.longPressDuration {
                triggerLongPress(at: timestamp)
                return
            }
            if distance(start, point) > configuration.tapSlopPoints {
                beginDirectDrag(id: id1, from: start, current: point)
            } else {
                state = .directCandidate(id: id1, start: start, last: point, startTime: startTime)
            }

        case let .directDrag(id1):
            guard let point = activePointers[id1], appliedIds.contains(id1) else { return }
            moveDirectDrag(id: id1, to: point)

        case let .trackpadCandidate(id1, start, last, startTime, travel):
            guard let point = activePointers[id1], appliedIds.contains(id1) else { return }
            // RelativeTouchContext moves the pointer even before deciding
            // whether a contact is a tap. A back-and-forth nudge counts too.
            let travelled = travel + distance(last, point)
            if distance(start, point) > configuration.tapSlopPoints || travelled >= Self.trackpadTravelLimit {
                lastTap = nil
                state = .trackpadMove(id: id1, last: point)
            } else if timestamp >= startTime + configuration.longPressDuration {
                triggerLongPress(at: timestamp)
                guard case .trackpadDrag = state else { return }
                state = .trackpadDrag(id: id1, last: point)
            } else {
                state = .trackpadCandidate(id: id1, start: start, last: point, startTime: startTime, travel: travelled)
            }
            emitTrackpadDelta(from: last, to: point)

        case let .trackpadMove(id1, last):
            guard let point = activePointers[id1], appliedIds.contains(id1) else { return }
            emitTrackpadDelta(from: last, to: point)
            state = .trackpadMove(id: id1, last: point)

        case let .trackpadDrag(id1, last, awaitingMotion):
            guard let point = activePointers[id1], appliedIds.contains(id1) else { return }
            // Keep a double tap stationary until the second finger really
            // begins dragging, then include the entire initial movement.
            if awaitingMotion && distance(last, point) <= configuration.tapSlopPoints { return }
            emitTrackpadDelta(from: last, to: point)
            state = .trackpadDrag(id: id1, last: point)

        case let .twoFingerPending(id1, start1, id2, start2, startMid, startSpan, tapStart):
            guard appliedIds.contains(id1) || appliedIds.contains(id2),
                  let nextP1 = activePointers[id1],
                  let nextP2 = activePointers[id2] else { return }
            if tapStart != nil {
                // Opposing jitter can change the span by twice the tap slop.
                // Once either finger leaves its tap area it cannot rearm a click.
                guard distance(start1, nextP1) > configuration.tapSlopPoints ||
                    distance(start2, nextP2) > configuration.tapSlopPoints else { return }
                state = .twoFingerPending(id1: id1, start1: start1, id2: id2, start2: start2,
                                          startMid: startMid, startSpan: startSpan, tapStart: nil)
            }
            let curMid = midpoint(nextP1, nextP2)
            let curSpan = distance(nextP1, nextP2)
            let spanDelta = abs(curSpan - startSpan)
            let midDelta = distance(startMid, curMid)
            let isZoomed = inputController.coordinateMapper.currentLayout.zoomTransform.isZoomed

            if spanDelta >= configuration.minPinchSpanDeltaPoints {
                state = .twoFingerViewport(
                    id1: id1, id2: id2,
                    lastMid: curMid, lastSpan: max(1, curSpan)
                )
                applyViewportStep(from: startMid, to: curMid, fromSpan: startSpan, toSpan: curSpan)
            } else if midDelta > configuration.tapSlopPoints {
                if isZoomed {
                    state = .twoFingerPan(
                        id1: id1, id2: id2,
                        lastMid: curMid, anchorSpan: max(1, curSpan)
                    )
                    applyViewportStep(from: startMid, to: curMid, fromSpan: 1, toSpan: 1)
                } else {
                    scrollRemainderV = 0
                    scrollRemainderH = 0
                    emitScrollDelta(from: startMid, to: curMid)
                    state = .twoFingerScroll(id1: id1, id2: id2, lastMid: curMid)
                }
            }

        case let .twoFingerOneLeft(remainingId, remainingStart, _):
            if let point = activePointers[remainingId],
               appliedIds.contains(remainingId),
               distance(remainingStart, point) > configuration.tapSlopPoints {
                state = .draining
            }

        case let .twoFingerScroll(id1, id2, lastMid):
            guard appliedIds.contains(id1) || appliedIds.contains(id2),
                  let nextP1 = activePointers[id1],
                  let nextP2 = activePointers[id2] else { return }
            let curMid = midpoint(nextP1, nextP2)
            emitScrollDelta(from: lastMid, to: curMid)
            state = .twoFingerScroll(id1: id1, id2: id2, lastMid: curMid)

        case let .twoFingerPan(id1, id2, lastMid, anchorSpan):
            guard appliedIds.contains(id1) || appliedIds.contains(id2),
                  let nextP1 = activePointers[id1],
                  let nextP2 = activePointers[id2] else { return }
            let curMid = midpoint(nextP1, nextP2)
            let curSpan = max(1, distance(nextP1, nextP2))
            if abs(curSpan - anchorSpan) >= configuration.minPinchSpanDeltaPoints {
                applyViewportStep(from: lastMid, to: curMid, fromSpan: anchorSpan, toSpan: curSpan)
                state = .twoFingerViewport(id1: id1, id2: id2, lastMid: curMid, lastSpan: curSpan)
            } else {
                applyViewportStep(from: lastMid, to: curMid, fromSpan: 1, toSpan: 1)
                state = .twoFingerPan(id1: id1, id2: id2, lastMid: curMid, anchorSpan: anchorSpan)
            }

        case let .twoFingerViewport(id1, id2, lastMid, lastSpan):
            guard appliedIds.contains(id1) || appliedIds.contains(id2),
                  let nextP1 = activePointers[id1],
                  let nextP2 = activePointers[id2] else { return }
            let curMid = midpoint(nextP1, nextP2)
            let curSpan = max(1, distance(nextP1, nextP2))
            applyViewportStep(from: lastMid, to: curMid, fromSpan: lastSpan, toSpan: curSpan)
            state = .twoFingerViewport(id1: id1, id2: id2, lastMid: curMid, lastSpan: curSpan)
        }
    }

    public func touchEnded(id: UInt32, at point: CGPoint, timestamp: TimeInterval) {
        guard activePointers[id] != nil else { return }
        // A swipe can cross its threshold on UP, and the last sample can
        // arrive before a scheduled long-press callback on a busy main thread.
        switch state {
        case .directCandidate, .trackpadCandidate, .threeFinger:
            touchMoved(id: id, to: point, timestamp: timestamp)
        default:
            break
        }
        finishTouch(id: id, at: point, timestamp: timestamp, cancelled: false)
    }

    public func touchCancelled(id: UInt32, at point: CGPoint, timestamp: TimeInterval) {
        finishTouch(id: id, at: point, timestamp: timestamp, cancelled: true)
    }

    /// Evaluates whether an armed long-press candidate has crossed `longPressDuration`.
    public func checkLongPress(at timestamp: TimeInterval) {
        triggerLongPress(at: timestamp)
    }

    /// Cancels all in-progress gestures and releases any held mouse buttons cleanly.
    public func cancelAllGestures() {
        cancelActiveDrag()
        inputController.finishTap()
        activePointers.removeAll()
        trackpadRemainder = .zero
        scrollRemainderV = 0
        scrollRemainderH = 0
        lastTap = nil
        state = .idle
    }

    /// Resets pinch-zoom back to 1.0x and notifies the feedback delegate.
    @discardableResult
    public func resetZoom() -> VideoViewportTransform {
        lastTap = nil
        let reset = inputController.coordinateMapper.resetZoom()
        feedbackDelegate?.mobileGestureDidUpdateViewport(reset)
        return reset
    }

    // MARK: - Private helpers

    private func nearbyTap(_ point: CGPoint, at time: TimeInterval, slop: CGFloat) -> Tap? {
        guard let tap = lastTap, time >= tap.time, time <= tap.time + configuration.doubleTapDragMaxInterval,
              distance(tap.point, point) <= slop, tap.layout == inputController.coordinateMapper.currentLayout,
              inputController.isLatestPointerAction(tap.generation) else { return nil }
        return tap
    }

    private func beginSingleFinger(id: UInt32, at point: CGPoint, timestamp: TimeInterval) {
        switch interactionMode {
        case .directTouch:
            if inputController.coordinateMapper.mapPoint(point, clampToVideoBounds: false) != nil {
                state = .directCandidate(id: id, start: point, last: point, startTime: timestamp)
            } else {
                lastTap = nil
                state = .outsideSingle(id: id, point: point)
            }

        case .trackpad:
            trackpadRemainder = .zero
            defer { lastTap = nil }
            if nearbyTap(point, at: timestamp, slop: configuration.tapSlopPoints * 2.5) != nil {
                state = inputController.pressMouseButton(.left)
                    ? .trackpadDrag(id: id, last: point, awaitingMotion: true) : .draining
            } else {
                state = .trackpadCandidate(id: id, start: point, last: point, startTime: timestamp, travel: 0)
            }
        }
    }

    private func beginTwoFinger(id1: UInt32, p1: CGPoint, id2: UInt32, p2: CGPoint, tapOrigin: CGPoint? = nil) {
        lastTap = nil
        trackpadRemainder = .zero
        let mid = midpoint(p1, p2)
        let span = distance(p1, p2)
        state = .twoFingerPending(
            id1: id1, start1: tapOrigin ?? p1, id2: id2, start2: p2,
            startMid: mid, startSpan: span, tapStart: tapOrigin == nil ? nil : firstDownTime
        )
    }

    private func sampleThreeFinger(_ previous: ThreeFingerChord, at timestamp: TimeInterval) {
        var chord = previous
        // One ulp compensates for rounding when a seconds timestamp comes
        // from a clock rather than from adding the tap duration to DOWN.
        if timestamp > chord.deadline.nextUp { chord.canTap = false }
        var offset: CGPoint = .zero
        for (id, point) in activePointers {
            guard let start = chord.starts[id] else { enterDraining(); return }
            if distance(start, point) > configuration.tapSlopPoints { chord.canTap = false }
            offset.x += point.x - start.x
            offset.y += point.y - start.y
        }

        if interactionMode == .trackpad && activePointers.count == 3 {
            offset.x /= 3
            offset.y /= 3
            if !chord.dragging && distance(.zero, offset) > configuration.tapSlopPoints {
                guard inputController.pressMouseButton(.left) else { enterDraining(); return }
                chord.dragging = true
                chord.canTap = false
            }
            if chord.dragging {
                // FlashLinkThreeFingerGesture forwards the centroid displacement
                // directly to the sensitivity accumulator, including the first step.
                emitRelativeMotion(dx: offset.x - chord.lastOffset.x, dy: offset.y - chord.lastOffset.y)
                chord.lastOffset = offset
            }
        }
        state = .threeFinger(chord)
    }

    private func triggerLongPress(at timestamp: TimeInterval) {
        guard let deadline = pendingLongPressDeadline, timestamp >= deadline else { return }
        switch state {
        case let .directCandidate(id, start, _, _):
            lastTap = nil
            guard sendPositionedClick(.right, at: start) != nil else { enterDraining(); return }
            state = .directLongPressCompleted(id: id)
            feedbackDelegate?.mobileGestureDidTriggerLongPressFeedback()

        case let .trackpadCandidate(id, _, last, _, _):
            if inputController.pressMouseButton(.left) {
                state = .trackpadDrag(id: id, last: last)
                feedbackDelegate?.mobileGestureDidTriggerLongPressFeedback()
            } else {
                state = .draining
            }

        default:
            break
        }
    }

    private func beginDirectDrag(id: UInt32, from start: CGPoint, current: CGPoint) {
        lastTap = nil
        // Defer DOWN until a slide is recognized. Taps still use positioned mouse clicks.
        guard inputController.handleTouchBegan(pointerId: id, at: start) != nil else {
            state = .draining
            return
        }
        state = .directDrag(id: id)
        moveDirectDrag(id: id, to: current)
    }

    private func moveDirectDrag(id: UInt32, to point: CGPoint) {
        guard let mapped = inputController.handleTouchMoved(pointerId: id, to: point) else {
            enterDraining()
            return
        }
        feedbackDelegate?.mobileGestureDidMapPoint(mapped)
    }

    private func finishTouch(id: UInt32, at point: CGPoint, timestamp: TimeInterval, cancelled: Bool) {
        guard activePointers.removeValue(forKey: id) != nil else { return }

        if cancelled {
            enterDraining()
            return
        }

        switch state {
        case let .directCandidate(id1, start, _, _) where id1 == id:
            // Windows evaluates a double click in desktop pixels. A few points
            // of finger jitter on a small screen can easily leave that rectangle.
            let first = nearbyTap(start, at: timestamp, slop: configuration.tapSlopPoints)
            lastTap = nil
            let layout = inputController.coordinateMapper.currentLayout
            if let generation = sendPositionedClick(.left, at: first?.point ?? start), first == nil {
                lastTap = Tap(point: start, time: timestamp, layout: layout, generation: generation)
            }
            state = activePointers.isEmpty ? .idle : .draining

        case let .directDrag(id1) where id1 == id:
            if let mapped = inputController.handleTouchEnded(pointerId: id, at: point) {
                feedbackDelegate?.mobileGestureDidMapPoint(mapped)
            }
            state = activePointers.isEmpty ? .idle : .draining

        case let .trackpadCandidate(id1, start, _, startTime, _) where id1 == id:
            // Between the 250 ms tap and the 500 ms hold a lift does nothing.
            if timestamp >= startTime, timestamp <= startTime + Self.trackpadTapWindow,
               let generation = inputController.tapMouseButton(.left) {
                lastTap = Tap(point: start, time: timestamp, layout: inputController.coordinateMapper.currentLayout,
                              generation: generation)
            }
            state = activePointers.isEmpty ? .idle : .draining

        case let .trackpadMove(id1, last) where id1 == id:
            emitTrackpadDelta(from: last, to: point)
            trackpadRemainder = .zero
            state = activePointers.isEmpty ? .idle : .draining

        case let .trackpadDrag(id1, last, awaitingMotion) where id1 == id:
            if !awaitingMotion || distance(last, point) > configuration.tapSlopPoints {
                emitTrackpadDelta(from: last, to: point)
            }
            releaseTrackpadDrag()
            state = activePointers.isEmpty ? .idle : .draining

        case let .twoFingerPending(id1, start1, id2, start2, _, _, tapStart):
            if let startTime = tapStart, (id == id1 || id == id2),
               timestamp >= startTime, timestamp <= (startTime + configuration.twoFingerTapMaxDuration).nextUp,
               distance(id == id1 ? start1 : start2, point) <= configuration.tapSlopPoints {
                state = .twoFingerOneLeft(
                    remainingId: id == id1 ? id2 : id1,
                    remainingStart: id == id1 ? start2 : start1,
                    startTime: startTime
                )
            } else {
                state = activePointers.isEmpty ? .idle : .draining
            }

        case let .twoFingerOneLeft(remainingId, remainingStart, startTime) where id == remainingId:
            if timestamp >= startTime, timestamp <= (startTime + configuration.twoFingerTapMaxDuration).nextUp,
               distance(remainingStart, point) <= configuration.tapSlopPoints {
                inputController.tapMouseButton(.right)
            }
            state = activePointers.isEmpty ? .idle : .draining

        case let .threeFinger(chord):
            // Releasing any finger ends dragging immediately. A stationary chord
            // owns the remaining contacts until the very last lift.
            if chord.dragging || !chord.canTap {
                enterDraining()
            } else if activePointers.isEmpty {
                state = .idle
                if timestamp >= firstDownTime && inputController.isInputEnabled {
                    feedbackDelegate?.mobileGestureDidRequestKeyboardToggle()
                }
            }

        case .twoFingerScroll, .twoFingerPan, .twoFingerViewport, .outsideSingle, .directLongPressCompleted, .draining, .idle:
            scrollRemainderV = 0
            scrollRemainderH = 0
            state = activePointers.isEmpty ? .idle : .draining

        default:
            state = activePointers.isEmpty ? .idle : .draining
        }
    }

    private func enterDraining() {
        cancelActiveDrag()
        inputController.finishTap()
        lastTap = nil
        trackpadRemainder = .zero
        state = activePointers.isEmpty ? .idle : .draining
    }

    private func cancelActiveDrag() {
        switch state {
        case let .directDrag(id):
            inputController.handleTouchEnded(pointerId: id, at: .zero, cancelled: true)
        case .trackpadDrag:
            releaseTrackpadDrag()
        case let .threeFinger(chord) where chord.dragging:
            releaseTrackpadDrag()
        default:
            break
        }
    }

    private func releaseTrackpadDrag() {
        trackpadRemainder = .zero
        if inputController.isMouseButtonPressed(.left) {
            inputController.handleMouseButton(.left, pressed: false)
        }
    }

    private func sendPositionedClick(_ button: RemoteMouseButton, at point: CGPoint) -> UInt64? {
        guard let generation = inputController.tapMouseButton(button, at: point) else { return nil }
        if let mapped = inputController.coordinateMapper.mapPoint(point, clampToVideoBounds: false) {
            feedbackDelegate?.mobileGestureDidMapPoint(mapped)
        }
        return generation
    }

    private func emitTrackpadDelta(from previous: CGPoint, to current: CGPoint) {
        // Match Android's 1280×720 reference surface. Local zoom and stream resolution
        // should never change how far the pointer moves for the same finger motion.
        let size = inputController.coordinateMapper.baseVideoDisplayRect.size
        guard size.width > 0, size.height > 0 else { return }
        let dx = (current.x - previous.x) * 1280 / size.width
        let dy = (current.y - previous.y) * 720 / size.height
        emitRelativeMotion(dx: dx, dy: dy)
    }

    private func emitRelativeMotion(dx: CGFloat, dy: CGFloat) {
        guard dx.isFinite, dy.isFinite, dx != 0 || dy != 0 else { return }
        let value = configuration.trackpadSensitivity
        let speed = value.isFinite ? min(6, max(0.3, value)) : 1
        let x = trackpadRemainder.x + dx * speed
        let y = trackpadRemainder.y + dy * speed
        guard x.isFinite, y.isFinite else { return }
        // Java Math.round ties toward positive infinity, including negative
        // halves. Keeping the residual avoids drift on slow diagonal moves.
        let stepX = floor(x + 0.5)
        let stepY = floor(y + 0.5)
        trackpadRemainder = CGPoint(x: x - stepX, y: y - stepY)
        guard stepX != 0 || stepY != 0 else { return }
        inputController.handleRawRelativeMouseMove(
            deltaX: Int16(min(CGFloat(Int16.max), max(CGFloat(Int16.min), stepX))),
            deltaY: Int16(min(CGFloat(Int16.max), max(CGFloat(Int16.min), stepY)))
        )
    }

    private func emitScrollDelta(from previous: CGPoint, to current: CGPoint) {
        let sign: CGFloat = configuration.naturalScrolling ? 1.0 : -1.0
        let rawV = (current.y - previous.y) * configuration.scrollUnitsPerPoint * sign
        // Windows WM_MOUSEHWHEEL positive scrolls right, so dragging fingers left under natural
        // scrolling produces positive horizontal scroll.
        let rawH = -(current.x - previous.x) * configuration.scrollUnitsPerPoint * sign

        let accV = scrollRemainderV + rawV
        let accH = scrollRemainderH + rawH
        let stepV = Int(accV.rounded())
        let stepH = Int(accH.rounded())
        scrollRemainderV = accV - CGFloat(stepV)
        scrollRemainderH = accH - CGFloat(stepH)

        let v = Int16(clamping: stepV)
        let h = Int16(clamping: stepH)
        if v != 0 || h != 0 {
            inputController.handleScroll(vertical: v, horizontal: h)
        }
    }

    private func applyViewportStep(from prevMid: CGPoint, to curMid: CGPoint, fromSpan: CGFloat, toSpan: CGFloat) {
        let safeFromSpan = max(1.0, fromSpan)
        let safeToSpan = max(1.0, toSpan)
        let factor = safeToSpan / safeFromSpan
        let updated = inputController.coordinateMapper.applyPinch(
            from: prevMid,
            to: curMid,
            scaleFactor: factor,
            maxScale: configuration.maxZoomScale
        )
        feedbackDelegate?.mobileGestureDidUpdateViewport(updated)
    }

    private func distance(_ a: CGPoint, _ b: CGPoint) -> CGFloat {
        hypot(b.x - a.x, b.y - a.y)
    }

    private func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
    }
}
