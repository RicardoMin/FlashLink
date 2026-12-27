// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

@MainActor
final class StreamShortcuts: ObservableObject {
    private static let storage = "flashlink.mobile.pinnedKeys"
    let controller: AppleShortcutController
    @Published var entries: [AppleShortcut] {
        didSet {
            if let data = try? JSONEncoder().encode(entries) {
                UserDefaults.standard.set(data, forKey: Self.storage)
            }
        }
    }

    init(input: AppleInputController) {
        controller = AppleShortcutController(input: input)
        entries = AppleShortcut.load(UserDefaults.standard.data(forKey: Self.storage) ?? Data())
    }

    var pinnedCount: Int { entries.filter(\.pinned).count }

    func togglePin(_ item: AppleShortcut) {
        guard let index = entries.firstIndex(where: { $0.id == item.id }),
              item.pinned || pinnedCount < AppleShortcut.maximumPinned else { return }
        var next = item
        next.pinned.toggle()
        if next.pinned {
            for slot in 0..<AppleShortcut.maximumPinned {
                guard let candidate = AppleShortcut(vk: item.vk, modifiers: item.modifiers, slot: slot) else { return }
                if !entries.contains(where: {
                    $0.pinned && abs($0.x - candidate.x) < 0.1 && abs($0.y - candidate.y) < 0.1
                }) {
                    next.x = candidate.x
                    next.y = candidate.y
                    break
                }
            }
        }
        entries[index] = next
    }
}

struct ShortcutPanel: View {
    @ObservedObject var shortcuts: StreamShortcuts
    let capture: AppleShortcutCapture
    let arrange: () -> Void
    let close: () -> Void
    @State private var adding = false
    @State private var failed = false

    var body: some View {
        VStack(spacing: 8) {
            HStack {
                Button { adding = true } label: {
                    Label("添加组合键", systemImage: "plus")
                }
                .disabled(shortcuts.entries.count >= AppleShortcut.maximumCount)
                Spacer()
                Button("调整位置", action: arrange).disabled(shortcuts.pinnedCount == 0)
            }.frame(minHeight: 44)
            Text("轻点发送一次。固定后可在桌面长按，也可以同时按多个键。")
                .font(.footnote).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            if failed {
                Text("按键正由其他输入设备使用，或连接已暂停。")
                    .font(.footnote).foregroundStyle(.orange)
            }
            ForEach(shortcuts.entries) { item in
                HStack(spacing: 6) {
                    Button {
                        if shortcuts.controller.press(item) {
                            shortcuts.controller.release(item)
                            close()
                        } else { failed = true }
                    } label: {
                        Text(item.label).font(.body.monospaced().weight(.medium))
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button { shortcuts.togglePin(item) } label: {
                        Image(systemName: item.pinned ? "pin.fill" : "pin")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(item.pinned ? "取消固定 \(item.label)" : "固定 \(item.label)")
                    .disabled(!item.pinned && shortcuts.pinnedCount >= AppleShortcut.maximumPinned)
                    Button(role: .destructive) {
                        shortcuts.entries.removeAll { $0.id == item.id }
                    } label: {
                        Image(systemName: "trash").frame(width: 44, height: 44)
                    }.accessibilityLabel("删除 \(item.label)")
                }
                Divider()
            }
            Text("已保存 \(shortcuts.entries.count)/24 · 已固定 \(shortcuts.pinnedCount)/12")
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        .padding(.bottom, 12)
        .sheet(isPresented: $adding) { ShortcutEditor(shortcuts: shortcuts, capture: capture) }
    }
}

private struct ShortcutEditor: View {
    @ObservedObject var shortcuts: StreamShortcuts
    @ObservedObject var capture: AppleShortcutCapture
    @Environment(\.scenePhase) private var scenePhase
    @State private var source: ShortcutRecorder.Source?
    @Environment(\.dismiss) private var dismiss
    @State private var flags: RemoteKeyModifiers = []
    @State private var vk: UInt16 = 0x1B
    @State private var pin = false

    private static let keys: [UInt16] = {
        var result: [UInt16] = []
        for key in AppleDesktopKey.all {
            for code in [key.vk, key.alternateVK].compactMap({ $0 }) where code != 0 && !result.contains(code) {
                result.append(code)
            }
        }
        return result
    }()

    private var choice: AppleShortcut? {
        AppleShortcut(vk: vk, modifiers: flags, pinned: pin, slot: shortcuts.pinnedCount)
    }

    private var duplicate: Bool {
        shortcuts.entries.contains { $0.vk == vk && $0.modifiers == flags }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    if let source {
                        ShortcutRecorder(source: source, capture: capture) { result in
                            if let result {
                                vk = result.vk
                                flags = result.modifiers
                            }
                            stopRecording()
                        }
                    } else {
                        Text(choice?.label ?? "请选择不同的主键")
                            .font(.title3.monospaced().bold())
                            .foregroundStyle(choice == nil ? Color.orange : Color.primary)
                        recordButtons
                        manualControls
                    }
                }
                .padding(18)
                .buttonStyle(.plain)
            }
            .navigationTitle("添加组合键").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        guard source == nil, let choice, !duplicate else { return }
                        shortcuts.entries.append(choice)
                        dismiss()
                    }.disabled(source != nil || choice == nil || duplicate)
                }
            }
        }
        .onDisappear(perform: stopRecording)
        .onChange(of: scenePhase) { if $0 != .active { stopRecording() } }
    }

    private func stopRecording() {
        source = nil
        capture.stop()
    }

    private var recordButtons: some View {
        VStack(spacing: 8) {
            Text("录制快捷键").font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 10) {
                Button { source = .local } label: {
                    Label("本机键盘", systemImage: "keyboard")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .accessibilityIdentifier("shortcut.local")
                Button {
                    source = .computer
                    capture.start()
                } label: {
                    Label("电脑键盘", systemImage: "desktopcomputer")
                        .frame(maxWidth: .infinity, minHeight: 40)
                }
                .accessibilityIdentifier("shortcut.computer")
            }
            .buttonStyle(.bordered)
            Divider()
        }
    }

    @ViewBuilder private var manualControls: some View {
        HStack {
            ForEach(AppleShortcut.modifierKeys, id: \.1) { modifier, _, name in
                Button {
                    if flags.contains(modifier) { flags.remove(modifier) }
                    else { flags.insert(modifier) }
                } label: {
                    Text(name).frame(maxWidth: .infinity, minHeight: 44)
                        .background(flags.contains(modifier) ? Color.accentColor : Color.secondary.opacity(0.14),
                                    in: RoundedRectangle(cornerRadius: 10))
                        .foregroundStyle(flags.contains(modifier) ? Color.white : Color.primary)
                }
            }
        }
        Toggle("固定在串流画面上", isOn: $pin)
            .disabled(shortcuts.pinnedCount >= AppleShortcut.maximumPinned)
        if duplicate { Text("此组合键已保存。").font(.footnote).foregroundStyle(.secondary) }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 54), spacing: 6)], spacing: 6) {
            ForEach(Self.keys, id: \.self) { code in
                Button {
                    vk = code
                } label: {
                    Text(AppleDesktopKey.label(for: code) ?? "")
                        .font(.subheadline.weight(.medium)).minimumScaleFactor(0.65).lineLimit(1)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .background(vk == code ? Color.accentColor : Color.secondary.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 9))
                        .foregroundStyle(vk == code ? Color.white : Color.primary)
                }
            }
        }
    }
}

struct PinnedShortcuts: View {
    @ObservedObject var shortcuts: StreamShortcuts
    let arranging: Bool
    var body: some View {
        GeometryReader { proxy in
            ForEach($shortcuts.entries) { $item in
                if item.pinned {
                    PinnedKey(item: $item, bounds: proxy.size, controller: shortcuts.controller,
                              arranging: arranging)
                }
            }
        }
        .padding(5)
        .onDisappear { shortcuts.controller.reset() }
    }
}

private struct PinnedKey: View {
    @Binding var item: AppleShortcut
    let bounds: CGSize
    let controller: AppleShortcutController
    let arranging: Bool
    @GestureState private var delta = CGSize.zero
    @State private var held = false
    @AppStorage("flashlink.mobile.overlay.haptics") private var haptics = true

    var body: some View {
        let size = CGSize(width: min(158, max(52, 20 + item.label.count * 8)), height: 46)
        let placement = OverlayPlacement(size: size, bounds: bounds, x: $item.x, y: $item.y)
        let face = Text(item.label).font(.subheadline.monospaced().bold())
            .lineLimit(1).minimumScaleFactor(0.66).foregroundStyle(.white)
            .frame(width: size.width, height: size.height)
            .background(held || arranging ? Color.flashAction : Color.black.opacity(0.58), in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.5)))
        Group {
            if arranging {
                face.gesture(placement.drag($delta, minimum: 1))
            } else {
                face.accessibilityHidden(true).overlay {
                    PressSurface(label: item.label) {
                        held = controller.press(item)
                        if haptics && held { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
                    } up: {
                        held = false
                        controller.release(item)
                    }
                }
            }
        }
        .position(placement.center(delta))
    }
}
