// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

extension AppleLANDesktopControls.Privacy {
    func label(connected: Bool) -> String {
        switch self {
        case .checking: return "确认中"
        case .preparing: return "切换中"
        case .off: return connected ? "已关闭" : "待确认"
        case .on: return connected ? "已开启" : "待确认"
        case .legacy: return "不支持"
        case .unavailable: return "暂不可用"
        }
    }
}

/// Render only host-confirmed values. A delayed confirmation dialog must never
/// reverse its meaning when another viewer changes privacy in the meantime.
struct DesktopControlsPanel: View {
    let privacy: AppleLANDesktopControls.Privacy
    let connected: Bool
    let canToggle: Bool
    let warning: String?
    let displays: AppleLANDesktopControls.Displays
    let switching: String?
    let notice: String?
    let changePrivacy: (Bool) -> Void
    let acknowledge: () -> Void
    let select: (String) -> Void
    @State private var confirmDisable = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("防窥模式", systemImage: privacy == .on && connected ? "eye.slash" : "eye")
                    .font(.headline)
                Spacer()
                if privacy == .checking || privacy == .preparing {
                    ProgressView().controlSize(.small)
                }
                Text(privacy.label(connected: connected))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            if let warning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                if privacy == .off && connected {
                    Button("知道了", action: acknowledge).frame(minHeight: 44)
                }
            }
            Text(privacyDetail)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if privacy == .on || privacy == .off {
                Button {
                    if privacy == .on { confirmDisable = true } else { changePrivacy(true) }
                } label: {
                    Text(privacy == .on ? "关闭防窥" : "开启防窥")
                        .frame(maxWidth: .infinity, minHeight: 30)
                }
                .buttonStyle(.bordered)
                .disabled(!canToggle)
                .confirmationDialog("关闭防窥模式？", isPresented: $confirmDisable, titleVisibility: .visible) {
                    Button("关闭防窥", role: .destructive) { changePrivacy(false) }
                    Button("取消", role: .cancel) {}
                } message: {
                    Text("电脑将恢复实体屏，旁人可能看到当前桌面。")
                }
            }
            Divider()
            Text("显示器").font(.headline)
            displayOptions
            if let notice {
                Text(notice).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 10)
    }

    private var privacyDetail: String {
        switch privacy {
        case .off: return connected ? "开启后使用虚拟显示器，电脑实体屏将停止显示桌面。" : "正在确认电脑连接，请稍候。"
        case .on: return connected ? "正在使用虚拟显示器。关闭防窥会恢复电脑实体屏。" : "正在确认电脑连接，请稍候。"
        case .preparing: return "请等待电脑确认，画面可能短暂中断。"
        case .unavailable(let reason): return reason
        case .legacy: return "请更新 Windows 端以使用防窥模式。"
        case .checking: return "正在读取电脑的防窥状态。"
        }
    }

    @ViewBuilder
    private var displayOptions: some View {
        switch displays {
        case .idle, .loading:
            ProgressView("正在读取显示器").frame(maxWidth: .infinity)
        case .ready(let current, let items):
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    if index != 0 { Divider() }
                    Button { select(item.id) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "display").foregroundStyle(.secondary)
                            Text("\(index + 1) · \(item.name)").multilineTextAlignment(.leading)
                            Spacer()
                            if item.id == switching {
                                ProgressView().accessibilityLabel("切换中")
                            } else if item.id == current {
                                Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                                    .accessibilityLabel("当前显示器")
                            }
                        }
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(switching != nil || item.id == current)
                }
            }
        case .privateDisplay:
            Text("防窥期间无法切换实体显示器。").font(.subheadline).foregroundStyle(.secondary)
        case .legacy:
            Text("请更新 Windows 端以切换显示器。").font(.subheadline).foregroundStyle(.secondary)
        case .unavailable:
            Text("暂时无法读取显示器，请刷新重试。").font(.subheadline).foregroundStyle(.secondary)
        }
    }
}

#if DEBUG
struct DesktopPanelPreviews: PreviewProvider {
    static var previews: some View {
        Group {
            DesktopControlsPanel(
                privacy: .off, connected: true, canToggle: true, warning: nil,
                displays: .ready(current: "A", items: [
                    AppleLANDisplay(id: "A", name: "DELL U2723QE"),
                    AppleLANDisplay(id: "B", name: "LG UltraFine")
                ]), switching: nil, notice: nil, changePrivacy: { _ in }, acknowledge: {}, select: { _ in }
            )
            .previewDisplayName("双显示器")
            DesktopControlsPanel(
                privacy: .on, connected: true, canToggle: true, warning: nil,
                displays: .privateDisplay, switching: nil, notice: nil, changePrivacy: { _ in },
                acknowledge: {}, select: { _ in }
            )
            .preferredColorScheme(.dark)
            .previewDisplayName("防窥已开启")
        }
        .frame(width: 330)
        .padding(18)
        .previewLayout(.sizeThatFits)
    }
}
#endif
