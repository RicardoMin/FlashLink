// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.io.File;
import java.io.FileInputStream;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;

/** Per-pair local policy. Only debug builds accept a forced comparison. */
final class FlashLinkQuicExperiment {
    static final String DISCOVER = "auto";
    private enum Mode { DIRECT, ICE, TURN, FALLBACK_TURN }

    final InetSocketAddress endpoint; // only direct UDP uses a preconfigured destination
    final boolean automatic;
    final boolean ice;
    private final boolean fallbackTurn;
    final FlashLinkQuicDescription.Wire wire;

    static boolean supportsIce() {
        try {
            return FlashLinkQuicTunnel.iceAvailable();
        } catch (LinkageError missing) {
            return false;
        }
    }

    private FlashLinkQuicExperiment(Mode mode, InetSocketAddress endpoint) {
        this(mode, endpoint, false);
    }

    private FlashLinkQuicExperiment(Mode mode, InetSocketAddress endpoint, boolean automatic) {
        this.endpoint = endpoint;
        this.automatic = automatic;
        fallbackTurn = mode == Mode.FALLBACK_TURN;
        wire = mode == Mode.TURN || fallbackTurn ? FlashLinkQuicDescription.Wire.TURN
                : mode == Mode.ICE ? FlashLinkQuicDescription.Wire.ICE : FlashLinkQuicDescription.Wire.DIRECT;
        ice = wire != FlashLinkQuicDescription.Wire.DIRECT;
    }

    static FlashLinkQuicExperiment choose(File files, boolean debug, String pairedPin,
                                          FlashLinkTurn turn, String saved) throws IOException {
        if (pairedPin == null || !pairedPin.matches("[0-9a-f]{64}")) return null;
        FlashLinkQuicExperiment forced = load(files, debug, pairedPin, turn);
        if (forced != null) return forced;
        // A forced relay always wins, even when a numeric destination was saved earlier.
        if (turn != null && turn.relayOnly) return new FlashLinkQuicExperiment(Mode.TURN, null, true);
        if (saved.isEmpty() || saved.equals(DISCOVER)) return new FlashLinkQuicExperiment(Mode.ICE, null, true);
        return new FlashLinkQuicExperiment(Mode.DIRECT, parse(saved, debug), true);
    }

    // Describes the effective request, never the negotiated transport.
    static String preference(FlashLinkQuicExperiment policy) {
        if (policy == null) return "unavailable";
        if (!policy.automatic) return "debug";
        return policy.ice ? "auto" : "fixed";
    }

    static FlashLinkQuicExperiment load(File files, boolean debug, String pairedPin, FlashLinkTurn turn)
            throws IOException {
        if (!debug || pairedPin == null || !pairedPin.matches("[0-9a-f]{64}")) return null;
        File file = new File(files, "wan-test-" + pairedPin + ".txt");
        if (!file.exists()) return null;
        byte[] bytes = new byte[128];
        int size = 0;
        try (FileInputStream input = new FileInputStream(file)) {
            int n;
            while ((n = input.read(bytes, size, bytes.length - size)) > 0) {
                size += n;
                if (size == bytes.length) {
                    if (!FlashLinkWanProbe.allowsRoute("direct", turn)) return null;
                    throw new IOException("Oversized WAN test configuration");
                }
            }
        }
        String line = new String(bytes, 0, size, StandardCharsets.US_ASCII).replaceFirst("\\r?\\n\\z", "");
        if (line.equals("quic-ice-turn-v1")) {
            if (turn == null || !turn.relayOnly) throw new IOException("QUIC TURN test requires relay-only mode");
            return new FlashLinkQuicExperiment(Mode.TURN, null);
        }
        if (!FlashLinkWanProbe.allowsRoute("direct", turn)) return null;
        if (line.equals("quic-ice-v1")) {
            if (turn != null) throw new IOException("QUIC ICE test requires no personal TURN");
            return new FlashLinkQuicExperiment(Mode.ICE, null);
        }
        if (!line.startsWith("quic-v2 ")) throw new IOException("Unsupported WAN test configuration");
        return new FlashLinkQuicExperiment(Mode.DIRECT, parse(line.substring("quic-v2 ".length()), true));
    }

    static InetSocketAddress parse(String value, boolean allowLoopback) throws IOException {
        if (value.length() > 64) throw new IOException("Oversized endpoint");
        int separator = value.lastIndexOf(':');
        if (separator <= 0 || !value.substring(separator + 1).matches("[1-9][0-9]{0,4}"))
            throw new IOException("Missing QUIC port");
        String literal = value.substring(0, separator);
        // Never submit a name to the resolver. The round trip also excludes mapped and scoped IPs.
        InetAddress ip = literal.matches("\\[[a-f0-9:]*:[a-f0-9:]*\\]")
                ? InetAddress.getByName(literal.substring(1, literal.length() - 1))
                : FlashLinkHotspot.parseIpv4(literal);
        if (ip == null || (!allowLoopback && (ip.isLoopbackAddress() || ip.isLinkLocalAddress())))
            throw new IOException("Invalid QUIC address");
        InetSocketAddress endpoint = new InetSocketAddress(ip, Integer.parseInt(value.substring(separator + 1)));
        if (!value.equals(FlashLinkQuicDescription.endpoint(endpoint))) throw new IOException("Invalid QUIC endpoint");
        return endpoint;
    }

    String selection() {
        if (ice) {
            String kind = wire == FlashLinkQuicDescription.Wire.TURN ? "quic-ice-turn-v1" : "quic-ice-v1";
            return automatic ? "auto " + kind : kind;
        }
        return (automatic ? "auto " : "quic-v2 ") + FlashLinkQuicDescription.endpoint(endpoint);
    }

    // Only automatic discovery can opt into a second, separately signed
    // TURN room. Debug overrides and fixed endpoints keep their own policy.
    boolean mixed(FlashLinkTurn turn) {
        return automatic && wire == FlashLinkQuicDescription.Wire.ICE && turn != null && !turn.relayOnly;
    }

    enum RelayPlan { NONE, BACKUP, REQUIRED, UNAVAILABLE }

    RelayPlan relayPlan(FlashLinkTurn turn, boolean hostRelay, boolean serviceRelay) {
        boolean available = turn != null && hostRelay && serviceRelay;
        if (wire == FlashLinkQuicDescription.Wire.TURN)
            return available ? RelayPlan.REQUIRED : RelayPlan.UNAVAILABLE;
        if (turn != null && turn.relayOnly) return RelayPlan.UNAVAILABLE;
        return available && mixed(turn) ? RelayPlan.BACKUP : RelayPlan.NONE;
    }

    FlashLinkQuicExperiment personalRelay(FlashLinkTurn turn) {
        if (!mixed(turn)) throw new IllegalArgumentException("No optional personal TURN");
        return new FlashLinkQuicExperiment(Mode.FALLBACK_TURN, null, true);
    }

    // A fallback can require TURN for this attempt even though the saved
    // preference remains automatic. Keep that choice across interruptions.
    boolean recoverOnPersonalRelay(FlashLinkTurn turn) {
        return fallbackTurn || mixed(turn);
    }

    // Only verified ICE silence with an optional TURN authorizes another room.
    boolean mayRetrySilentIce(String error, FlashLinkTurn turn, boolean closed, long now, long deadline) {
        return mixed(turn) && "ice_no_response".equals(error) && !closed && now < deadline;
    }

    static String pairFailureMessage(String error, FlashLinkTurn turn, int nominationMillis) {
        // The code is spent. Never suggest a new path for a failure after
        // ICE nomination, when even a timeout could hide a TLS rejection.
        if (turn != null && !turn.relayOnly && nominationMillis < 0
                && ("network".equals(error) || "timeout".equals(error) || "ice_no_response".equals(error)))
            return "跨网配对未能直连。可改为始终使用个人中继后，重新获取配对码。";
        return "无法建立本次 QUIC 配对通道。请检查网络和配对授权后重新获取配对码。";
    }

    String unavailableReason(boolean nativeIce, int channels, boolean audioFragments) {
        if (channels > 6 && !(automatic && ice && audioFragments)) return "quic_audio_limit";
        return ice && !nativeIce ? "quic_ice_unavailable" : null;
    }

    static String unavailableMessage(String reason) {
        if ("quic_audio_limit".equals(reason))
            return "当前连接不支持 7.1 声道分包。请更新电脑端和信令服务并使用自动模式，或改用立体声、5.1 声道。";
        if ("quic_ice_unavailable".equals(reason))
            return "此版本缺少 QUIC 跨网组件，请更新手机端。";
        if ("quic_description_host_unavailable".equals(reason))
            return "电脑端未提供所需的 QUIC 连接方式。请更新电脑端和信令服务并检查跨网设置。";
        if ("quic_description_service_unavailable".equals(reason))
            return "信令服务不支持所需的 QUIC 连接方式。请更新或更换信令服务。";
        return "当前连接需要 QUIC。请更新电脑端和信令服务。";
    }

    // Stay within the 1200-byte path floor. Use the legacy size if the
    // authenticated budget is unavailable or not aligned for the player.
    static int safeVideoPacketSize(int bytes) {
        return bytes >= 1024 && bytes <= 1136 && bytes % 16 == 0 ? bytes : 1024;
    }

    static String safeStats(String raw) {
        return raw != null && raw.matches("state=(ready|connecting|closed|revoked|cancelled|identity|binding|no_response|ice_no_response|"
                + "protocol|timeout|network|unknown|local)( video_rx=[0-9]{1,20} audio_rx=[0-9]{1,20}"
                + " control_tx=[0-9]{1,20} control_rx=[0-9]{1,20} video_bytes=[0-9]{1,20}"
                + "( path=(direct_udp|ice_direct|personal_turn) transport=quic-v2)?)?")
                ? raw : "state=unknown";
    }

    static String readyPath(String status) {
        if (status.endsWith(" path=personal_turn transport=quic-v2")) return "personal_turn";
        if (status.endsWith(" path=ice_direct transport=quic-v2")) return "ice_direct";
        if (status.endsWith(" path=direct_udp transport=quic-v2")) return "direct_udp";
        return null;
    }

    static String safeMetrics(String raw) {
        return raw != null && raw.matches("family=ipv[46] mtu=[0-9]{1,20} datagram=[0-9]{1,20}"
                + " rtt_us=[0-9]{1,20} lost=[0-9]{1,20} control_drop=[0-9]{1,20} audio_drop=[0-9]{1,20}"
                + "( control_peak=[0-9]{1,20} audio_peak=[0-9]{1,20} video_peak=[0-9]{1,20}"
                + " control_wait_us=[0-9]{1,20} audio_wait_us=[0-9]{1,20} video_wait_us=[0-9]{1,20}"
                + " video_drop=[0-9]{1,20})?")
                ? raw : "";
    }

    static String safeMapping(String value) {
        return "same".equals(value) || "changed".equals(value) || "primary_only".equals(value)
                || "alternate_only".equals(value) ? value : "unknown";
    }

    // Retry only ordinary network interruptions, always within the same pinned scope.
    static boolean terminal(String stats) {
        String state = stats.split(" ", 2)[0];
        return !state.equals("state=ready") && !state.equals("state=network") && !state.equals("state=timeout");
    }
}
