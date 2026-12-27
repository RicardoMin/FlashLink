// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI
import UIKit

/// The playback coordinator owns the retry clock, including the wait for a new frame.
struct StreamRecoveryView: View {
    let stage: AppleLANRecoveryProgress.Stage
    let attempt: Int
    let remainingSeconds: Int
    var switchingToRelay = false
    let stop: () -> Void

    @AccessibilityFocusState(for: .voiceOver) private var titleFocused: Bool

    var body: some View {
        VStack(spacing: 20) {
            // Keep Exit reachable even in a short window with large accessibility text.
            ViewThatFits(in: .vertical) {
                summary
                ScrollView { summary }
            }
            Button(action: stop) {
                Text("退出串流").font(.headline)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .keyboardShortcut(.cancelAction)
            .accessibilityHint("停止重连并返回设备页")
        }
        .multilineTextAlignment(.center)
        .padding(20)
        .frame(maxWidth: 360)
        .background(Color(uiColor: .secondarySystemGroupedBackground),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { stop() }
        .onAppear { titleFocused = true }
    }

    private var summary: some View {
        VStack(spacing: 12) {
            HStack(spacing: 8) {
                Image("FlashLinkMark").resizable().scaledToFit()
                    .frame(width: 28, height: 28).accessibilityHidden(true)
                Text(switchingToRelay ? "直连丢帧，切换个人中继" : "串流中断").font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($titleFocused)
            }
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text(stageTitle).font(.body)
            }
            // A separate element lets VoiceOver users check the remaining budget
            // on demand without refocusing the heading on each tick.
            Text("重连时限还剩 \(max(0, remainingSeconds)) 秒")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var stageTitle: String {
        switch stage {
        case .waitingForNetwork: return "等待网络恢复，联网后自动重试"
        case .waiting: return "等待第 \(attempt) 次重连"
        case .preparing: return "正在重新连接（第 \(attempt) 次）"
        case .waitingForFrame: return "第 \(attempt) 次重连，等待桌面画面"
        case .noRetryScheduled: return "剩余时间不足以再次重试"
        }
    }
}

#if DEBUG
struct StreamRecoveryPreviews: PreviewProvider {
    static var previews: some View {
        Group {
            StreamRecoveryView(stage: .waiting, attempt: 2, remainingSeconds: 12, stop: {})
                .previewLayout(.fixed(width: 320, height: 568))
                .previewDisplayName("窄屏 · 等待重试")
            StreamRecoveryView(stage: .waitingForNetwork, attempt: 1, remainingSeconds: 49, stop: {})
                .previewLayout(.fixed(width: 375, height: 667))
                .previewDisplayName("离线 · 等待网络恢复")
            StreamRecoveryView(stage: .preparing, attempt: 1, remainingSeconds: 14, stop: {})
                .preferredColorScheme(.dark)
                .previewLayout(.fixed(width: 844, height: 390))
                .previewDisplayName("横屏 · 正在重连")
            StreamRecoveryView(stage: .waitingForFrame, attempt: 3, remainingSeconds: 4, stop: {})
                .dynamicTypeSize(.accessibility3)
                .previewLayout(.fixed(width: 480, height: 300))
                .previewDisplayName("大字体 · 等待画面")
        }
    }
}
#endif
