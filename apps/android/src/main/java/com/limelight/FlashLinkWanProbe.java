// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.net.URI;
import java.security.cert.CertificateException;
import javax.net.ssl.SSLException;

final class FlashLinkWanProbe {
    private FlashLinkWanProbe() {}

    static boolean tryKnownAddresses(boolean retryWithIce, FlashLinkTurn turn) {
        return FlashLinkSession.tryAddresses(retryWithIce, turn != null && turn.relayOnly);
    }

    // A previous endpoint only ranks current candidates. Never resurrect a deleted override.
    static int addressPriority(String host, int port, boolean local, String previous, boolean manual) {
        boolean recent = (host + ":" + port).equals(previous);
        java.net.Inet4Address v4 = FlashLinkHotspot.parseIpv4(host);
        boolean privateV4 = v4 != null && (v4.isSiteLocalAddress() || v4.isLinkLocalAddress());
        return FlashLinkSession.addressPriority(local, recent, manual, privateV4);
    }

    // The HTTP client and control socket may wrap a failed TLS handshake in an IOException.
    static boolean identityFailure(Throwable failure) {
        for (Throwable cause = failure; cause != null; cause = cause.getCause()) {
            if (cause instanceof SSLException || cause instanceof CertificateException
                    || cause instanceof java.security.SignatureException) return true;
        }
        return false;
    }

    static boolean authorizationRejected(int status) {
        return status == 401 || status == 403;
    }

    // Read the status before tearing down the tunnel: close() loses the peer's reason.
    static int quicFailure(String stats) {
        String state = FlashLinkQuicExperiment.safeStats(stats).split(" ", 2)[0];
        switch (state) {
            case "state=revoked": return FlashLinkSession.AUTH_REVOKED;
            case "state=identity": return FlashLinkSession.IDENTITY_CHANGED;
            case "state=ready": return 0;
            case "state=network":
            case "state=timeout": return FlashLinkSession.NETWORK_ERROR;
            default: return FlashLinkSession.SETUP_ERROR;
        }
    }

    // A paired host response is distinct from a coordinator or pairing-code rejection.
    static void checkPairedHttp(int status) throws PeerRejected {
        if (authorizationRejected(status)) throw new PeerRejected(FlashLinkSession.AUTH_REVOKED);
    }

    static int preparationKind(Throwable failure, boolean httpError, int tunnelFailure) {
        if (identityFailure(failure)) return FlashLinkSession.IDENTITY_CHANGED;
        if (failure instanceof PeerRejected) return ((PeerRejected) failure).kind;
        if (tunnelFailure == FlashLinkSession.IDENTITY_CHANGED || tunnelFailure == FlashLinkSession.AUTH_REVOKED)
            return tunnelFailure;
        if (failure instanceof java.io.IOException && !httpError
                && tunnelFailure != FlashLinkSession.SETUP_ERROR)
            return FlashLinkSession.NETWORK_ERROR;
        return FlashLinkSession.SETUP_ERROR;
    }

    static void checkQuicPeer(String status) throws PeerRejected {
        int kind = quicFailure(status);
        if (kind == FlashLinkSession.AUTH_REVOKED || kind == FlashLinkSession.IDENTITY_CHANGED)
            throw new PeerRejected(kind);
    }

    static final class PeerRejected extends Exception {
        final int kind;
        PeerRejected(int kind) { this.kind = kind; }
    }

    static String pathFallback(boolean retryWithIce, FlashLinkTurn turn) {
        if (turn != null && turn.relayOnly) return "path_fallback=none";
        return retryWithIce ? "path_fallback=public_stream_unreachable" : "path_fallback=known_unavailable";
    }

    static boolean allowsRoute(String route, FlashLinkTurn turn) {
        if ("relay".equals(route)) return turn != null;
        boolean direct = "direct".equals(route) || "ipv4".equals(route) || "ipv6".equals(route);
        return direct && (turn == null || !turn.relayOnly);
    }

    /** Only an explicitly configured STUN destination can be passed to ICE. */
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

    static URI stunUri(String value) {
        if (!value.startsWith("stun:") || value.endsWith(":")) throw new IllegalArgumentException("Invalid STUN endpoint");
        URI uri = URI.create("stun://" + value.substring(5));
        if (uri.getHost() == null || uri.getRawUserInfo() != null || uri.getRawQuery() != null
                || uri.getRawFragment() != null || !uri.getRawPath().isEmpty() || value.contains("%")
                || uri.getPort() == 0 || uri.getPort() > 65535) {
            throw new IllegalArgumentException("Invalid STUN endpoint");
        }
        return uri;
    }
}
