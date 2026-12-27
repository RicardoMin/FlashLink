// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

struct GamepadPanel: View {
    @Binding var mode: ApplePadMode
    @Binding var scale: Double
    @Binding var opacity: Double
    @Binding var deadZone: Double
    @Binding var physical: Bool
    @Binding var haptics: Bool
    let arrange: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 13) {
            Picker("虚拟操控", selection: $mode) {
                Text("关闭").tag(ApplePadMode.off)
                Text("WASD").tag(ApplePadMode.wasd)
                Text("方向键").tag(ApplePadMode.arrows)
                Text("手柄").tag(ApplePadMode.gamepad)
            }.pickerStyle(.segmented)
            if mode != .off {
                HStack {
                    Button("调整位置", action: arrange)
                    Spacer()
                    Button("返回桌面", action: close).buttonStyle(.borderedProminent)
                }.buttonStyle(.bordered)
                adjustment("按键大小", value: $scale, range: 0.8...1.2)
                adjustment("不透明度", value: $opacity, range: 0.35...1)
                Toggle("按键触感", isOn: $haptics)
            }
            if mode != .off || physical {
                adjustment("摇杆死区", value: $deadZone, range: 0.04...0.34, step: 0.01)
            }
            Toggle("转发外接手柄", isOn: $physical)
            Text("支持一个扩展型手柄，与屏幕手柄共用玩家 1。Windows 需启用手柄转发并安装虚拟手柄驱动。WASD 和方向键使用键盘输入。")
                .font(.footnote).foregroundStyle(.secondary)
            Button("恢复默认布局") {
                for group in PadGroup.allCases {
                    UserDefaults.standard.removeObject(forKey: group.xKey)
                    UserDefaults.standard.removeObject(forKey: group.yKey)
                }
                scale = 1
                opacity = 0.76
                deadZone = 0.14
            }.frame(minHeight: 44)
        }
        .padding(.vertical, 10)
    }

    private func adjustment(_ label: String, value: Binding<Double>, range: ClosedRange<Double>,
                            step: Double = 0.05) -> some View {
        HStack(spacing: 12) {
            Text(label)
            Slider(value: value, in: range, step: step).accessibilityLabel(label)
            Text("\(Int((value.wrappedValue * 100).rounded()))%").monospacedDigit().frame(minWidth: 52)
        }.font(.subheadline)
    }
}

private enum PadGroup: String, CaseIterable {
    case left, right, directions, actions, leftShoulder, rightShoulder, menu
    var xKey: String { "flashlink.mobile.pad.\(rawValue).x" }
    var yKey: String { "flashlink.mobile.pad.\(rawValue).y" }
    var initialX: Double {
        switch self {
        case .menu: return 0.5
        case .right, .actions, .rightShoulder: return 0.98
        default: return 0.02
        }
    }
    var initialY: Double {
        switch self {
        case .left, .right, .menu: return 0.98
        case .directions, .actions: return 0.38
        default: return 0.02
        }
    }
}

/// Hit testing stays on the actual buttons and sticks. Empty areas between
/// the groups still belong to the remote desktop, except during layout edits.
struct VirtualGamepad: View {
    let pad: AppleGamepad
    let mode: ApplePadMode
    let scale: Double
    let opacity: Double
    let deadZone: Double
    let haptics: Bool
    let arranging: Bool

    var body: some View {
        GeometryReader { proxy in
            let bounds = proxy.size
            let unit = min(160 * scale, bounds.width * 0.35, bounds.height * 0.32, max(96, bounds.height * 0.34 * scale))
            let square = CGSize(width: unit, height: unit)
            let key = min(56 * scale, bounds.width / 9.5, max(36, unit * 0.36))
            let shoulder = CGSize(width: key * 3, height: key)
            group(.left, square, bounds) {
                PadStick(pad: pad, left: true, mode: mode, deadZone: deadZone)
            }
            if mode == .gamepad {
                group(.right, square, bounds) {
                    PadStick(pad: pad, left: false, mode: mode, deadZone: deadZone)
                }
                group(.directions, square, bounds) {
                    diamond([("↑", .up), ("←", .left), ("→", .right), ("↓", .down)], unit)
                }
                group(.actions, square, bounds) {
                    diamond([("Y", .y), ("X", .x), ("B", .b), ("A", .a)], unit)
                }
                group(.leftShoulder, shoulder, bounds) {
                    HStack(spacing: 3) {
                        button("LT") { pad.trigger(left: true, pressed: $0) }
                        button("LB", .leftBumper)
                        button("L3", .leftStick)
                    }
                }
                group(.rightShoulder, shoulder, bounds) {
                    HStack(spacing: 3) {
                        button("R3", .rightStick)
                        button("RB", .rightBumper)
                        button("RT") { pad.trigger(left: false, pressed: $0) }
                    }
                }
                group(.menu, CGSize(width: key * 2.5, height: key), bounds) {
                    HStack(spacing: 4) {
                        button("Back", .back)
                        button("Start", .menu)
                    }
                }
            }
        }
        .padding(6)
        .opacity(arranging ? 1 : min(1, max(0.35, opacity)))
    }

    private func group<Content: View>(_ id: PadGroup, _ size: CGSize, _ bounds: CGSize,
                                      @ViewBuilder content: () -> Content) -> some View {
        MovablePadGroup(id: id, size: size, bounds: bounds, arranging: arranging, content: content())
    }

    private func diamond(_ items: [(String, ApplePadButton)], _ unit: CGFloat) -> some View {
        let size = unit * 0.37
        let positions = [(0.5, 0.18), (0.18, 0.5), (0.82, 0.5), (0.5, 0.82)]
        return ZStack {
            ForEach(items.indices, id: \.self) { index in
                button(items[index].0, items[index].1)
                    .frame(width: size, height: size)
                    .position(x: unit * positions[index].0, y: unit * positions[index].1)
            }
        }
    }

    private func button(_ label: String, _ flag: ApplePadButton) -> some View {
        button(label) { pad.button(flag, pressed: $0) }
    }

    private func button(_ label: String, action: @escaping (Bool) -> Void) -> some View {
        PadButton(label: label, haptics: haptics, action: action)
    }
}

private struct MovablePadGroup<Content: View>: View {
    let size: CGSize
    let bounds: CGSize
    let arranging: Bool
    let content: Content
    @AppStorage private var x: Double
    @AppStorage private var y: Double
    @GestureState private var delta = CGSize.zero

    init(id: PadGroup, size: CGSize, bounds: CGSize, arranging: Bool, content: Content) {
        self.size = size
        self.bounds = bounds
        self.arranging = arranging
        self.content = content
        _x = AppStorage(wrappedValue: id.initialX, id.xKey)
        _y = AppStorage(wrappedValue: id.initialY, id.yKey)
    }

    var body: some View {
        let placement = OverlayPlacement(size: size, bounds: bounds, x: $x, y: $y)
        content.frame(width: size.width, height: size.height)
            .allowsHitTesting(!arranging)
            .overlay {
                if arranging {
                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.flashAction.opacity(0.28))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(.white, style: StrokeStyle(dash: [5])))
                        .contentShape(Rectangle())
                        .gesture(placement.drag($delta, minimum: 1))
                }
            }
            .position(placement.center(delta))
    }
}

private struct PadButton: View {
    let label: String
    let haptics: Bool
    let action: (Bool) -> Void
    @State private var held = false

    var body: some View {
        Text(label).font(.body.weight(.bold)).foregroundStyle(.white)
            .minimumScaleFactor(0.62).lineLimit(1).padding(3)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(held ? Color.flashAction : Color.black.opacity(0.74), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.65), lineWidth: 1))
            .accessibilityHidden(true)
            .overlay {
                PressSurface(label: label) {
                    held = true
                    if haptics { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                    action(true)
                } up: {
                    held = false
                    action(false)
                }
            }
    }
}

private struct PadStick: View {
    let pad: AppleGamepad
    let left: Bool
    let mode: ApplePadMode
    let deadZone: Double
    @State private var offset = CGSize.zero

    var body: some View {
        GeometryReader { proxy in
            let radius = proxy.size.width / 2
            ZStack {
                Circle().fill(.black.opacity(0.55)).overlay(Circle().stroke(.white.opacity(0.78)))
                Circle().stroke(.white.opacity(0.32)).padding(radius * 0.28)
                Circle().fill(.white.opacity(0.84)).frame(width: radius * 0.85)
                    .overlay {
                        Text(mode == .wasd ? "WASD" : mode == .arrows ? "↕↔" : (left ? "L" : "R"))
                            .font(.footnote.bold()).minimumScaleFactor(0.5).lineLimit(1)
                            .foregroundStyle(.black).padding(3)
                    }.offset(offset)
            }
            .accessibilityHidden(true)
            .overlay {
                StickSurface(label: left ? "左摇杆" : "右摇杆") { x, y in
                    let factor = radius * 0.58 / max(1, hypot(x, y))
                    offset = CGSize(width: x * factor, height: -y * factor)
                    pad.move(left: left, x: x, y: y, deadZone: deadZone)
                }
            }
        }
    }
}

private struct StickSurface: UIViewRepresentable {
    let label: String
    let move: (Double, Double) -> Void

    func makeUIView(context: Context) -> Stick { Stick() }
    func updateUIView(_ view: Stick, context: Context) {
        view.isAccessibilityElement = true
        view.accessibilityLabel = label
        view.move = move
    }

    static func dismantleUIView(_ view: Stick, coordinator: ()) { view.centerStick() }

    final class Stick: UIControl {
        var move: (Double, Double) -> Void = { _, _ in }
        private var hasTouch = false

        private func update(_ touch: UITouch) {
            let point = touch.location(in: self)
            let distance = max(1, bounds.width * 0.36)
            move((point.x - bounds.midX) / distance, (bounds.midY - point.y) / distance)
        }

        override func beginTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            guard window?.isKeyWindow == true, !hasTouch else { return false }
            hasTouch = true
            update(touch)
            return true
        }

        override func continueTracking(_ touch: UITouch, with event: UIEvent?) -> Bool {
            update(touch)
            return true
        }

        override func endTracking(_ touch: UITouch?, with event: UIEvent?) { centerStick() }
        override func cancelTracking(with event: UIEvent?) { centerStick() }

        func centerStick() {
            guard hasTouch else { return }
            hasTouch = false
            move(0, 0)
        }
    }
}
