// SPDX-License-Identifier: GPL-3.0-only

import SwiftUI
import UIKit

/// Store fractions of the available travel, never coordinates tied to a
/// particular orientation, Split View size or safe area.
struct OverlayPlacement {
    let size: CGSize
    let bounds: CGSize
    @Binding var x: Double
    @Binding var y: Double

    private var travel: CGSize {
        CGSize(width: max(0, bounds.width - size.width), height: max(0, bounds.height - size.height))
    }

    func center(_ delta: CGSize = .zero) -> CGPoint {
        CGPoint(x: size.width / 2 + max(0, min(travel.width, x * travel.width + delta.width)),
                y: size.height / 2 + max(0, min(travel.height, y * travel.height + delta.height)))
    }

    func drag(_ delta: GestureState<CGSize>, minimum: CGFloat = 6) -> some Gesture {
        DragGesture(minimumDistance: minimum, coordinateSpace: .global)
            .updating(delta) { value, state, _ in state = value.translation }
            .onEnded { value in save(value.translation) }
    }

    func save(_ delta: CGSize) {
        let point = center(delta)
        if travel.width > 0 { x = (point.x - size.width / 2) / travel.width }
        if travel.height > 0 { y = (point.y - size.height / 2) / travel.height }
    }
}

struct StreamControlButton: View {
    @AppStorage("flashlink.mobile.orb.x") private var x = 0.0
    @AppStorage("flashlink.mobile.orb.y") private var y = 0.32
    @AppStorage("flashlink.mobile.orb.opacity") private var idleOpacity = 0.46
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var delta = CGSize.zero
    @State private var faded = false
    let action: () -> Void

    var body: some View {
        GeometryReader { proxy in
            let placement = OverlayPlacement(size: CGSize(width: 52, height: 52),
                                             bounds: proxy.size, x: $x, y: $y)
            Image("FlashLinkMark").resizable().scaledToFit()
                .frame(width: 27, height: 27)
                .frame(width: 46, height: 46)
                .background(.thickMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.5), lineWidth: 1))
                .shadow(color: .black.opacity(0.28), radius: 6, y: 2)
                .frame(width: 52, height: 52)
                .opacity(faded && delta == .zero ? max(0.25, min(1, idleOpacity)) : 1)
                .accessibilityHidden(true)
                // Keep a fully opaque UIKit hit target above the remote view
                // even while the glyph is fading. Consume both tap and pan.
                .overlay {
                    OrbTarget(tap: action, move: { delta = $0 }, finish: { offset in
                        if let offset { placement.save(offset) }
                        delta = .zero
                    })
                }
                .position(placement.center(delta))
                .task(id: delta == .zero) {
                    faded = false
                    guard delta == .zero else { return }
                    do { try await Task.sleep(nanoseconds: 1_500_000_000) } catch { return }
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) { faded = true }
                }
        }
        .padding(4)
    }
}

private struct OrbTarget: UIViewRepresentable {
    let tap: () -> Void
    let move: (CGSize) -> Void
    let finish: (CGSize?) -> Void

    func makeUIView(context: Context) -> Target { Target() }
    func updateUIView(_ view: Target, context: Context) { view.actions = self }

    final class Target: UIButton {
        var actions: OrbTarget?

        init() {
            super.init(frame: .zero)
            accessibilityLabel = "串流控制中心"
            accessibilityIdentifier = "stream.orb"
            accessibilityHint = "轻点打开控制中心，拖动可调整位置"
            addTarget(self, action: #selector(openControls), for: .touchUpInside)
            addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(drag(_:))))
        }

        required init?(coder: NSCoder) { nil }

        @objc private func openControls() { actions?.tap() }

        @objc private func drag(_ gesture: UIPanGestureRecognizer) {
            let translation = gesture.translation(in: window)
            let offset = CGSize(width: translation.x, height: translation.y)
            switch gesture.state {
            case .began, .changed: actions?.move(offset)
            case .ended: actions?.finish(offset)
            case .cancelled, .failed: actions?.finish(nil)
            default: break
            }
        }
    }
}

/// UIControl delivers a real DOWN and a terminal UP/cancel. A SwiftUI tap
/// recognizer alone cannot keep a remote key pressed while another finger
/// moves the mouse or presses a second key.
@MainActor
final class OverlayPressControl: UIControl {
    var down: () -> Void = {}
    var up: (Bool) -> Void = { _ in }
    private(set) var held = false

    init() {
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = .button
    }

    required init?(coder: NSCoder) { nil }

    override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
        guard !held, window?.isKeyWindow == true, window?.windowScene?.activationState == .foregroundActive
        else { return false }
        held = true
        down()
        return true
    }

    override func endTracking(_ touch: UITouch?, with event: UIEvent?) {
        finish(cancelled: touch.map { !bounds.contains($0.location(in: self)) } ?? true)
    }

    override func cancelTracking(with event: UIEvent?) { finish(cancelled: true) }

    func finish(cancelled: Bool) {
        guard held else { return }
        held = false
        up(cancelled)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        if window != newWindow { finish(cancelled: true) }
        super.willMove(toWindow: newWindow)
    }

    override func accessibilityActivate() -> Bool {
        guard window?.isKeyWindow == true, !held else { return false }
        down()
        up(false)
        return true
    }
}

struct PressSurface: UIViewRepresentable {
    let label: String
    let down: () -> Void
    let up: () -> Void

    func makeUIView(context: Context) -> OverlayPressControl { OverlayPressControl() }

    func updateUIView(_ view: OverlayPressControl, context: Context) {
        view.accessibilityLabel = label
        view.down = down
        view.up = { _ in up() }
    }

    static func dismantleUIView(_ view: OverlayPressControl, coordinator: ()) {
        view.finish(cancelled: true)
    }
}
