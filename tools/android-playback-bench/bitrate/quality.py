# SPDX-License-Identifier: GPL-3.0-only
"""Summarize BitrateReplay CSVs. Optionally measure offline H.264 fidelity with FFmpeg."""
import argparse
import csv
import json
import math
import re
import subprocess
from collections import defaultdict
from functools import lru_cache
from statistics import mean


def read(path):
    traces = defaultdict(list)
    with open(path, encoding="utf-8-sig", newline="") as stream:
        for row in csv.DictReader(stream):
            name = row.pop("scenario")
            traces[name].append({k: int(v) for k, v in row.items()})
    return traces


def summary(rows):
    full = next((r for r in rows if r["second"] > 0 and r["confirmed_kbps"] == 40000), None)
    return {
        "full_window_s": full["second"] if full else None,
        "over_capacity_windows": sum(r["budget_kbps"] > r["capacity_kbps"] for r in rows),
        "reversals": rows[-1]["reversals"],
    }


@lru_cache(None)
def encode(ffmpeg, kbps):
    # Repeat the same one-second source at each distinct payload. No capture,
    # network, live reconfiguration, decoder timing or temporal carry-over.
    source = ["-f", "lavfi", "-i", "testsrc2=size=1920x1080:rate=60:duration=1"]
    cmd = [ffmpeg, "-hide_banner", "-nostdin", *source]
    data = subprocess.check_output([
        *cmd, "-loglevel", "error", "-c:v", "libx264", "-threads", "1",
        "-preset", "ultrafast", "-tune", "zerolatency", "-b:v", f"{kbps}k",
        "-maxrate", f"{kbps}k", "-bufsize", str(kbps * 100), "-f", "h264", "pipe:1",
    ])
    decoded = subprocess.run([
        *cmd, "-f", "h264", "-i", "pipe:0", "-filter_complex",
        "[0:v]split[a][b];[1:v]split[c][d];[c][a]psnr[p];[d][b]ssim[s]",
        "-map", "[p]", "-map", "[s]", "-f", "null", "-",
    ], input=data, stderr=subprocess.PIPE, check=True).stderr
    psnr = float(re.search(rb"PSNR y:([\d.]+)", decoded)[1])
    ssim = float(re.search(rb"SSIM Y:([\d.]+)", decoded)[1])
    return len(data) * 8 / 1000, psnr, ssim


def fidelity(ffmpeg, rows):
    # Equal duration and frame count. Aggregate PSNR in the error domain.
    samples = [encode(ffmpeg, r["video_kbps"]) for r in rows if 0 < r["second"] <= 90]
    rates, psnr, ssim = zip(*samples)
    return {
        "encoded_kbps": round(mean(rates), 2),
        "psnr_y_db": round(-10 * math.log10(mean(10 ** (-db / 10) for db in psnr)), 4),
        "ssim_y": round(mean(ssim), 6),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("before")
    parser.add_argument("after")
    parser.add_argument("--ffmpeg", help="FFmpeg executable with libx264, lavfi, PSNR and SSIM")
    args = parser.parse_args()
    before, after = read(args.before), read(args.after)
    if not before or before.keys() != after.keys():
        raise ValueError("Missing or different scenarios")
    report = {}
    for name, old in before.items():
        new = after[name]
        inputs = ("second", "capacity_kbps", "rtt_ms", "ack_ms")
        if [[r[k] for k in inputs] for r in old] != [[r[k] for k in inputs] for r in new]:
            raise ValueError(f"Different input schedule in {name}")
        report[name] = {"before": summary(old), "after": summary(new)}
    if args.ffmpeg:
        report["clean_first_90s_h264"] = {
            "before": fidelity(args.ffmpeg, before["clean"]),
            "after": fidelity(args.ffmpeg, after["clean"]),
        }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
