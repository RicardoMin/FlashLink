// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

public final class FlashLinkGamepadStatusTest {
    public static void main(String[] args) {
        FlashLinkGamepadStatus.Reply ready = FlashLinkGamepadStatus.readReply("GAMEPAD/1 READY\n");
        assert ready.state == FlashLinkGamepadStatus.State.READY;
        assert ready.reason.isEmpty();

        FlashLinkGamepadStatus.Reply missing = FlashLinkGamepadStatus.readReply(
                "GAMEPAD/1 UNAVAILABLE 请先在电脑端安装虚拟手柄驱动。\n");
        assert missing.state == FlashLinkGamepadStatus.State.UNAVAILABLE;
        assert missing.reason.contains("虚拟手柄驱动");

        FlashLinkGamepadStatus.Reply bareUnavailable = FlashLinkGamepadStatus.readReply("GAMEPAD/1 UNAVAILABLE");
        assert bareUnavailable.state == FlashLinkGamepadStatus.State.UNAVAILABLE;
        assert !bareUnavailable.reason.isEmpty();

        FlashLinkGamepadStatus.Reply legacy = FlashLinkGamepadStatus.readReply("NO\n");
        assert legacy.state == FlashLinkGamepadStatus.State.LEGACY;

        FlashLinkGamepadStatus.Reply unknown = FlashLinkGamepadStatus.readReply(null);
        assert unknown.state == FlashLinkGamepadStatus.State.UNKNOWN;
    }
}
