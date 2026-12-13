// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

/** Maps real connection milestones to user-facing progress text without guessing route outcomes. */
final class FlashLinkConnectionProgress {
    enum Stage {
        LOCATING("查找电脑"),
        WAITING_ANSWER("等待电脑应答"),
        TRYING_DIRECT("尝试直连"),
        CONNECTING_CHANNEL("建立加密通道"),
        USING_RELAY("正在使用中继"),
        WAITING_FIRST_FRAME("等待首帧");

        final String label;

        Stage(String label) {
            this.label = label;
        }
    }

    private final boolean relayOnly;
    private Stage stage = Stage.LOCATING;
    private boolean relayConfirmed;

    FlashLinkConnectionProgress(boolean relayOnly) {
        this.relayOnly = relayOnly;
    }

    synchronized Stage stage() {
        return stage;
    }

    synchronized boolean relayConfirmed() {
        return relayConfirmed;
    }

    synchronized String detailText() {
        if (stage == Stage.USING_RELAY) return "正在使用中继建立连接…";
        return "正在" + stage.label + "…";
    }

    synchronized Stage onMilestone(String event) {
        if (event == null) return stage;
        switch (event) {
            case "locating":
                stage = Stage.LOCATING;
                break;
            case "host_online":
            case "offer_collected":
            case "offer_accepted":
            case "answer_pending":
                stage = Stage.WAITING_ANSWER;
                break;
            case "answer_received":
            case "answer_verified":
            case "answer_handed_to_bridge":
            case "ice_checking":
                if (!relayConfirmed) {
                    stage = relayOnly ? Stage.CONNECTING_CHANNEL : Stage.TRYING_DIRECT;
                }
                break;
            default:
                break;
        }
        return stage;
    }

    synchronized Stage onNativeConnected(String localType, String remoteType) {
        if ("relay".equals(localType) || "relay".equals(remoteType)) {
            relayConfirmed = true;
            stage = Stage.USING_RELAY;
        }
        return stage;
    }

    synchronized Stage onRouteSelected(String route) {
        if ("relay".equals(route)) {
            relayConfirmed = true;
            stage = Stage.USING_RELAY;
        } else {
            stage = Stage.WAITING_FIRST_FRAME;
        }
        return stage;
    }

    static String initialFirstFrameDetail(boolean reconnecting, String routeLabel) {
        boolean relay = "自建 TURN 中继".equals(routeLabel);
        if (reconnecting) {
            return relay ? "已通过中继重连，正在等待首帧…" : "正在恢复连接，等待首帧…";
        }
        return relay ? "正在使用中继，等待首帧…" : "正在等待首帧…";
    }

    static String awaitingFirstFrameDetail(boolean restricted, String restrictedText, String routeLabel) {
        if (restricted) return restrictedText;
        return "自建 TURN 中继".equals(routeLabel)
                ? "已通过中继连接，正在等待首帧…"
                : "已连接，正在等待首帧…";
    }
}
