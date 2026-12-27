// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

struct StreamLatencyRows: View {
    let latency: AppleVideoLatency

    private func ms(_ value: Double) -> String { String(format: "%.1f ms", value) }

    var body: some View {
        VStack(spacing: 8) {
            LabeledContent("客户端视频延迟 · 平均", value: ms(latency.clientMs)).fontWeight(.semibold)
            if let p95 = latency.clientP95Ms {
                LabeledContent("客户端 P95 · \(latency.samples) 帧", value: ms(p95))
            }
            LabeledContent("组帧 / 排队与提交", value: "\(ms(latency.assemblyMs)) / \(ms(latency.queueMs))")
            LabeledContent("解码 / 显示确认", value: "\(ms(latency.decodeMs)) / \(ms(latency.displayMs))")
            if let host = latency.hostMs {
                LabeledContent("主机处理", value: ms(host))
            }
            if let estimate = latency.estimatedVideoMs {
                LabeledContent("预估视频延迟", value: ms(estimate)).fontWeight(.semibold)
                Text("按 \(latency.hostSamples) 帧估算，含主机处理、控制通道往返时间的一半和客户端耗时。不含输入回传和屏幕扫描。")
                    .foregroundStyle(.secondary)
            } else {
                Text("从首个视频包到显示提交确认，共 \(latency.samples) 帧。缺少主机处理或网络往返数据，暂无法估算整段视频延迟。")
                    .foregroundStyle(.secondary)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct StreamStatusHUD: View {
    let window: AppleVideoWindow

    var body: some View {
        HStack(spacing: 12) {
            Label("\(window.renderedFPS) FPS", systemImage: "play.rectangle")
            Text(window.rttMs.map { "RTT \($0) ms" } ?? "RTT —")
            if let latency = window.latency {
                Text(String(format: "客户端 %.1f ms", latency.clientMs))
            }
        }
        .font(.caption.monospacedDigit().weight(.semibold))
        .lineLimit(1).minimumScaleFactor(0.75)
        .padding(.horizontal, 12).padding(.vertical, 6)
        .foregroundStyle(.white)
        .background(.black.opacity(0.66), in: Capsule())
        .padding(.top, 5)
        .allowsHitTesting(false)
    }
}
