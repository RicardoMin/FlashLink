// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

public final class FlashLinkConnectionProgressTest {
    public static void main(String[] args) {
        for (String path : new String[]{null, "ice_direct", "direct_udp", "lan", "public"}) {
            assert FlashLinkConnectionProgress.preparingStreamDetail(false, path).equals("正在建立串流…");
            assert FlashLinkConnectionProgress.preparingStreamDetail(true, path).equals("正在恢复串流…");
            assert FlashLinkConnectionProgress.awaitingFirstFrameDetail(false, "桌面受限", path)
                    .equals("已连接，正在等待首帧…");
            assert FlashLinkConnectionProgress.awaitingFirstFrameDetail(true, "桌面受限", path).equals("桌面受限");
        }
        assert FlashLinkConnectionProgress.preparingStreamDetail(false, "personal_turn").equals("正在使用中继建立串流…");
        assert FlashLinkConnectionProgress.preparingStreamDetail(true, "personal_turn").equals("正在使用中继恢复串流…");
        assert FlashLinkConnectionProgress.awaitingFirstFrameDetail(false, "桌面受限", "personal_turn")
                .equals("已通过中继连接，正在等待首帧…");
        assert FlashLinkConnectionProgress.awaitingFirstFrameDetail(true, "桌面受限", "personal_turn")
                .equals("桌面受限");
        System.out.println("Android connection progress checks passed");
    }
}
