# SPDX-License-Identifier: GPL-3.0-only
"""Loop back real CBR Opus through the signed Windows QUIC-only fixture.

Requires PyAV with libopus. The RTP header, padding and parity traffic model
wire sizes; only the Opus payload and QUIC tunnel are encoded/decoded here.
No real devices, TURN credentials, file playback or desktop capture.
"""
from concurrent.futures import ThreadPoolExecutor
from fractions import Fraction
import argparse
import csv
import ipaddress
from pathlib import Path
import random
import select
import socket
import struct
import sys
import tempfile
import time

import av

from media_probe import AUDIO, CONTROL, p95
from test_windows_quic import trial

RTP = struct.Struct("!BBHII")
STEP_NS = 5_000_000


class Surround:
    columns = ("channels", "bitrate", "opus_bytes", "udp_bytes", "opus_sent", "opus_decoded",
               "parity_sent", "parity_back", "control_sent", "control_back", "audio_p95_us",
               "control_p95_us", "send_late_p95_us")

    def __init__(self, channels, seconds, legacy):
        self.channels = channels
        self.count = seconds * 200
        self.bitrate = channels * 256_000
        self.size = channels * 160
        self.events = []
        self.expect_drop = legacy and channels == 8
        self.mismatch = False
        layout = {6: "5.1", 8: "7.1"}[channels]
        rng = random.Random(42)
        encoder = av.CodecContext.create("libopus", "w")
        encoder.sample_rate, encoder.layout, encoder.format = 48000, layout, "s16"
        encoder.time_base, encoder.bit_rate = Fraction(1, 48000), self.bitrate
        encoder.options = {"vbr": "off", "application": "lowdelay", "frame_duration": "5",
                           "mapping_family": "255"}
        encoder.open()
        self.extra = encoder.extradata
        # One uncoupled stream per speaker, as in the host's high-quality modes.
        if encoder.frame_size != 240 or self.extra[18:21] != bytes([255, channels, 0]):
            raise ValueError("unexpected Opus channel mapping or frame duration")
        for i in range(self.count):
            frame = av.AudioFrame(format="s16", layout=layout, samples=240)
            frame.sample_rate, frame.pts = 48000, i * 240
            frame.planes[0].update(rng.randbytes(480 * channels))
            packet, = encoder.encode(frame)
            if packet.size != self.size:
                raise ValueError("unexpected CBR packet length")
            # Both modes are block aligned, so encrypted audio adds one full block.
            data = RTP.pack(128, 97, i, i * 240, 0) + bytes(packet) + bytes(16)
            self.events.append((i, AUDIO, "audio", data))
            if i % 4 == 3:
                for shard in range(2):
                    parity = RTP.pack(128, 127, i + shard, i * 240, 0)
                    parity += rng.randbytes(12 + self.size + 16)
                    self.events.append((i, AUDIO, "parity", parity))
            if i % 2 == 0:
                self.events.append((i, CONTROL, "control", rng.randbytes(80)))

    def run(self, base):
        received = {}
        sent = {}
        late = []
        with (socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as audio,
              socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as control):
            sockets = {AUDIO: audio, CONTROL: control}
            for route, sock in sockets.items():
                sock.connect(("127.0.0.1", base + route))
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 1024 * 1024)

            def transmit():
                for i, route, _, payload in self.events:
                    due = start + i * STEP_NS
                    delay = due - time.perf_counter_ns()
                    if delay > 0:
                        time.sleep(delay / 1e9)
                    now = time.perf_counter_ns()
                    late.append(now - due)
                    sent[route, payload] = now
                    sockets[route].sendall(payload)

            with ThreadPoolExecutor(max_workers=1) as pool:
                start = time.perf_counter_ns()
                task = pool.submit(transmit)
                deadline = start + self.count * STEP_NS + 2_000_000_000
                while len(received) < len(self.events):
                    remaining = deadline - time.perf_counter_ns()
                    if remaining <= 0:
                        break
                    for sock in select.select([audio, control], [], [], remaining / 1e9)[0]:
                        data = sock.recv(2048)
                        now = time.perf_counter_ns()
                        key = (AUDIO if sock is audio else CONTROL, data)
                        if key not in sent or key in received:
                            raise AssertionError("corrupt, misrouted or duplicate packet")
                        received[key] = (now - sent[key], data)
                task.result()

        # Decode in original RTP order from the exact echoed UDP payloads.
        decoder = av.CodecContext.create("opus", "r")
        decoder.extradata = self.extra
        decoder.open()
        samples = {"audio": [], "parity": [], "control": []}
        for _, route, kind, payload in self.events:
            reply = received.get((route, payload))
            if reply is None:
                continue
            rtt, data = reply
            if kind == "audio":
                frame, = decoder.decode(av.Packet(data[RTP.size:-16]))
                # The first decoded frame excludes the encoder's lookahead.
                expected = 240 if samples[kind] else 240 - int.from_bytes(self.extra[10:12], "little")
                if (frame.is_corrupt or frame.samples != expected or frame.sample_rate != 48000
                        or len(frame.layout.channels) != self.channels):
                    raise AssertionError("wrong Opus sample count, channel count or sample rate")
            samples[kind].append(rtt)
        # A forced old-protocol probe must drop the oversized 7.1 packet and
        # its parity, while ordinary control and 5.1 packets must still arrive.
        expected = 0 if self.expect_drop else self.count
        if (len(samples["audio"]), len(samples["parity"]), len(samples["control"])) != (
                expected, expected // 2, self.count // 2):
            self.mismatch = True
        return [self.channels, self.bitrate, self.size, self.size + RTP.size + 16,
                self.count, len(samples["audio"]), self.count // 2, len(samples["parity"]),
                self.count // 2, len(samples["control"]), p95(samples["audio"]),
                p95(samples["control"]), p95(late)]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("client", "coordinator", "host", "turn"):
        parser.add_argument(name, type=Path)
    parser.add_argument("ip", help="local private IPv4 address for the disposable TURN server")
    parser.add_argument("--seconds", type=int, default=5)
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--ipv6-turn", action="store_true")
    parser.add_argument("--legacy-peer", choices=("host", "client"),
                        help="supply the matching old probe binary and assert no audio fragmentation")
    args = parser.parse_args()
    args.quic_only = True
    ip = ipaddress.IPv4Address(args.ip)
    if not ip.is_private or ip.is_loopback or ip.is_unspecified:
        parser.error("expected a private interface on this machine")
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as test:
        test.bind((args.ip, 0))
    if not 1 <= args.seconds <= 30 or not 1 <= args.rounds <= 20:
        parser.error("expected 1-30 seconds and 1-20 rounds")
    writer = csv.writer(sys.stdout, lineterminator="\n")
    writer.writerow(["peers", "round", "case", "transport", "path", "fallback", "turn_requests",
                     "allocations", "ready_ms", *Surround.columns])
    peers = "old-" + args.legacy_peer if args.legacy_peer else "current"
    clips = [Surround(n, args.seconds, bool(args.legacy_peer)) for n in (6, 8)]
    tests = [(case, clip) for case in ("direct", "relay") for clip in clips]
    for i in range(args.rounds):
        for case, clip in (tests if i % 2 == 0 else reversed(tests)):
            with tempfile.TemporaryDirectory() as folder:
                result = trial(args, case, Path(folder), clip)
                writer.writerow([peers, i + 1, case, *result[:6], *result[-len(clip.columns):]])
                sys.stdout.flush()
    if any(clip.mismatch for clip in clips):
        raise SystemExit("unexpected delivery counts, see CSV")


if __name__ == "__main__":
    main()
