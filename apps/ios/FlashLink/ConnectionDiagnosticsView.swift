// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

struct ConnectionDiagnosticsView: View {
    let host: AppleDiscoveredHost
    let clear: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var report: AppleConnectionDiagnostics?
    @State private var confirmClear = false

    var body: some View {
        NavigationStack {
            List {
                if let report {
                    Section {
                        Text(report.result).font(.body.weight(.medium))
                        LabeledContent("开始时间", value: report.started.formatted(date: .abbreviated, time: .standard))
                        if let route = report.route { LabeledContent("连接方式", value: route) }
                        if report.triedNewLANAddress { Label("曾尝试同一电脑的新局域网地址", systemImage: "wifi") }
                        if report.usedFallback { Label("局域网不可达，已尝试跨网", systemImage: "globe") }
                        if let elapsed = report.firstFrameMs {
                            LabeledContent("点击连接至首帧", value: "\(elapsed) ms")
                        }
                    } header: { Text("最近连接") }
                    if let latency = report.lastVideoLatency, let start = report.lastPlaybackStarted {
                        Section {
                            StreamLatencyRows(latency: latency).font(.footnote.monospacedDigit())
                        } header: {
                            Text("上次串流 · " + start.formatted(date: .abbreviated, time: .standard))
                        }
                    }
                    Section {
                        Text(report.text)
                            .font(.footnote.monospaced()).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    } header: { Text("诊断摘要") } footer: {
                        Text("记录连接阶段、耗时与上次串流统计，保存在本机。复制内容不包含电脑名称、地址、按键或配对资料。")
                    }
                    Section {
                        Button("清除这台电脑的诊断记录", role: .destructive) { confirmClear = true }
                    }
                } else {
                    Label("暂无诊断记录", systemImage: "waveform.path.ecg")
                    Text("尝试连接这台电脑后，可以在这里查看连接过程。")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("连接诊断").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let report {
                    ToolbarItem(placement: .navigationBarLeading) {
                        CopyStreamReport { report.text }
                            .labelStyle(.iconOnly)
                    }
                }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .onAppear { report = AppleConnectionDiagnostics.latest(for: host.id) }
            .confirmationDialog("清除这台电脑的诊断记录？", isPresented: $confirmClear, titleVisibility: .visible) {
                Button("清除记录", role: .destructive) {
                    clear()
                    report = nil
                }
            }
        }
    }
}
