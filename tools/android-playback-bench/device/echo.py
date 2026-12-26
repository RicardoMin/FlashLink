# SPDX-License-Identifier: GPL-3.0-only
"""Generate a new synthetic H.264 IDR for each request. Never read desktop pixels."""
import csv
import re
import secrets
import socket
import statistics
import subprocess


def respond(client, ffmpeg):
    # The second muxer supplies the exact byte count for each Annex B packet.
    cmd = [ffmpeg, "-loglevel", "error", "-f", "rawvideo", "-pix_fmt", "yuv420p",
           "-video_size", "320x192", "-framerate", "60", "-i", "pipe:0", "-c:v", "libx264",
           "-preset", "ultrafast", "-tune", "zerolatency", "-threads", "1", "-g", "1", "-map", "0:v",
           "-f", "tee", "[f=h264:flush_packets=1]pipe:1|[f=framecrc:flush_packets=1]pipe:2"]
    with subprocess.Popen(cmd, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        for idx in range(53):  # setup + 4 warmup + 48 measurements
            if client.recv(1) != b"\x01":
                break
            proc.stdin.write(bytes([220 if idx % 2 else 20]) * 61440 + bytes([128]) * 30720)
            proc.stdin.flush()
            row = proc.stderr.readline()
            while row.startswith(b"#"):
                row = proc.stderr.readline()
            if not row.startswith(b"0,"):
                raise RuntimeError(row)
            n = int(row.split(b",")[4])
            client.sendall(n.to_bytes(4, "big") + proc.stdout.read(n))


def measure(adb, component, ffmpeg, out):
    name = "flashlink_echo_" + secrets.token_hex(10)
    reverse = [*adb, "reverse"]
    local = "localabstract:" + name
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.settimeout(10)
        server.listen(1)
        subprocess.run([*reverse, local, "tcp:" + str(server.getsockname()[1])], check=True)
        try:
            cmd = [*adb, "shell", "am", "instrument", "-w", "-r", "-e", "echo", name, component]
            with subprocess.Popen(cmd, stdout=subprocess.PIPE, text=True) as task:
                client, _ = server.accept()
                with client:
                    client.settimeout(5)
                    respond(client, ffmpeg)
                    report = task.communicate(timeout=30)[0]
        finally:
            subprocess.run([*reverse, "--remove", local], check=True)
    out.mkdir(parents=True, exist_ok=True)
    (out / "echo.txt").write_text(report, encoding="utf-8")
    lines = re.findall(r"^echo,(.*)", report, re.M)
    if "INSTRUMENTATION_RESULT: result=PASS" not in report or len(lines) != 48:
        raise RuntimeError(report)
    lines.insert(0, "version,round,down_ms,up_ms,mouse_release_ms")
    (out / "echo.csv").write_text("\n".join(lines) + "\n", encoding="utf-8")
    for key in ("down_ms", "up_ms", "mouse_release_ms"):
        for version in ("base", "head"):
            values = sorted(int(r[key]) for r in csv.DictReader(lines) if r["version"] == version)
            assert len(values) == 24
            print(key, version, "median", statistics.median(values), "P95", values[22], "max", max(values))
