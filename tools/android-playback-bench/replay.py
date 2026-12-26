# SPDX-License-Identifier: GPL-3.0-only
"""Replay identical frame clocks and link profiles against a Git baseline and the checkout."""
import argparse
import csv
import json
from pathlib import Path
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
APP = Path("apps/android/src/main/java/com/limelight")
VIDEO = Path("engines/android-player/app/src/main/java/com/limelight/binding/video")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default="2400c2826629fb8afca572af4500ff08a595e54a")
    parser.add_argument("--output", type=Path, default=ROOT / "build/playback-bench")
    parser.add_argument("--ffmpeg", help="Also encode and decode the synthetic motion clip")
    args = parser.parse_args()
    out = args.output
    out.mkdir(parents=True, exist_ok=True)
    sources = [VIDEO / "OutputFrameQueue.java"] + [
        APP / f"FlashLink{name}.java"
        for name in ("AdaptiveBitrate", "LiveSetting", "StreamMetrics", "Resolution")]
    for version in ("base", "head"):
        with tempfile.TemporaryDirectory() as temp:
            work = Path(temp)
            for src in sources:
                data = (subprocess.check_output(["git", "show", args.base + ":" + src.as_posix()], cwd=ROOT)
                        if version == "base" else (ROOT / src).read_bytes())
                (work / src.name).write_bytes(data)
            subprocess.run(["javac", "--release", "17", "-encoding", "UTF-8", "-d", temp,
                            *work.glob("*.java"), HERE / "video/FrameReplay.java",
                            HERE / "bitrate/BitrateReplay.java"], cwd=work, check=True)
            for name, cls in (("video", "binding.video.FrameReplay"), ("rate", "BitrateReplay")):
                with (out / f"{name}-{version}.csv").open("wb") as fp:
                    subprocess.run(["java", "-ea", "-cp", temp, "com.limelight." + cls], stdout=fp, check=True)

    def video(version):
        with (out / f"video-{version}.csv").open(newline="") as fp:
            return list(csv.DictReader(fp))

    before, after = video("base"), video("head")
    if len(before) != 128 or len(after) != 128:
        raise ValueError("Missing frame samples")
    for old, new in zip(before, after):
        if any(old[k] != new[k] for k in ("fps", "hz", "jitter_ms", "stalls")):
            raise ValueError("Mismatched frame schedules")
    print("Frame groups with fewer / equal / more long intervals:")
    changes = [int(b["long_gaps"]) - int(a["long_gaps"]) for a, b in zip(before, after)]
    print(sum(d < 0 for d in changes), changes.count(0), sum(d > 0 for d in changes))
    cmd = [sys.executable, HERE / "bitrate/quality.py", out / "rate-base.csv", out / "rate-head.csv"]
    if args.ffmpeg:
        cmd.extend(["--ffmpeg", args.ffmpeg])
    result = subprocess.check_output(cmd)
    (out / "rate-summary.json").write_bytes(result)
    print("Recovery:", json.loads(result)["clean"])
    print("Results:", out.resolve())


if __name__ == "__main__":
    main()
