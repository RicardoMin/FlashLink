# SPDX-License-Identifier: GPL-3.0-only
"""Minimal STUN responder for the Windows and emulator ICE fixtures."""
import socket
import struct


COOKIE = 0x2112A442


def binding_response(request, endpoint):
    if len(request) < 20:
        return None
    kind, size, cookie, tx = struct.unpack_from("!HHI12s", request)
    if (kind, size, cookie) != (1, len(request) - 20, COOKIE):
        return None
    address = int.from_bytes(socket.inet_aton(endpoint[0]), "big") ^ COOKIE
    attr = struct.pack("!HHBBHI", 0x20, 8, 0, 1, endpoint[1] ^ (COOKIE >> 16), address)
    return struct.pack("!HHI12s", 0x101, len(attr), COOKIE, tx) + attr
