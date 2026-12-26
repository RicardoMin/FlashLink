// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

public final class FlashLinkWanProbeTest {
    private static void knownAddresses() {
        String recent = "192.168.1.8:47989";
        int previousLan = FlashLinkWanProbe.addressPriority("192.168.1.8", 47989, true, recent, false);
        int changedPort = FlashLinkWanProbe.addressPriority("192.168.1.8", 48000, true, recent, false);
        int hotspot = FlashLinkWanProbe.addressPriority("172.20.10.2", 47989, true, recent, false);
        int staleLan = FlashLinkWanProbe.addressPriority("192.168.1.8", 47989, false, recent, false);
        int manual = FlashLinkWanProbe.addressPriority("pc.test", 47989, false, recent, true);
        int ipv6 = FlashLinkWanProbe.addressPriority("2001:db8::1", 47989, false, recent, false);
        int vpn = FlashLinkWanProbe.addressPriority("10.2.3.4", 47989, false, recent, true);
        int recentPublic = FlashLinkWanProbe.addressPriority("2001:db8::1", 47989, false,
                "2001:db8::1:47989", false);
        assert previousLan < changedPort && previousLan < hotspot;
        assert hotspot < recentPublic && recentPublic < manual && manual < ipv6;
        assert ipv6 < staleLan && vpn == manual;
    }

    public static void main(String[] args) {
        knownAddresses();
        String primary = "stun:primary.example:3478";
        for (String valid : new String[]{"", "stun:other.example", "stun:192.0.2.2:3478", "stun:[2001:db8::2]:3478"}) {
            assert valid.equals(FlashLinkWanProbe.checkedAlternate(primary, valid));
        }
        for (String invalid : new String[]{primary, "stun:PRIMARY.example:3478", "stun:PRIMARY.example", "--test", "turn:relay.example",
                "stun:other.example/http", "stun:user@host", "stun:host?key", "stun:host#key",
                "stun: host", "stun:host:-1", "stun:host:0", "stun:host:", "stun:host:65536"}) {
            try {
                FlashLinkWanProbe.checkedAlternate(primary, invalid);
                throw new AssertionError(invalid);
            } catch (IllegalArgumentException expected) {}
        }
        FlashLinkTurn required = FlashLinkTurn.fromInput("person.example", "u", "p", true);
        FlashLinkTurn optional = FlashLinkTurn.fromInput("person.example", "u", "p", false);
        assert FlashLinkWanProbe.tryKnownAddresses(false, null);
        assert FlashLinkWanProbe.tryKnownAddresses(false, optional);
        assert !FlashLinkWanProbe.tryKnownAddresses(false, required);
        assert !FlashLinkWanProbe.tryKnownAddresses(true, optional);
        assert FlashLinkWanProbe.pathFallback(false, null).equals("path_fallback=known_unavailable");
        assert FlashLinkWanProbe.pathFallback(true, optional).equals("path_fallback=public_stream_unreachable");
        assert FlashLinkWanProbe.pathFallback(false, required).equals("path_fallback=none");
        assert FlashLinkWanProbe.pathFallback(true, required).equals("path_fallback=none");
        assert !FlashLinkWanProbe.identityFailure(new java.net.SocketTimeoutException());
        assert FlashLinkWanProbe.identityFailure(new javax.net.ssl.SSLHandshakeException("rejected"));
        assert FlashLinkWanProbe.identityFailure(new java.io.IOException(new java.security.cert.CertificateException()));
        assert FlashLinkWanProbe.identityFailure(new java.io.IOException(new java.security.SignatureException()));
        assert FlashLinkWanProbe.identityFailure(new java.io.IOException(new javax.net.ssl.SSLPeerUnverifiedException("pin")));
        for (String direct : new String[]{"direct", "ipv4", "ipv6"}) {
            assert FlashLinkWanProbe.allowsRoute(direct, null);
            assert FlashLinkWanProbe.allowsRoute(direct, optional);
            assert !FlashLinkWanProbe.allowsRoute(direct, required);
        }
        assert FlashLinkWanProbe.allowsRoute("relay", required);
        assert FlashLinkWanProbe.allowsRoute("relay", optional);
        assert !FlashLinkWanProbe.allowsRoute("relay", null);
        assert !FlashLinkWanProbe.allowsRoute("", required);
    }
}
