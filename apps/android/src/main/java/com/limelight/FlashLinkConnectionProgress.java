// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

/** Maps real connection milestones to user-facing progress text without guessing route outcomes. */
final class FlashLinkConnectionProgress {
    private FlashLinkConnectionProgress() {}

    static String preparingStreamDetail(boolean reconnecting, String path) {
        boolean relay = "personal_turn".equals(path);
        if (reconnecting) {
            return relay ? "正在使用中继恢复串流…" : "正在恢复串流…";
        }
        return relay ? "正在使用中继建立串流…" : "正在建立串流…";
    }

    static String awaitingFirstFrameDetail(boolean restricted, String restrictedText, String path) {
        if (restricted) return restrictedText;
        return "personal_turn".equals(path)
                ? "已通过中继连接，正在等待首帧…"
                : "已连接，正在等待首帧…";
    }
}
