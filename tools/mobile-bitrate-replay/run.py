#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Compare Android and Apple bitrate decisions on the same offline traces."""

import random
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
JAVA = ROOT / "apps/android/src/main/java/com/limelight"
SWIFT = ROOT / "engines/apple-player/Sources/FlashLinkApplePlayer"
SESSIONS = 512
SECONDS = 240


def windows():
    rng = random.Random(213)
    ceilings = [500, 1500, 5000, 10000, 15000, 20000, 24125, 40000, 80000, 150000]
    rates = [30, 45, 60, 90, 120, 144, 240]
    for case in range(SESSIONS):
        limit = ceilings[case % len(ceilings)]
        initial = limit if case % 4 else max(500, limit * 2 // 5)
        yield limit, initial
        fps = rates[case % len(rates)]
        gap = [0, 9, 7, 4][case % 4]
        for second in range(1, SECONDS + 1):
            # Initial loss followed by clean motion or periodic isolated gaps.
            rtt = 30
            kbps = limit // 2
            lost = max(2, fps // 6) if second <= 12 else int(gap > 0 and (second - 12) % gap == 0)
            poor = busy = rejected = 0
            decode = 3
            if case >= 32:
                phase = (second + case) % 89
                if phase < 8:
                    lost = fps // 5
                elif phase < 14:
                    rtt = 126
                elif phase < 17:
                    rtt = -1  # Missing control RTT.
                elif 32 <= phase <= 40:
                    decode = 60  # Local backlog.
                elif 42 <= phase <= 51:
                    kbps = 20  # Idle screen.
                elif phase >= 62:
                    kbps = limit * 9 // 10
            if case >= 64:
                if rng.random() < 0.07:
                    lost = rng.randrange(0, fps // 3 + 1)
                if rng.random() < 0.04:
                    rtt = rng.choice([0, 5, 20, 31, 43, 95, 120, 256])
                poor = int(rng.random() < 0.02)
            if case >= 96:
                rejected = int(rng.random() < 0.13)
                busy = int(rng.random() < 0.05)
            received = fps - lost
            rendered = received if decode == 3 else received // 3
            ack_ms = rng.choice([0, 50, 120, 230])
            yield (second * 1000, rtt, received, rendered, lost, decode * received,
                   kbps, fps, poor, busy, ack_ms, rejected)


def main():
    with tempfile.TemporaryDirectory(prefix="flashlink-bitrate-") as directory:
        binary = Path(directory) / "apple"
        sources = ["AdaptiveBitrate", "LiveSetting", "Resolution", "StreamMetrics"]
        subprocess.run(["javac", "-d", directory, HERE / "Replay.java",
                        *(JAVA / f"FlashLink{name}.java" for name in sources)], check=True)
        subprocess.run(["swiftc", "-O", SWIFT / "AppleAdaptiveBitrate.swift",
                        SWIFT / "AppleVideoLatency.swift", SWIFT / "AppleStreamMetrics.swift",
                        HERE / "main.swift", "-o", binary], check=True)
        data = "".join(" ".join(map(str, row)) + "\n" for row in windows()).encode()
        android = subprocess.check_output(
            ["java", "-ea", "-cp", directory, "com.limelight.Replay"], input=data
        ).splitlines()
        apple = subprocess.check_output([binary], input=data).splitlines()

    if len(android) != SECONDS * SESSIONS or len(apple) != len(android):
        raise SystemExit(f"Incomplete trace (Android {len(android)}, Apple {len(apple)})")
    changes = 0
    for index, (a, b) in enumerate(zip(android, apple)):
        if a != b:
            case, offset = divmod(index, SECONDS)
            sample = data.splitlines()[index + case + 1]
            raise SystemExit(
                f"Mismatch in session {case + 1}, second {offset + 1}\n"
                f"Input    {sample.decode()}\n"
                "         request confirmed cuts rises reversals\n"
                f"Android  {a.decode()}\nApple    {b.decode()}"
            )
        if not a.startswith(b"0 "):
            changes += 1
    if not changes:
        raise SystemExit("No bitrate changes exercised")
    print(f"PASS  {SESSIONS} sessions, {len(android)} windows, {changes} matching bitrate requests")


if __name__ == "__main__":
    main()
