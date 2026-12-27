// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

struct ShortcutRecorder: View {
    enum Source { case local, computer }
    let source: Source
    @ObservedObject var capture: AppleShortcutCapture
    let finish: (AppleShortcut?) -> Void
    @AppStorage("flashlink.mobile.swapCommandControl") private var swap = false
    @State private var local: AppleShortcut?
    @State private var unsupported = false

    private var preview: AppleShortcut? { source == .local ? local : capture.preview }

    var body: some View {
        VStack(spacing: 18) {
            Label(source == .local ? "本机键盘录制" : "电脑键盘录制", systemImage: "record.circle")
                .font(.headline)
            if source == .local {
                Text(unsupported ? "暂不支持这个按键，请重新录制。" :
                     "请在连接到本机的实体键盘上按下一个组合键。系统保留的快捷键可能无法录制。")
                if local == nil && !unsupported {
                    ShortcutKeyReader(swap: swap) { key in
                        unsupported = key == nil
                        local = key
                    }.frame(width: 1, height: 1).accessibilityHidden(true)
                }
            } else if let message = capture.message {
                Text(message)
            }
            if let preview {
                Text(preview.label).font(.title2.monospaced().bold())
                    .padding().frame(maxWidth: .infinity)
                    .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
                Button("使用此组合键") { finish(preview) }
                    .buttonStyle(.borderedProminent)
            } else if source == .computer && capture.recording {
                ProgressView()
            }
            if unsupported || (source == .computer && !capture.recording) {
                Button("重新录制") {
                    unsupported = false
                    if source == .computer { capture.start() }
                }.buttonStyle(.bordered)
            }
            Button("取消录制") { finish(nil) }.frame(minHeight: 44)
            Text("只录制一个组合键。确认后可在编辑器中修改、固定并保存。")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.center)
        .padding(.vertical, 12)
    }
}

/// Only the active recording sheet can become the responder. Use hardware
/// key positions and modifier flags. This view never reads characters or
/// installs global event monitors, and never forwards a press into gameplay.
private struct ShortcutKeyReader: UIViewRepresentable {
    let swap: Bool
    let complete: (AppleShortcut?) -> Void

    func makeUIView(context: Context) -> Reader { Reader() }
    func updateUIView(_ reader: Reader, context: Context) {
        reader.swap = swap
        reader.complete = complete
        reader.focus()
    }

    static func dismantleUIView(_ reader: Reader, coordinator: ()) {
        reader.complete = nil
        reader.resignFirstResponder()
    }

    final class Reader: UIView {
        var swap = false
        var complete: ((AppleShortcut?) -> Void)?
        private var held = Set<ObjectIdentifier>()
        private var modifiers: RemoteKeyModifiers = []
        private var done = false

        override var canBecomeFirstResponder: Bool { !done && complete != nil }

        func focus() {
            if window != nil, !isFirstResponder, canBecomeFirstResponder { becomeFirstResponder() }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            focus()
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard !done, isFirstResponder else { return }
            var primary: [Int] = []
            for press in presses {
                guard let key = press.key else { continue }
                let usage = Int(key.keyCode.rawValue)
                let flags = key.modifierFlags
                if flags.contains(.shift) { modifiers.insert(.shift) }
                if flags.contains(.control) { modifiers.insert(.ctrl) }
                if flags.contains(.alternate) { modifiers.insert(.alt) }
                if flags.contains(.command) { modifiers.insert(.meta) }
                switch usage {
                case 0xE0, 0xE4: modifiers.insert(.ctrl)
                case 0xE1, 0xE5: modifiers.insert(.shift)
                case 0xE2, 0xE6: modifiers.insert(.alt)
                case 0xE3, 0xE7: modifiers.insert(.meta)
                default:
                    primary.append(usage)
                    continue
                }
                held.insert(ObjectIdentifier(press))
            }
            if let usage = primary.first {
                done = true
                complete?(primary.count == 1 ? AppleShortcut.recorded(
                    usage: usage, modifiers: modifiers, swapCommandAndControl: swap
                ) : nil)
            }
        }

        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard !done, !held.isEmpty else { return }
            held.subtract(presses.map(ObjectIdentifier.init))
            if held.isEmpty, !modifiers.isEmpty {
                done = true
                complete?(AppleShortcut.recorded(usage: nil, modifiers: modifiers, swapCommandAndControl: swap))
            }
        }

        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            held.removeAll()
            modifiers = []
        }
    }
}
