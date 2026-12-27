// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
import Foundation

/// Physical pointing devices have independent preferences from gestures
/// emulated by touching the display. Relative movement remains window-bound.
public struct ApplePointerSettings: Equatable, Sendable {
    public let relative: Bool
    public let sensitivity: CGFloat
    public let reverseScroll: Bool

    public init(relative: Bool = false, sensitivity: CGFloat = 1, reverseScroll: Bool = false) {
        self.relative = relative
        self.sensitivity = sensitivity.isFinite ? min(4, max(0.25, sensitivity)) : 1
        self.reverseScroll = reverseScroll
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
    private var remainder: CGPoint = .zero
    private var anchor: (point: CGPoint, epoch: UInt64)?
    private var movement = CGPoint.zero

    var settings = ApplePointerSettings() {
        didSet { if oldValue != settings { cancel() } }
    }

    init(input: AppleInputController) {
        self.input = input
    }

    var isTracking: Bool { contact != nil && epoch == input.inputEpoch }

    func hover(at point: CGPoint) {
        guard !isTracking, point.x.isFinite, point.y.isFinite else { return }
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
        if !isTracking { resetPosition() }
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
        // Keep subpixel motion, especially on a zoomed desktop at low speed.
        let x = Self.wholeUnits(delta.dx * settings.sensitivity, remainder: &movement.x)
        let y = Self.wholeUnits(delta.dy * settings.sensitivity, remainder: &movement.y)
        input.handleRawRelativeMouseMove(deltaX: x, deltaY: y)
    }

    // UIEvent.ButtonMask is one-based: primary, secondary, then buttons 3...5.
    // The wire format uses a different order for right and middle.
    static func buttons(mask: Int) -> Set<RemoteMouseButton> {
        let order: [RemoteMouseButton] = [.left, .right, .middle, .x1, .x2]
        return Set(order.enumerated().compactMap { mask & (1 << $0.offset) == 0 ? nil : $0.element })
    }

    func begin(_ id: ObjectIdentifier, buttons next: Set<RemoteMouseButton>, at point: CGPoint) {
        guard !isTracking, let epoch = input.inputEpoch else { return }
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

    func beginScroll(at point: CGPoint) {
        endScroll()
        guard !isTracking, point.x.isFinite, point.y.isFinite else { return }
        // The pointer can already be stationary when the stream becomes active.
        guard let epoch = input.inputEpoch else { return }
        input.performIfCurrent(epoch) {
            if settings.relative {
                if accepts(point) { scrollEpoch = epoch }
                resetPosition()
            } else if input.handlePointerMoved(to: point, clampToVideoBounds: false) != nil {
                scrollEpoch = epoch
            }
        }
    }

    func scroll(by delta: CGPoint, discrete: Bool, configuration: MobileGestureConfiguration) {
        guard let scrollEpoch, scrollEpoch == input.inputEpoch else { endScroll(); return }
        let positive = configuration.naturalScrolling != settings.reverseScroll
        let scale = configuration.scrollUnitsPerPoint * (positive ? 1 : -1)
        guard delta.x.isFinite, delta.y.isFinite, scale.isFinite else { return }
        // Positive Windows wheel units move up vertically and right horizontally.
        let vertical = Self.wheelUnits(delta.y * scale, discrete: discrete, remainder: &remainder.y)
        let horizontal = Self.wheelUnits(-delta.x * scale, discrete: discrete, remainder: &remainder.x)
        input.performIfCurrent(scrollEpoch) {
            input.handleScroll(vertical: vertical, horizontal: horizontal)
        }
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
        remainder = .zero
    }
}
