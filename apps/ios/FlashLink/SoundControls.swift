// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

extension AppleAudioPreference.Route {
    var title: String {
        switch self {
        case .both: return "两端同时播放"
        case .controller: return "仅本机播放"
        case .host: return "仅电脑播放"
        }
    }
}

extension AppleAudioPreference.After {
    var title: String { self == .sync ? "跟随本机媒体音量" : "保持电脑静音" }
}

struct SoundControls: View {
    @Binding var preference: AppleAudioPreference

    /// A menu picker can wrap its selected value without increasing the
    /// row height. Give long values their own line in compact windows.
    private func row<Content: View>(_ title: String, @ViewBuilder picker: () -> Content) -> some View {
        let menu = picker().labelsHidden()
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                Text(title).fixedSize()
                Spacer(minLength: 0)
                menu.fixedSize()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                menu.lineLimit(1).minimumScaleFactor(0.8)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("声音播放位置") {
                Picker("声音播放位置", selection: $preference.route) {
                    ForEach(AppleAudioPreference.Route.allCases, id: \.self) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .accessibilityIdentifier("audio.route")
            }
            row("断开后的电脑声音") {
                Picker("断开后的电脑声音", selection: $preference.after) {
                    ForEach(AppleAudioPreference.After.allCases, id: \.self) { choice in
                        Text(choice.title).tag(choice)
                    }
                }
                .accessibilityIdentifier("audio.after")
            }
            Text(preference.after == .sync
                 ? "串流结束后，电脑会采用本机的系统媒体音量。本机串流音量和静音不影响这个设置。"
                 : "串流结束后，电脑会保持静音。")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .pickerStyle(.menu)
    }
}

struct StreamSoundPanel: View {
    @ObservedObject var audio: AppleStreamAudio
    @Binding var volume: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle("本机静音", isOn: Binding(get: { audio.localMuted }, set: audio.setLocalMuted))
                .disabled(audio.preference.route == .host)
            LabeledContent("本机串流音量", value: volume.formatted(.percent.precision(.fractionLength(0))))
            Slider(value: $volume, in: 0...1, step: 0.01)
                .accessibilityLabel("本机串流音量")
                .disabled(audio.silentHere)
            Divider()
            if audio.managed {
                SoundControls(preference: Binding(
                    get: { audio.pending ?? audio.preference }, set: audio.apply
                ))
                .disabled(audio.pending != nil)
                if audio.pending != nil {
                    HStack { ProgressView(); Text("正在等待电脑确认…") }.font(.footnote)
                }
                if let notice = audio.notice { Text(notice).font(.footnote).foregroundStyle(.orange) }
            } else {
                LabeledContent("播放位置", value: audio.preference.route.title)
                Text("本次使用兼容模式。切换播放位置需要重新连接，断开时不会更改电脑音量。请更新 Windows 被控端以使用声音控制。")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 8)
    }
}
