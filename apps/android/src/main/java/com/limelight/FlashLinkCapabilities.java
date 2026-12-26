// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.util.Arrays;
import java.util.Collections;
import java.util.HashMap;
import java.util.Map;

/** An authenticated control reply. Only the first two fields survive a stream. */
final class FlashLinkCapabilities {
    final String platform, roles, privacy, reason;

    private FlashLinkCapabilities(String[] fields) {
        platform = fields[0];
        roles = fields[1];
        privacy = Arrays.asList(roles.split(",")).contains("host") ? fields[2] : "unknown";
        reason = fields[3];
    }

    static FlashLinkCapabilities parse(String line) {
        String[] fields = FlashLinkSession.parseCapabilities(line);
        return fields == null ? null : new FlashLinkCapabilities(fields);
    }

    String identity() {
        return platform + " " + roles;
    }

    static Map<String, Object> deviceInfo(String identity) {
        int split = identity.indexOf(' ');
        if (split <= 0 || identity.lastIndexOf(' ') != split) return null;
        Map<String, Object> device = new HashMap<>();
        device.put("platform", identity.substring(0, split));
        String roles = identity.substring(split + 1);
        device.put("roles", roles.isEmpty() ? Collections.emptyList() : Arrays.asList(roles.split(",")));
        return device;
    }

    Map<String, Object> sessionInfo() {
        Map<String, Object> device = deviceInfo(identity());
        device.put("privacy", privacy);
        device.put("reason", reason);
        return device;
    }

    String privacyReason() {
        switch (reason) {
            case "heartbeat_required": return "等待电脑确认本次连接，请稍后重试。";
            case "stream_required": return "串流建立后才能使用防窥模式。";
            case "locked": return "请先解锁电脑。";
            case "busy": return "电脑正在切换显示状态，请稍后重试。";
            default: return "电脑暂时无法使用防窥模式，请稍后重试。";
        }
    }
}
