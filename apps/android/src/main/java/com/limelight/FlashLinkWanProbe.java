// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.net.URI;
import java.util.Set;

final class FlashLinkWanProbe {
    private FlashLinkWanProbe() {}

    /** Only an explicitly configured STUN destination can be passed to the bridge. */
    static String checkedAlternate(String primary, String value) {
        if (value.isEmpty()) return "";
        URI first = stunUri(primary), second = stunUri(value);
        int firstPort = first.getPort() < 0 ? 3478 : first.getPort();
        int secondPort = second.getPort() < 0 ? 3478 : second.getPort();
        if (first.getHost().equalsIgnoreCase(second.getHost()) && firstPort == secondPort) {
            throw new IllegalArgumentException("Duplicate STUN endpoint");
        }
        return value;
    }

    private static URI stunUri(String value) {
        if (!value.startsWith("stun:") || value.endsWith(":")) throw new IllegalArgumentException("Invalid STUN endpoint");
        URI uri = URI.create("stun://" + value.substring(5));
        if (uri.getHost() == null || uri.getRawUserInfo() != null || uri.getRawQuery() != null
                || uri.getRawFragment() != null || !uri.getRawPath().isEmpty() || value.contains("%")
                || uri.getPort() == 0 || uri.getPort() > 65535) {
            throw new IllegalArgumentException("Invalid STUN endpoint");
        }
        return uri;
    }

    /** Describe only the milestones observed on this phone in this signed session. */
    static String failureMessage(Set<String> events) {
        if (events.contains("remote_rejected"))
            return "电脑应答已通过验签，但手机的直连引擎无法应用其中的连接信息。";
        if (!events.contains("remote_applied") || !events.contains("ice_failed")) return null;
        if (events.contains("ice_peer_request_received") || events.contains("ice_pair_response_received"))
            return "手机收到了电脑的直连探测或回应，但未能建立可用的直连路径。";
        if (events.contains("ice_peer_check_send_failed") && !events.contains("ice_peer_check_sent"))
            return "手机已验证电脑应答，但发送直连探测时发生网络错误。";
        return "电脑应答已验证。手机在直连探测结束前没有收到电脑的有效探测或回应。";
    }
}
