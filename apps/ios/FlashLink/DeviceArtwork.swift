// SPDX-License-Identifier: GPL-3.0-only

import FlashLinkApplePlayer
import SwiftUI

struct DeviceArtwork: View {
    let cover: AppleDeviceCover
    let animate: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var frame: CGImage?

    private var running: Bool { animate && !reduceMotion && !lowPower && cover.motion != nil }

    var body: some View {
        GeometryReader { proxy in
            Image(decorative: running ? frame ?? cover.poster : cover.poster, scale: 1)
                .resizable().scaledToFill()
                .frame(width: proxy.size.width, height: proxy.size.height)
                .clipped()
                .overlay {
                    // Keep controls legible over very light or very dark desktop images.
                    let tint = scheme == .dark ? Color.black : Color.white
                    LinearGradient(colors: [tint.opacity(0.85), tint.opacity(0.42), tint.opacity(0.06)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                }
        }
        .privacySensitive()
        .accessibilityHidden(true)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .task(id: running) {
            frame = nil
            guard running, let data = cover.motion, let decoder = await AppleCoverAnimation.open(data) else { return }
            while let next = await decoder.next() {
                guard !Task.isCancelled else { return }
                frame = next.image
                do { try await Task.sleep(nanoseconds: next.delay) } catch { return }
            }
        }
    }
}
