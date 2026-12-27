// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

@MainActor
struct LiveQualityPanel: View {
    @ObservedObject var video: AppleLANVideoControls
    let playback: AppleLANPlayback
    let privateScreen: Bool
    let external: AppleVideoSize?
    let window: AppleVideoSize

    @State private var editing = false
    @State private var selectedMode: AppleVideoSize?
    @State private var confirmMatch = false
    @State private var pendingMode: AppleVideoSize?

    private func status(_ kind: AppleVideoSetting, _ value: String?) -> String {
        if let value { return value }
        if video.unsupported.contains(kind) { return "不支持" }
        return video.checking ? "读取中" : "未确认"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            LabeledContent("串流分辨率", value: status(.resolution, video.resolution?.pixels))
            LabeledContent("目标帧率", value: status(.frameRate, video.values[.frameRate].map { "\($0) FPS" }))
            LabeledContent("主机目标码率", value: status(.bitrate, video.values[.bitrate].map {
                AppleVideoPreferences.mbps(Int($0)) + " Mbps"
            }))
            if video.automaticBitrate {
                if video.unsupported.contains(.bitrate) {
                    Text("主机不支持实时调节，本次保持固定码率。").font(.footnote)
                } else {
                    let rate = AppleVideoPreferences.mbps(video.ceilingKbps)
                    Label("自动调节 · 上限 \(rate) Mbps", systemImage: "waveform.path.ecg")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            if let sample = video.window {
                let rate = AppleVideoPreferences.mbps(sample.videoKbps)
                LabeledContent("实际接收 / 上屏", value: "\(rate) Mbps · \(sample.renderedFPS) FPS")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if let timeline = playback.player.currentTimeline {
                LabeledContent("视频解码", value: timeline.decoderSummary)
            }
            if let timing = playback.displayTiming {
                LabeledContent("请求刷新率", value: "\(timing.preferredFPS) Hz")
            }
            if let pending = video.deferred {
                let change = pending.codec != video.preferred.codec && pending.codec == .automatic
                LabeledContent("下次连接", value: change ? pending.summary + " · 自动编码" : pending.summary)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button {
                video.setEditorVisible(true)
                editing = true
            } label: {
                Label("调整画面", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .disabled(video.checking || video.isBusy)
            .accessibilityIdentifier("live.picture")
            .sheet(isPresented: $editing, onDismiss: { video.setEditorVisible(false) }) {
                PictureEditor(video.deferred ?? video.preferred, window: window,
                              live: true, canApply: video.canApply) { next, deferred in
                    if deferred { video.saveForNextConnection(next) }
                    else { video.apply(next) }
                }
            }
            if let progress = video.progress {
                HStack { ProgressView().controlSize(.small); Text(progress) }.font(.footnote)
            } else if let notice = video.notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            } else if !video.checking, let resolution = video.resolution, resolution != video.presented {
                Text("正在确认实际画面尺寸，请稍后刷新。").font(.footnote).foregroundStyle(.secondary)
            }
            if window.width > 0, window.height > 0 {
                Divider()
                fitButton("适配当前窗口", pixels: window, identifier: "live.fitWindow")
                if let external {
                    fitButton("适配外接显示器", pixels: external, identifier: "live.fitExternal")
                }
                Text("仅调整本次串流分辨率，保留画质偏好和电脑桌面设置。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if privateScreen {
                Divider()
                virtualOptions
            }
        }
        .font(.subheadline.monospacedDigit())
        .padding(.vertical, 12)
    }

    private func fitButton(_ title: String, pixels: AppleVideoSize, identifier: String) -> some View {
        let target = AppleVideoPreferences.fittedSize(in: pixels)
        let matched = target == video.resolution && target == video.presented
        return Button {
            video.fitStream(to: pixels)
        } label: {
            HStack {
                Label(title, systemImage: matched ? "checkmark" : "arrow.up.left.and.arrow.down.right")
                Spacer()
                Text(target.pixels).monospacedDigit()
            }
            .frame(minHeight: 32)
        }
        .buttonStyle(.bordered)
        .disabled(matched || !video.canSet(.resolution))
        .accessibilityIdentifier(identifier)
    }

    @ViewBuilder
    private func choice(_ label: String, selected: Bool) -> some View {
        if selected { Label(label, systemImage: "checkmark") } else { Text(label) }
    }

    @ViewBuilder
    private var virtualOptions: some View {
        let desktop = video.virtualDesktop
        HStack {
            Label("防窥虚拟屏", systemImage: "display").font(.headline)
            Spacer()
            if video.loadingDesktop {
                ProgressView().controlSize(.small)
            } else if let desktop {
                Text(desktop.size.pixels).font(.subheadline).foregroundStyle(.secondary)
            }
        }
        if let desktop, !desktop.modes.isEmpty {
            let best = AppleVideoSize.bestFit(in: window, modes: desktop.modes)
            let selected = selectedMode.flatMap { desktop.modes.contains($0) ? $0 : nil } ?? best
            Menu {
                ForEach(desktop.modes, id: \.self) { size in
                    Button { selectedMode = size } label: {
                        choice(size.pixels + (best == size ? " · 适合窗口" : ""), selected: selected == size)
                    }
                }
            } label: {
                HStack {
                    Text("同步尺寸").foregroundStyle(.primary)
                    Spacer()
                    Text(selected?.pixels ?? "选择尺寸")
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                }
                .font(.subheadline)
                .frame(minHeight: 44)
            }
            .disabled(video.checking || video.isBusy)
            let matched = selected != nil && selected == video.matchedVirtualSize
            Button {
                pendingMode = selected
                confirmMatch = true
            } label: {
                Text(matched ? "串流与虚拟屏已匹配" : "同步串流与虚拟屏")
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.bordered)
            .disabled(matched || video.checking || video.isBusy || selected == nil ||
                      video.resolution == nil || video.presented != video.resolution)
            .confirmationDialog("同步串流与虚拟屏？", isPresented: $confirmMatch, titleVisibility: .visible) {
                if let pendingMode {
                    Button("同步到 \(pendingMode.pixels)") { video.matchVirtual(pendingMode) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("先确认串流画面，再调整 Windows 防窥虚拟屏。仅限一人观看时使用。")
            }
            Text(best != nil && best == selected
                 ? "已按当前窗口推荐尺寸。同步会调整 Windows 防窥虚拟屏。"
                 : "仅显示电脑支持的尺寸。同步会调整 Windows 防窥虚拟屏。")
                .font(.footnote).foregroundStyle(.secondary)
        } else if !video.loadingDesktop {
            Text("电脑未提供可同步的尺寸，请刷新或更新 Windows 端。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}
