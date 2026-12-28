// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
import Foundation

/// Physical pointing devices have independent preferences from gestures
/// emulated by touching the display. Locking also requires a grant from UIKit.
public struct ApplePointerSettings: Equatable, Sendable {
    public let relative: Bool
    public let sensitivity: CGFloat
    public let reverseScroll: Bool
    public let lockPointer: Bool
    public let trackpadGestures: Bool

    public init(relative: Bool = false, sensitivity: CGFloat = 1, reverseScroll: Bool = false,
                lockPointer: Bool = false, trackpadGestures: Bool = true) {
        self.relative = relative
        self.sensitivity = sensitivity.isFinite ? min(4, max(0.25, sensitivity)) : 1
        self.reverseScroll = reverseScroll
        self.lockPointer = relative && lockPointer
        self.trackpadGestures = trackpadGestures
    }
}

/// One iPadOS system pointer, independent of the simulated trackpad used by fingers.
/// The host view serializes these callbacks on the main thread.
final class ApplePointerAdapter {
    private let input: AppleInputController
    private var contact: ObjectIdentifier?
    private var epoch: UInt64?
    private var buttons: Set<RemoteMouseButton> = []
    private var held: [RemoteMouseButton] = []
    private var scrollEpoch: UInt64?
    private var localPan = false
    private var pinch: (point: CGPoint, epoch: UInt64)?
    private var lockEpoch: UInt64?
    private var wheel = CGPoint.zero
    private var remainder: CGPoint = .zero
    private var anchor: (point: CGPoint, epoch: UInt64)?
    private var movement = CGPoint.zero

    var settings = ApplePointerSettings() {
        didSet { if oldValue != settings { cancel() } }
    }

    init(input: AppleInputController) {
        self.input = input
    }

    var isLocked: Bool { lockEpoch != nil && lockEpoch == input.inputEpoch }
    var isTracking: Bool { (contact != nil && epoch == input.inputEpoch) || (isLocked && !held.isEmpty) }

    func hover(at point: CGPoint) {
        guard !isLocked, !isTracking, pinch == nil, !localPan, point.x.isFinite, point.y.isFinite else { return }
        if !settings.relative {
            input.handlePointerMoved(to: point, clampToVideoBounds: false)
        } else if let epoch = input.inputEpoch {
            input.performIfCurrent(epoch) {
                guard accepts(point) else { resetPosition(); return }
                moveRelative(to: point, epoch: epoch)
            }
        }
    }

    func endHover() {
        if !isTracking && !isLocked { resetPosition() }
    }

    private func resetPosition() {
        anchor = nil
        movement = .zero
    }

    private func accepts(_ point: CGPoint) -> Bool {
        point.x.isFinite && point.y.isFinite &&
            input.coordinateMapper.mapPoint(point, clampToVideoBounds: false) != nil
    }

    private func moveRelative(to point: CGPoint, epoch: UInt64) {
        defer { anchor = (point, epoch) }
        guard let anchor, anchor.epoch == epoch else {
            movement = .zero
            return
        }
        let delta = input.coordinateMapper.mapRelativeDelta(
            CGVector(dx: point.x - anchor.point.x, dy: point.y - anchor.point.y)
        )
        move(dx: delta.dx, dy: delta.dy)
    }

    private func move(dx: CGFloat, dy: CGFloat) {
        // Keep subpixel motion, especially on a zoomed desktop at low speed.
        let x = Self.wholeUnits(dx * settings.sensitivity, remainder: &movement.x)
        let y = Self.wholeUnits(dy * settings.sensitivity, remainder: &movement.y)
        input.handleRawRelativeMouseMove(deltaX: x, deltaY: y)
    }

    // Raw GameController input is active only while the owning scene is
    // actually locked. Ignore buttons held when focus or ownership changed.
    func beginLock(alreadyPressed: Set<RemoteMouseButton>) {
        cancel()
        guard settings.lockPointer, let epoch = input.inputEpoch else { return }
        lockEpoch = epoch
        buttons = alreadyPressed
    }

    func lockedMove(dx: CGFloat, dy: CGFloat) {
        guard dx.isFinite, dy.isFinite else { return }
        input.performIfCurrent(lockEpoch) {
            // GameController uses positive Y up. Raw deltas do not depend
            // on the screen edge, stream resolution or local zoom.
            move(dx: dx, dy: -dy)
        }
    }

    func lockedButton(_ button: RemoteMouseButton, down: Bool) {
        input.performIfCurrent(lockEpoch) {
            if down {
                guard buttons.insert(button).inserted, !input.isMouseButtonPressed(button) else { return }
                input.handleMouseButton(button, pressed: true)
                if input.isMouseButtonPressed(button) { held.append(button) }
            } else {
                buttons.remove(button)
                guard let index = held.firstIndex(of: button) else { return }
                held.remove(at: index)
                input.handleMouseButton(button, pressed: false)
            }
        }
    }

    func lockedScroll(x: CGFloat, y: CGFloat) {
        guard x.isFinite, y.isFinite else { return }
        input.performIfCurrent(lockEpoch) {
            let units: CGFloat = settings.reverseScroll ? -120 : 120
            let horizontal = Self.wholeUnits(x * units, remainder: &wheel.x)
            let vertical = Self.wholeUnits(y * units, remainder: &wheel.y)
            input.handleScroll(vertical: vertical, horizontal: horizontal)
        }
    }

    // UIEvent.ButtonMask is one-based: primary, secondary, then buttons 3...5.
    // The wire format uses a different order for right and middle.
    static func buttons(mask: Int) -> Set<RemoteMouseButton> {
        let order: [RemoteMouseButton] = [.left, .right, .middle, .x1, .x2]
        return Set(order.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element })
    }

    func begin(_ id: ObjectIdentifier, buttons next: Set<RemoteMouseButton>, at point: CGPoint) {
        guard !isLocked, !isTracking, let epoch = input.inputEpoch else { return }
        cancel()
        contact = id
        self.epoch = epoch
        // Even a rejected initial press owns this contact until UP. Dragging
        // out of a black bar must not acquire new buttons over the image.
        input.performIfCurrent(epoch) {
            if settings.relative {
                guard accepts(point) else { return }
                anchor = (point, epoch)
            }
            update(next, at: point)
        }
    }

    func move(_ id: ObjectIdentifier, to point: CGPoint, buttons next: Set<RemoteMouseButton>? = nil) {
        guard contact == id, !held.isEmpty, let point = visiblePoint(point) else { return }
        input.performIfCurrent(epoch) {
            if settings.relative, let epoch { moveRelative(to: point, epoch: epoch) }
            if let next, next != buttons { update(next, at: point) }
            else if !settings.relative { input.handlePointerMoved(to: point) }
        }
    }

    private func update(_ next: Set<RemoteMouseButton>, at point: CGPoint) {
        for button in held.reversed() where !next.contains(button) {
            input.handleMouseButton(button, pressed: false, at: settings.relative ? nil : visiblePoint(point))
        }
        held.removeAll { !next.contains($0) }
        // Record rejected buttons in the mask too. Repeats cannot replay a
        // queue-full DOWN or release a button owned by a different gesture.
        let pressed = next.subtracting(buttons)
        buttons = next
        guard point.x.isFinite, point.y.isFinite else { return }
        if settings.relative && !accepts(point) { return }
        for button in RemoteMouseButton.allCases where pressed.contains(button) {
            guard !input.isMouseButtonPressed(button) else { continue }
            input.handleMouseButton(button, pressed: true, at: settings.relative ? nil : point)
            if input.isMouseButtonPressed(button) { held.append(button) }
        }
    }

    func end(_ id: ObjectIdentifier, at point: CGPoint?) {
        guard contact == id else { return }
        input.performIfCurrent(epoch) {
            let final = point.flatMap(visiblePoint)
            if settings.relative, !held.isEmpty, let final, let epoch {
                moveRelative(to: final, epoch: epoch)
            }
            for button in held.reversed() {
                input.handleMouseButton(button, pressed: false, at: settings.relative ? nil : final)
            }
        }
        contact = nil
        epoch = nil
        buttons.removeAll()
        held.removeAll()
        resetPosition()
    }

    func cancel() {
        if let contact { end(contact, at: nil) }
        if let lockEpoch {
            input.performIfCurrent(lockEpoch) {
                for button in held.reversed() { input.handleMouseButton(button, pressed: false) }
            }
            self.lockEpoch = nil
            held.removeAll()
            buttons.removeAll()
            wheel = .zero
        }
        endPinch()
        resetPosition()
        endScroll()
    }

    // UIKit can track a drag outside this view. Clamp to the visible viewport
    // first so a zoomed drag cannot select an offscreen portion of the desktop.
    private func visiblePoint(_ point: CGPoint) -> CGPoint? {
        guard point.x.isFinite, point.y.isFinite else { return nil }
        let layout = input.coordinateMapper.currentLayout
        let origin = layout.viewportOffset
        return CGPoint(
            x: min(max(point.x, origin.x), origin.x + layout.containerSize.width),
            y: min(max(point.y, origin.y), origin.y + layout.containerSize.height)
        )
    }

    func beginPinch(at point: CGPoint) {
        endPinch()
        guard settings.trackpadGestures, !isLocked, !isTracking, accepts(point),
              let epoch = input.inputEpoch else { return }
        endScroll()
        resetPosition()
        pinch = (point, epoch)
    }

    func pinch(to point: CGPoint, factor: CGFloat, maxScale: CGFloat) -> VideoViewportTransform? {
        guard let pinch, factor.isFinite, factor > 0, point.x.isFinite, point.y.isFinite else { return nil }
        var updated: VideoViewportTransform?
        input.performIfCurrent(pinch.epoch) {
            updated = input.coordinateMapper.applyPinch(from: pinch.point, to: point, scaleFactor: factor,
                                                        maxScale: maxScale)
            self.pinch = (point, pinch.epoch)
        }
        return updated
    }

    func endPinch() { pinch = nil }

    func beginScroll(at point: CGPoint, continuous: Bool = false) {
        endScroll()
        guard !isLocked, !isTracking, pinch == nil, point.x.isFinite, point.y.isFinite else { return }
        // The pointer can already be stationary when the stream becomes active.
        guard let epoch = input.inputEpoch else { return }
        input.performIfCurrent(epoch) {
            if continuous && settings.trackpadGestures && input.coordinateMapper.currentLayout.zoomTransform.isZoomed {
                guard accepts(point) else { return }
                scrollEpoch = epoch
                localPan = true
                resetPosition()
            } else if settings.relative {
                if accepts(point) { scrollEpoch = epoch }
                resetPosition()
            } else if input.handlePointerMoved(to: point, clampToVideoBounds: false) != nil {
                scrollEpoch = epoch
            }
        }
    }

    @discardableResult
    func scroll(by delta: CGPoint, discrete: Bool,
                configuration: MobileGestureConfiguration) -> VideoViewportTransform? {
        guard let scrollEpoch, scrollEpoch == input.inputEpoch else { endScroll(); return nil }
        let positive = configuration.naturalScrolling != settings.reverseScroll
        let scale = configuration.scrollUnitsPerPoint * (positive ? 1 : -1)
        guard delta.x.isFinite, delta.y.isFinite, scale.isFinite else { return nil }
        if localPan {
            var updated: VideoViewportTransform?
            input.performIfCurrent(scrollEpoch) {
                updated = input.coordinateMapper.applyPinch(from: .zero, to: delta, scaleFactor: 1,
                                                            maxScale: configuration.maxZoomScale)
            }
            return updated
        }
        // Positive Windows wheel units move up vertically and right horizontally.
        let vertical = Self.wheelUnits(delta.y * scale, discrete: discrete, remainder: &remainder.y)
        let horizontal = Self.wheelUnits(-delta.x * scale, discrete: discrete, remainder: &remainder.x)
        input.performIfCurrent(scrollEpoch) {
            input.handleScroll(vertical: vertical, horizontal: horizontal)
        }
        return nil
    }

    private static func wheelUnits(_ value: CGFloat, discrete: Bool, remainder: inout CGFloat) -> Int16 {
        guard value.isFinite, value != 0 else { return 0 }
        if discrete { return value > 0 ? 120 : -120 }
        return wholeUnits(value, remainder: &remainder)
    }

    private static func wholeUnits(_ value: CGFloat, remainder: inout CGFloat) -> Int16 {
        let sum = value + remainder
        guard sum.isFinite else { return 0 }
        let whole = sum.rounded(.towardZero)
        remainder = sum - whole
        return Int16(min(CGFloat(Int16.max), max(CGFloat(Int16.min), whole)))
    }

    func endScroll() {
        scrollEpoch = nil
        localPan = false
        remainder = .zero
    }
}
