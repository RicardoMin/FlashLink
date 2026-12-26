// SPDX-License-Identifier: GPL-3.0-only

import CoreGraphics
import Foundation

/// One iPadOS system pointer, independent of the simulated trackpad used by fingers.
/// The host view serializes these callbacks on the main thread.
final class ApplePointerAdapter {
    private let input: AppleInputController
    private var contact: ObjectIdentifier?
    private var heldButton: RemoteMouseButton?
    private var scrolling = false
    private var remainder: CGPoint = .zero

    init(input: AppleInputController) {
        self.input = input
    }

    var isTracking: Bool { contact != nil }

    func hover(at point: CGPoint) {
        guard !isTracking, point.x.isFinite, point.y.isFinite else { return }
        input.handlePointerMoved(to: point, clampToVideoBounds: false)
    }

    func begin(_ id: ObjectIdentifier, button: RemoteMouseButton?, at point: CGPoint) {
        guard !isTracking, input.isInputEnabled else { return }
        endScroll()
        // Remember even a rejected press until UP. Entering the image from a
        // black bar must never manufacture a new click or an unpaired release.
        contact = id
        guard let button, point.x.isFinite, point.y.isFinite,
              !input.isMouseButtonPressed(button) else { return }
        input.handleMouseButton(button, pressed: true, at: point)
        if input.isMouseButtonPressed(button) { heldButton = button }
    }

    func move(_ id: ObjectIdentifier, to point: CGPoint) {
        guard contact == id, let button = heldButton, input.isMouseButtonPressed(button),
              let point = visiblePoint(point) else { return }
        input.handlePointerMoved(to: point)
    }

    func end(_ id: ObjectIdentifier, at point: CGPoint?) {
        guard contact == id else { return }
        contact = nil
        let button = heldButton
        heldButton = nil
        guard let button, input.isMouseButtonPressed(button) else { return }
        input.handleMouseButton(button, pressed: false, at: point.flatMap(visiblePoint))
    }

    func cancel() {
        if let contact { end(contact, at: nil) }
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
        scrolling = input.handlePointerMoved(to: point, clampToVideoBounds: false) != nil
    }

    func scroll(by delta: CGPoint, discrete: Bool, configuration: MobileGestureConfiguration) {
        guard scrolling, input.isInputEnabled else { endScroll(); return }
        let scale = configuration.scrollUnitsPerPoint * (configuration.naturalScrolling ? 1 : -1)
        guard delta.x.isFinite, delta.y.isFinite, scale.isFinite else { return }
        // Positive Windows wheel units move up vertically and right horizontally.
        let vertical = Self.wheelUnits(delta.y * scale, discrete: discrete, remainder: &remainder.y)
        let horizontal = Self.wheelUnits(-delta.x * scale, discrete: discrete, remainder: &remainder.x)
        input.handleScroll(vertical: vertical, horizontal: horizontal)
    }

    private static func wheelUnits(_ value: CGFloat, discrete: Bool, remainder: inout CGFloat) -> Int16 {
        guard value.isFinite, value != 0 else { return 0 }
        if discrete { return value > 0 ? 120 : -120 }
        let sum = value + remainder
        let whole = sum.rounded(.towardZero)
        remainder = sum - whole
        return Int16(min(CGFloat(Int16.max), max(CGFloat(Int16.min), whole)))
    }

    func endScroll() {
        scrolling = false
        remainder = .zero
    }
}
