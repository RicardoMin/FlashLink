# SPDX-License-Identifier: GPL-3.0-only
"""Paired Android WAN start, input to visible pixels, and explicit reopen.

Use a disposable emulator, an x86_64 debug APK, local coordinator, quic_probe
and PyAV with libx264. The control and video endpoints below replace Sunshine
and the GameStream packetizer. They never capture the desktop or relay traffic.
See docs/wan-quic-retirement.md for measurement boundaries and baseline setup.
"""
import argparse
import base64
import csv
import importlib.util
import os
from contextlib import contextmanager
from fractions import Fraction
from pathlib import Path
import re
import select
import socket
import ssl
import struct
import subprocess
import tempfile
import threading

from test_quic_signer import installed_probe
from test_quic_tunnel import local_ports, local_stun, process

PACKAGE = "dev.flashlink.test.wanplayback"
RUNNER = "com.limelight.FlashLinkWanPlaybackTest"


def encoder():
    import av
    codec = av.CodecContext.create("libx264", "w")
    codec.width, codec.height = 1280, 720
    codec.time_base = Fraction(1, 30)
    codec.pix_fmt = "yuv420p"
    codec.options = {"preset": "ultrafast", "tune": "zerolatency",
                     "x264-params": "keyint=1:repeat-headers=1:threads=1"}
    codec.open()
    return codec


def encode(codec, token):
    import av
    # A different luminance for every input, including reconnect. Encode on
    # receipt, never precompute or tunnel an already compressed client frame.
    frame = av.VideoFrame(codec.width, codec.height, "yuv420p")
    frame.pts = token
    for plane, value in zip(frame.planes, (192 if token % 2 else 64, 128, 128)):
        plane.update(bytes([value]) * plane.buffer_size)
    return b"".join(bytes(p) for p in codec.encode(frame))


@contextmanager
def desktop(base, frames):
    stop = threading.Event()
    codec = encoder()
    seen = []
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as video, \
            socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as control:
        video.bind(("127.0.0.1", base + 9))
        control.bind(("127.0.0.1", base + 10))

        def run():
            peer = None
            while not stop.is_set():
                for sock in select.select([video, control], [], [], 0.1)[0]:
                    data, addr = sock.recvfrom(1200)
                    if addr[0] not in ("127.0.0.1", "127.0.0.2"):
                        continue
                    if sock is video and data in (b"\0", b"\1"):
                        peer = addr
                        video.sendto(data, peer)
                    if sock is not control or not peer or len(data) != 4:
                        continue
                    token = int.from_bytes(data, "big")
                    if token != len(seen) + 1 or token > 2 * (frames + 1):
                        continue
                    payload = encode(codec, token)
                    seen.append(len(payload))
                    for offset in range(0, len(payload), 1000):
                        header = struct.pack("!III", token, len(payload), offset // 1000)
                        video.sendto(header + payload[offset:offset + 1000], peer)

        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        try:
            yield seen
        finally:
            stop.set()
            worker.join(2)


def instrument(adb, *extras):
    reply = subprocess.check_output([*adb, "shell", "am", "instrument", "-w",
                                     *extras, f"{PACKAGE}/{RUNNER}"], text=True, timeout=110)
    if "INSTRUMENTATION_CODE: -1" not in reply:
        raise RuntimeError(reply[-1400:])
    return dict(re.findall(r"INSTRUMENTATION_RESULT: (\w+)=([^\r\n]*)", reply))


def trial(args, fixture, adb, client_pem, folder):
    (folder / "client.pem").write_text(client_pem)
    server = fixture.identity(folder, "server")[1]
    host = fixture.identity(folder, "host")[1]
    base, udp = local_ports()
    command = [args.coordinator, "--https", "127.0.0.1:0", "--cert", folder / "server.pem",
               "--key", folder / "server.key"]
    with process(command, subprocess.STDOUT) as (_, logs), local_stun() as stun, \
            desktop(base, args.frames) as sizes:
        port = int(next(logs).rsplit(":", 1)[1])
        device = subprocess.check_output([*adb, "reverse", "tcp:0", f"tcp:{port}"], text=True).strip()
        if not device.isdecimal():
            raise RuntimeError("No emulator signaling port")
        try:
            cmd = [args.host, folder, str(port), f"127.0.0.1:{udp}", str(base)]
            # The historical executable lives outside the current build.
            cmd.extend([args.reference, str(stun), "compat"] if args.reference else ["--ice", str(stun)])
            with process(cmd, env=dict(os.environ, FLASHLINK_TEST_VIDEO="1")) as (worker, events):
                try:
                    if "registered" not in events:
                        raise RuntimeError("Host did not register")
                    values = instrument(adb, "-e", "port", device, "-e", "stun", str(stun),
                                        "-e", "host", host, "-e", "server", server,
                                        "-e", "frames", str(args.frames),
                                        *(["-e", "reference", "1"] if args.reference else []))
                finally:
                    # Let the historical host reap its child even on an AVD failure.
                    if worker.poll() is None:
                        try:
                            worker.stdin.write("quit\n")
                            worker.stdin.flush()
                            worker.wait(timeout=15)
                        except (OSError, subprocess.TimeoutExpired):
                            pass
                if worker.returncode != 0 or len(sizes) != 2 * (args.frames + 1):
                    raise RuntimeError("Incomplete desktop sequence")
                trace = next(folder.glob("probe-*/wan-diagnostics.log")).read_text(encoding="utf-8")
                carrier = "bridge-v1" if args.reference else "quic-v2"
                rooms = {line.split(" id=")[1].split()[0] for line in trace.splitlines()
                         if "event=bridge_ready path=ice_direct transport=" + carrier in line}
                if len(rooms) != 2:
                    raise AssertionError("Expected two independent signed direct rooms")
                return values
        finally:
            subprocess.run([*adb, "reverse", "--remove", "tcp:" + device], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("emulator")
    parser.add_argument("output", type=Path)
    parser.add_argument("coordinator", type=Path)
    parser.add_argument("host", type=Path)
    parser.add_argument("csv", type=Path)
    parser.add_argument("--reference", type=Path, help="historical executable with the matching old host and APK")
    parser.add_argument("--rounds", type=int, default=3)
    parser.add_argument("--frames", type=int, default=40)
    args = parser.parse_args()
    if not 1 <= args.rounds <= 20 or not 2 <= args.frames <= 120 or args.frames % 2:
        parser.error("Use 1-20 rounds and an even number of inputs in [2,120]")
    spec = importlib.util.spec_from_file_location("wire", "tools/wan-probe/server/test_paired_transport.py")
    fixture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(fixture)
    with installed_probe(parser, args, PACKAGE, RUNNER) as adb:
        cert = instrument(adb)["temporary_der"]
        pem = ssl.DER_cert_to_PEM_cert(base64.b64decode(cert, validate=True))
        with args.csv.open("x", newline="", encoding="utf-8") as output:
            writer = csv.writer(output, lineterminator="\n")
            writer.writerow(["round", "phase", "decoder", "ready_us", "first_pixel_us", "input_us"])
            for number in range(1, args.rounds + 1):
                with tempfile.TemporaryDirectory() as temp:
                    values = trial(args, fixture, adb, pem, Path(temp))
                for i, phase in enumerate(("connect", "reopen")):
                    samples = list(map(int, values[f"inputs{i}"].split(",")))
                    if len(samples) != args.frames or min(samples) <= 0:
                        raise AssertionError("Incomplete input series")
                    row = [number, phase, values["decoder"], int(values[f"ready{i}"]), int(values[f"first{i}"])]
                    if not 0 < row[3] < row[4]:
                        raise AssertionError("Invalid WAN or presentation time")
                    print(*row, "input_count", len(samples), flush=True)
                    writer.writerow(row + [" ".join(map(str, samples))])
                output.flush()


if __name__ == "__main__":
    main()
