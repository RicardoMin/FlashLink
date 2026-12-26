// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

extension AppleVideoSize {
    var pixels: String { "\(width) × \(height)" }
}

struct LiveQualityPanel: View {
    let values: [AppleVideoSetting: UInt32]
    let unsupported: Set<AppleVideoSetting>
    let resolution: AppleVideoSize?
    let presented: AppleVideoSize?
    let checking: Bool
    let progress: String?
    let notice: String?
    let privateScreen: Bool
    let loadingDesktop: Bool
    let desktop: AppleLANDesktop?
    let matchedVirtualSize: AppleVideoSize?
    let window: AppleVideoSize
    let setResolution: (AppleVideoSize) -> Void
    let setFrameRate: (UInt32) -> Void
    let setBitrate: (UInt32) -> Void
    let matchVirtual: (AppleVideoSize) -> Void

    @State private var selectedMode: AppleVideoSize?
    @State private var confirmMatch = false
    @State private var pendingMode: AppleVideoSize?

    private let sizes = [
        AppleVideoSize(width: 1280, height: 720), AppleVideoSize(width: 1920, height: 1080),
        AppleVideoSize(width: 2560, height: 1440), AppleVideoSize(width: 1920, height: 1200),
        AppleVideoSize(width: 1600, height: 1200), AppleVideoSize(width: 2048, height: 1536)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("仅本次连接生效，重连后使用设备页偏好。")
                .font(.footnote).foregroundStyle(.secondary)
            VStack(spacing: 0) {
                setting(.resolution, title: "串流分辨率", image: "rectangle.expand.vertical",
                        value: resolution?.pixels) {
                    ForEach(sizes, id: \.self) { size in
                        Button { setResolution(size) } label: {
                            choice(size.pixels, selected: resolution == size)
                        }
                    }
                }
                Divider()
                setting(.frameRate, title: "目标帧率", image: "speedometer",
                        value: values[.frameRate].map { "\($0) fps" }) {
                    ForEach([30, 60, 90, 120] as [UInt32], id: \.self) { fps in
                        Button { setFrameRate(fps) } label: {
                            choice("\(fps) fps", selected: values[.frameRate] == fps)
                        }
                    }
                }
                Divider()
                setting(.bitrate, title: "目标码率", image: "waveform",
                        value: values[.bitrate].map(bandwidth)) {
                    ForEach([3, 5, 8, 10, 15, 20, 30, 40, 50, 80] as [UInt32], id: \.self) { mbps in
                        Button { setBitrate(mbps * 1000) } label: {
                            choice("\(mbps) Mbps", selected: values[.bitrate] == mbps * 1000)
                        }
                    }
                }
            }
            .disabled(checking || progress != nil)
            if let progress {
                HStack { ProgressView().controlSize(.small); Text(progress) }.font(.footnote)
            } else if !checking, let resolution, resolution != presented {
                Text("正在确认实际画面尺寸，请稍后刷新。").font(.footnote).foregroundStyle(.secondary)
            } else if let notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
            if privateScreen {
                Divider()
                virtualOptions
            }
        }
        .padding(.vertical, 10)
    }

    private func bandwidth(_ kbps: UInt32) -> String {
        if kbps.isMultiple(of: 1000) { return "\(kbps / 1000) Mbps" }
        return "\(kbps) kbps"
    }

    @ViewBuilder
    private func choice(_ label: String, selected: Bool) -> some View {
        if selected { Label(label, systemImage: "checkmark") } else { Text(label) }
    }

    private func setting<Options: View>(
        _ kind: AppleVideoSetting, title: String, image: String, value: String?,
        @ViewBuilder options: () -> Options
    ) -> some View {
        Menu(content: options) {
            HStack {
                Label(title, systemImage: image).foregroundStyle(.primary)
                Spacer()
                if let value {
                    Text(value).monospacedDigit()
                    Image(systemName: "chevron.up.chevron.down").font(.caption)
                } else {
                    Text(checking ? "读取中" : (unsupported.contains(kind) ? "不支持" : "未确认"))
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .disabled(value == nil || (kind == .resolution && resolution != presented))
    }

    @ViewBuilder
    private var virtualOptions: some View {
        HStack {
            Label("防窥虚拟屏", systemImage: "display").font(.headline)
            Spacer()
            if loadingDesktop {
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
            .disabled(checking || progress != nil)
            let matched = selected != nil && selected == matchedVirtualSize
            Button {
                pendingMode = selected
                confirmMatch = true
            } label: {
                Text(matched ? "串流与虚拟屏已匹配" : "同步串流与虚拟屏")
                    .frame(maxWidth: .infinity, minHeight: 30)
            }
            .buttonStyle(.bordered)
            .disabled(matched || checking || progress != nil || selected == nil ||
                      resolution == nil || presented != resolution)
            .confirmationDialog("同步串流与虚拟屏？", isPresented: $confirmMatch, titleVisibility: .visible) {
                if let pendingMode {
                    Button("同步到 \(pendingMode.pixels)") { matchVirtual(pendingMode) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("先确认串流画面，再调整 Windows 防窥虚拟屏。仅限一人观看时使用。")
            }
            Text(best != nil && best == selected
                 ? "已按当前窗口推荐尺寸。同步会调整 Windows 防窥虚拟屏。"
                 : "仅显示电脑支持的尺寸。同步会调整 Windows 防窥虚拟屏。")
                .font(.footnote).foregroundStyle(.secondary)
        } else if !loadingDesktop {
            Text("电脑未提供可同步的尺寸，请刷新或更新 Windows 端。")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }
}

#if DEBUG
struct LiveQualityPreviews: PreviewProvider {
    static var previews: some View {
        let hd = AppleVideoSize(width: 1920, height: 1080)
        let tablet = AppleVideoSize(width: 2048, height: 1536)
        LiveQualityPanel(
            values: [.bitrate: 15000, .frameRate: 60], unsupported: [], resolution: hd, presented: hd,
            checking: false, progress: nil, notice: nil, privateScreen: true, loadingDesktop: false,
            desktop: AppleLANDesktop(size: hd, isVirtual: true, modes: [hd, tablet]),
            matchedVirtualSize: hd, window: tablet,
            setResolution: { _ in }, setFrameRate: { _ in }, setBitrate: { _ in }, matchVirtual: { _ in }
        )
        .frame(width: 330)
        .padding(18)
        .previewLayout(.sizeThatFits)
        .previewDisplayName("iPad · 串流画质")
    }
}
#endif
