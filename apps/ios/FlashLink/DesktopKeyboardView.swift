// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

struct DesktopKeyboardView: View {
    let input: AppleInputController
    let useIME: () -> Void
    let hide: () -> Void

    @AppStorage("flashlink.mobile.pcKeyboard.x") private var x = 0.5
    @AppStorage("flashlink.mobile.pcKeyboard.y") private var y = 1.0
    @AppStorage("flashlink.mobile.pcKeyboard.width") private var width = 0.90
    @AppStorage("flashlink.mobile.pcKeyboard.opacity") private var opacity = 0.94
    @AppStorage("flashlink.mobile.overlay.haptics") private var haptics = true
    @GestureState private var translation = CGSize.zero

    var body: some View {
        GeometryReader { proxy in
            let available = proxy.size
            let w = min(available.width, max(min(520, available.width), min(1100, available.width) * width))
            let h = min(available.height, max(210, min(w * 0.34 + 46, 390)), available.height * (available.width > available.height ? 0.68 : 0.56))
            let placement = OverlayPlacement(size: CGSize(width: w, height: h),
                                             bounds: available, x: $x, y: $y)
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    Button(action: useIME) {
                        Label("文字", systemImage: "character.cursor.ibeam")
                            .font(.subheadline.weight(.medium)).frame(minWidth: 72, minHeight: 40)
                    }.accessibilityLabel("切换到系统输入法")
                    Spacer(minLength: 0)
                    Capsule().fill(.white.opacity(0.42)).frame(width: 56, height: 5)
                        .frame(maxWidth: .infinity, minHeight: 40)
                        .contentShape(Rectangle())
                        .gesture(placement.drag($translation, minimum: 1))
                        .accessibilityLabel("拖动键盘")
                    Spacer(minLength: 0)
                    Menu {
                        Picker("键盘大小", selection: $width) {
                            Text("紧凑").tag(0.70)
                            Text("标准").tag(0.90)
                            Text("全宽").tag(1.0)
                        }
                        Picker("键盘不透明度", selection: $opacity) {
                            Text("半透明").tag(0.55)
                            Text("轻透").tag(0.76)
                            Text("实色").tag(0.94)
                        }
                        Toggle("按键触感", isOn: $haptics)
                        Button("底部居中") { x = 0.5; y = 1 }
                    } label: {
                        Image(systemName: "slider.horizontal.3").frame(width: 44, height: 40)
                    }
                    .accessibilityLabel("键盘大小和透明度")
                    Button(action: hide) {
                        Image(systemName: "keyboard.chevron.compact.down").frame(width: 44, height: 40)
                    }.accessibilityLabel("收起虚拟键盘")
                }
                .foregroundStyle(.white).buttonStyle(.plain)
                DesktopKeyGrid(input: input, haptics: haptics, hide: hide)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 6).padding(.bottom, 6)
            .frame(width: w, height: h)
            .background(Color(red: 0.075, green: 0.092, blue: 0.15),
                        in: RoundedRectangle(cornerRadius: 17, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 17).stroke(.white.opacity(0.2)))
            .shadow(color: .black.opacity(0.28), radius: 12, y: 4)
            .opacity(max(0.5, min(1, opacity)))
            .position(placement.center(translation))
        }
        .padding(5)
    }
}

private struct DesktopKeyGrid: UIViewRepresentable {
    let input: AppleInputController
    let haptics: Bool
    let hide: () -> Void

    func makeUIView(context: Context) -> GridView { GridView(input: input) }

    func updateUIView(_ view: GridView, context: Context) {
        view.haptics = haptics
        view.hide = hide
    }

    static func dismantleUIView(_ view: GridView, coordinator: ()) { view.reset() }

    final class GridView: UIView {
        let keyboard: AppleDesktopKeyboard
        var hide: () -> Void = {}
        var haptics = false
        private var caps: [(control: OverlayPressControl, title: UILabel)] = []
        private let impact = UIImpactFeedbackGenerator(style: .light)
        private var previousSize = CGSize.zero

        init(input: AppleInputController) {
            keyboard = AppleDesktopKeyboard(input: input)
            super.init(frame: .zero)
            for (index, key) in AppleDesktopKey.all.enumerated() {
                let control = OverlayPressControl()
                let title = UILabel()
                title.isUserInteractionEnabled = false
                title.textAlignment = .center
                title.adjustsFontSizeToFitWidth = true
                title.minimumScaleFactor = 0.52
                title.textColor = .white
                title.layer.cornerCurve = .continuous
                title.layer.masksToBounds = true
                control.addSubview(title)
                control.accessibilityIdentifier = "pc.key.\(index)"
                control.down = { [weak self] in
                    guard let self else { return }
                    if self.haptics { self.impact.impactOccurred(intensity: 0.65) }
                    self.keyboard.press(key, touch: index)
                    self.refresh()
                }
                control.up = { [weak self] cancelled in
                    guard let self else { return }
                    self.keyboard.release(touch: index, cancelled: cancelled)
                    if key.isDock && !cancelled { self.reset(); self.hide() }
                    self.refresh()
                }
                caps.append((control, title))
                addSubview(control)
            }
            refresh()
        }

        required init?(coder: NSCoder) { nil }

        override func willMove(toWindow newWindow: UIWindow?) {
            if window != newWindow {
                reset()
                NotificationCenter.default.removeObserver(self)
                if let newWindow {
                    NotificationCenter.default.addObserver(self, selector: #selector(reset),
                        name: UIWindow.didResignKeyNotification, object: newWindow)
                }
            }
            super.willMove(toWindow: newWindow)
        }

        @objc func reset() {
            for cap in caps { cap.control.finish(cancelled: true) }
            keyboard.reset()
            refresh()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard previousSize != bounds.size else { return }
            previousSize = bounds.size
            reset()
            let unit = bounds.width / 16
            let height = bounds.height / 6
            let gap: CGFloat = unit < 30 ? 1 : 2
            var index = 0
            for (row, keys) in AppleDesktopKey.rows.enumerated() {
                var column = 0.0
                for key in keys {
                    column += key.gap
                    let cap = caps[index]
                    cap.control.frame = CGRect(x: column * unit, y: CGFloat(row) * height,
                                               width: key.width * unit, height: height)
                    cap.title.frame = cap.control.bounds.insetBy(dx: gap, dy: gap)
                    cap.title.layer.cornerRadius = min(8, height * 0.18)
                    cap.title.font = .systemFont(ofSize: min(18, max(11, height * 0.44)), weight: .medium)
                    column += key.width
                    index += 1
                }
            }
        }

        private func refresh() {
            for (index, key) in AppleDesktopKey.all.enumerated() {
                let cap = caps[index]
                let latch = keyboard.latch(key)
                let label = (keyboard.functionActive ? key.alternateLabel : nil) ??
                    (keyboard.shiftActive ? key.shifted : nil) ?? key.label
                cap.title.text = label
                cap.control.accessibilityLabel = label
                cap.control.accessibilityValue = latch == .locked ? "已锁定" : latch == .once ? "单次" : nil
                let color: UIColor
                if keyboard.isDown(key) || latch == .once {
                    color = UIColor(red: 0.24, green: 0.52, blue: 0.97, alpha: 1)
                } else if latch == .locked {
                    color = UIColor(red: 0.62, green: 0.29, blue: 0.88, alpha: 1)
                } else if key.label == "Enter" || key.isDock {
                    color = UIColor(red: 0.18, green: 0.37, blue: 0.72, alpha: 1)
                } else {
                    color = UIColor.white.withAlphaComponent(key.isModifier || key.label.count > 1 ? 0.12 : 0.23)
                }
                cap.title.backgroundColor = color
            }
        }
    }
}
