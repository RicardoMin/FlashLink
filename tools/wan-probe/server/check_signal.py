#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Check a FlashLink coordinator using only its public client profile and read-only GETs."""

import argparse
import hashlib
import http.client
import json
from pathlib import Path
import re
import socket
import ssl
import sys
from urllib.parse import urlsplit


# Default client paths: first pairing, reconnect, personal TURN and audio.
# Do not require experimental fixed ports or the retired SDP transport.
REQUIRED = frozenset({
    "pair-quic-v1", "paired-quic-ice-v1", "paired-quic-ice-turn-v1",
    "paired-quic-only-v1", "paired-quic-audio-v1",
})
MAX_BODY = 8192


def unique_fields(pairs):
    # The clients reject repeated fields. Python's JSON decoder normally
    # keeps the last value, which could incorrectly pass a release check.
    data = dict(pairs)
    if len(data) != len(pairs):
        raise ValueError("Duplicate signaling JSON field.")
    return data


def capabilities(body):
    if len(body) > MAX_BODY:
        raise ValueError("Coordinator capability response is too large.")
    data = json.loads(body.decode("utf-8"), object_pairs_hook=unique_fields)
    if (not isinstance(data, dict) or type(data.get("protocol")) is not int
            or data["protocol"] != 2):
        raise ValueError("Expected coordinator protocol 2.")
    names = data.get("capabilities")
    if (not isinstance(names, list) or len(names) > 64
            or not all(isinstance(name, str) and re.fullmatch(r"[a-z0-9-]{1,64}", name) for name in names)
            or len(set(names)) != len(names)):
        raise ValueError("Malformed coordinator capabilities.")
    missing = REQUIRED.difference(names)
    if missing:
        raise ValueError("Deploy the matching wan-coordinator. Missing: " + ", ".join(sorted(missing)))
    return names


def verify(profile, *, loopback=None, timeout=10):
    """Keep the configured hostname for TLS even during an installer's loopback check."""
    origin = urlsplit(profile["url"])
    if (origin.scheme != "https" or not origin.hostname or origin.username is not None
            or origin.path not in ("", "/") or origin.query or origin.fragment or origin.port == 0):
        raise ValueError("Expected an HTTPS signaling origin.")
    pem = profile["caPem"]
    expected = ssl.PEM_cert_to_DER_cert(pem)
    if hashlib.sha256(expected).hexdigest() != profile["certSha256"].lower():
        raise ValueError("The client profile certificate and SHA-256 pin differ.")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.load_verify_locations(cadata=pem)
    context.verify_flags |= getattr(ssl, "VERIFY_X509_PARTIAL_CHAIN", 0)

    def get(path, status):
        address = (loopback or origin.hostname, origin.port or 443)
        with socket.create_connection(address, timeout=timeout) as conn:
            with context.wrap_socket(conn, server_hostname=origin.hostname) as tls:
                if tls.getpeercert(binary_form=True) != expected:
                    raise ValueError("The HTTPS service presented a different pinned certificate.")
                tls.sendall(f"GET {path} HTTP/1.1\r\nHost: {origin.netloc}\r\nConnection: close\r\n\r\n".encode("ascii"))
                with http.client.HTTPResponse(tls) as response:
                    response.begin()
                    if response.status != status:
                        raise ValueError(f"{path} returned HTTP {response.status}, expected {status}.")
                    return response.read(MAX_BODY + 1)

    names = capabilities(get("/v2/capabilities", 200))
    if loopback:
        get("/v2/exchange", 405)
    return names


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path, help="Public client.json or release/wan-service.json")
    args = parser.parse_args()
    try:
        profile = json.loads(args.profile.read_text(encoding="utf-8-sig"), object_pairs_hook=unique_fields)
        names = verify(profile)
    except (OSError, http.client.HTTPException, KeyError, TypeError, ValueError, AttributeError) as error:
        sys.exit(f"Signaling check failed: {error}")
    print("Pinned TLS and protocol 2 confirmed:", ", ".join(sorted(names)))


if __name__ == "__main__":
    main()
