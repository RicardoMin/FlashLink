// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

extension AppleVideoSize {
    var pixels: String { "\(width) × \(height)" }
}

extension AppleVideoPreferences {
    var summary: String {
        let size = (fitDisplay ? "自动 · " : "") + profile.size.pixels
        let rate = (automaticBitrate ? "最高 " : "") + Self.mbps(profile.bitrateKbps)
        let format = codec == .h264 ? " · H.264" : ""
        return "\(size) · \(profile.fps)\u{00a0}FPS · \(rate)\u{00a0}Mbps\(format)"
    }
}

/// The same form edits next-launch defaults and a live transaction. Keep
/// incomplete decimal input local until the user applies a valid choice.
struct PictureEditor: View {
    private static let presets = [10_000, 20_000, 40_000]
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.dynamicTypeSize) private var fontSize
    @State private var display = AppleDisplayCapabilities()
    @State private var draft: AppleVideoPreferences
    @State private var custom: Bool
    @State private var amount: String
    @FocusState private var editing: Bool
    let window: AppleVideoSize
    let live: Bool
    let canApply: (AppleVideoPreferences) -> Bool
    let apply: (AppleVideoPreferences, Bool) -> Void

    init(_ choice: AppleVideoPreferences, window: AppleVideoSize,
         live: Bool = false, canApply: @escaping (AppleVideoPreferences) -> Bool = { _ in true },
         apply: @escaping (AppleVideoPreferences, Bool) -> Void) {
        self.window = window
        self.live = live
        self.canApply = canApply
        self.apply = apply
        _draft = State(initialValue: choice)
        _custom = State(initialValue: !Self.presets.contains(choice.profile.bitrateKbps))
        _amount = State(initialValue: AppleVideoPreferences.mbps(choice.profile.bitrateKbps))
    }

    private var preset: Binding<Int> {
        Binding(get: { custom ? 0 : draft.profile.bitrateKbps }, set: { value in
            custom = value == 0
            if custom {
                amount = ""
            } else if let next = draft.profile.changing(bitrateKbps: value) {
                draft.profile = next
                amount = AppleVideoPreferences.mbps(value)
                editing = false
            }
            draft.automaticBitrate = false
        })
    }

    private var resolution: Binding<AppleVideoSize?> {
        Binding(get: { draft.fitDisplay ? nil : draft.profile.size }, set: { value in
            draft.fitDisplay = value == nil
            let size = value ?? AppleVideoPreferences.fittedSize(in: window)
            if let next = draft.profile.changing(size: size) { draft.profile = next }
        })
    }

    private var result: AppleVideoPreferences? {
        guard custom else { return draft }
        guard let rate = AppleVideoPreferences.parseMbps(amount),
              let next = draft.profile.changing(bitrateKbps: rate) else { return nil }
        var value = draft
        value.profile = next
        return value
    }

    private var compact: Bool { verticalSize == .compact && fontSize <= .xLarge }

    private var sizePicker: some View {
        Picker("分辨率", selection: resolution) {
            // The landscape summary already shows the resolved pixel size.
            Text(compact ? "自动" : "自动 · " + AppleVideoPreferences.fittedSize(in: window).pixels)
                .tag(nil as AppleVideoSize?)
            ForEach(AppleVideoPreferences.sizes, id: \.self) { size in
                Text(size.pixels).tag(Optional(size))
            }
            if !AppleVideoPreferences.sizes.contains(draft.profile.size) {
                Text(draft.profile.size.pixels).tag(Optional(draft.profile.size))
            }
        }.accessibilityIdentifier("picture.size")
    }

    private var fpsPicker: some View {
        Picker("帧率", selection: Binding(get: { draft.profile.fps }, set: { fps in
            if let next = draft.profile.changing(fps: fps) { draft.profile = next }
        })) {
            ForEach([30, 45, 60, 90, 120, 144, 165, 240], id: \.self) { fps in
                Text("\(fps) FPS").tag(fps)
            }
        }.accessibilityIdentifier("picture.fps")
    }

    private var codecPicker: some View {
        Picker("视频编码", selection: $draft.codec) {
            Text("自动 · HEVC").tag(AppleVideoCodecPreference.automatic)
            Text("H.264 兼容").tag(AppleVideoCodecPreference.h264)
        }.accessibilityIdentifier("picture.codec")
    }

    private var codecNote: String {
        if draft.codec == .h264 { return "只使用 H.264。遇到 HEVC 解码问题时可选择此项。" }
        if !VideoToolboxDecoder.supportsHardwareHEVC { return "此设备未报告 HEVC 硬解能力，将使用 H.264。" }
        return "优先使用 HEVC 硬解，电脑不支持时自动使用 H.264。"
    }

    private var refreshNote: String {
        let fps = draft.profile.fps
        if display.maximumFPS == 0 { return "实际刷新率由系统根据当前屏幕和电量调节。" }
        let ceiling = display.ceiling
        if display.limit != .none && display.maximumFPS > ceiling {
            let cause = display.limit == .thermal ? "设备温度较高" : "低电量模式已开启"
            return "\(cause)，显示请求上限为 \(ceiling) Hz。串流帧率不变。"
        }
        if fps > ceiling {
            return "显示上限为 \(ceiling) Hz，串流目标仍为 \(fps) FPS。"
        }
        if ceiling == 120 {
            return fps <= 60 ? "选择 120 FPS 可在 ProMotion 屏幕上启用高刷新率。"
                : "播放时请求 120 Hz，ProMotion 会根据系统状态调节刷新率。"
        }
        if fps > 60 { return "播放时最高请求 \(ceiling) Hz，实际刷新率由系统调节。" }
        return "当前屏幕最高 \(display.maximumFPS) Hz。"
    }

    private var displayNotes: some View {
        VStack(alignment: .leading, spacing: 5) {
            Label(refreshNote, systemImage: "speedometer")
            Label(codecNote, systemImage: "film")
            if live { Text("更改编码将在下次连接时生效。") }
        }.font(.footnote).foregroundStyle(.secondary)
    }

    private var presetChooser: some View {
        Picker("画质", selection: preset) {
            Text("流畅").tag(10_000)
            Text("高清").tag(20_000)
            Text("超清").tag(40_000)
            Text("自定义").tag(0)
        }.pickerStyle(.segmented)
            .onChange(of: custom) { editing = $0 }
    }

    private var rateField: some View {
        HStack {
            Text("目标码率")
            Spacer()
            TextField("0.5–150", text: Binding(get: { amount }, set: {
                amount = $0
                draft.automaticBitrate = false
            }))
            .multilineTextAlignment(.trailing).keyboardType(.decimalPad)
            .focused($editing).frame(maxWidth: 112)
            .accessibilityLabel("自定义码率").accessibilityIdentifier("picture.mbps")
            .disabled(!custom)
            if editing && !amount.isEmpty {
                Button {
                    amount = ""
                    draft.automaticBitrate = false
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("清空")
            }
            Text("Mbps").foregroundStyle(.secondary)
            if editing {
                Button("完成") { editing = false }.buttonStyle(.borderless)
            }
        }
    }

    private var automatic: some View {
        Toggle("自动调节码率", isOn: $draft.automaticBitrate)
            .accessibilityIdentifier("picture.adaptive")
    }

    @ViewBuilder
    private var summary: some View {
        if let result {
            Text(result.summary).font(.subheadline.monospacedDigit())
            if live && !canApply(result) {
                Text("当前连接无法立即应用全部选项，可以保存到下次连接。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else {
            Text("请输入 0.5 到 150 之间的数值，最多三位小数。")
                .font(.footnote).foregroundStyle(amount.isEmpty ? Color.secondary : Color.red)
        }
    }

    private var explanation: some View {
        Text("开启后将所选码率作为上限，拥堵时降低，稳定后逐步恢复。手动修改码率会关闭自动调节。")
    }

    private var form: some View {
        Form {
            Section {
                sizePicker
                fpsPicker
                codecPicker
            } footer: {
                displayNotes
            }
            Section {
                presetChooser
                rateField
                automatic
            } header: {
                Text("画质与带宽")
            } footer: {
                explanation
            }
            Section("所选画面") { summary }
        }
    }

    // In a landscape phone sheet keep the preset and its adaptive switch
    // within the same screen. Use the regular form at larger text sizes.
    private var landscape: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 24) {
                    LabeledContent("分辨率") {
                        sizePicker.labelsHidden().lineLimit(1).minimumScaleFactor(0.8)
                    }
                    Divider().frame(height: 22)
                    LabeledContent("帧率") { fpsPicker.labelsHidden() }
                }
                .pickerStyle(.menu)
                .frame(minHeight: 40)
                HStack(spacing: 24) {
                    LabeledContent("视频编码") { codecPicker.labelsHidden() }
                        .pickerStyle(.menu)
                    Divider().frame(height: 22)
                    presetChooser.frame(maxWidth: .infinity)
                }.frame(minHeight: 42)
                HStack(spacing: 24) {
                    rateField.frame(maxWidth: .infinity)
                    Divider().frame(height: 22)
                    automatic.frame(maxWidth: .infinity)
                }.frame(minHeight: 42)
                Divider()
                summary
                displayNotes
                explanation.font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if compact { landscape }
                else { form }
            }
            .background { AppleStreamDisplayMonitor { display = $0 } }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("画面设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(live && result.map(canApply) == false ? "下次连接生效" : "应用") {
                        guard let result else { return }
                        apply(result, live && !canApply(result))
                        dismiss()
                    }
                    .disabled(result == nil).accessibilityIdentifier("picture.apply")
                }
            }
        }
    }
}

#if DEBUG
struct PictureEditorPreviews: PreviewProvider {
    static var previews: some View {
        PictureEditor(.init(stored: nil, legacy: nil),
                      window: .init(width: 2048, height: 1536)) { _, _ in }
    }
}
#endif
