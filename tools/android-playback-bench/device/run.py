# SPDX-License-Identifier: GPL-3.0-only
"""Build an isolated self-instrumenting Android test APK. Never target a physical device."""
import argparse
import csv
import os
from pathlib import Path
import re
import statistics
import subprocess
import tempfile
import zipfile

from echo import measure

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[2]
ENGINE = Path("engines/android-player/app/src/main/java/com/limelight")
TOUCH = ENGINE / "binding/input/touch"
APP = Path("apps/android/src/main/java/com/limelight")
PACKAGE = "dev.flashlink.trackpadtest"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--serial", required=True)
    parser.add_argument("--avd", required=True)
    parser.add_argument("--echo-ffmpeg", help="Run just the host loopback using this FFmpeg executable")
    parser.add_argument("--base", default="2400c2826629fb8afca572af4500ff08a595e54a")
    parser.add_argument("--output", type=Path, default=ROOT / "build/device-test")
    args = parser.parse_args()
    if not re.fullmatch(r"emulator-\d+", args.serial):
        parser.error("Pass an emulator serial")
    sdk = Path(os.environ["ANDROID_HOME"])
    bt = sdk / "build-tools/36.0.0"
    android = sdk / "platforms/android-36/android.jar"
    keystore = Path.home() / ".android/debug.keystore"
    adb = [sdk / "platform-tools/adb", "-s", args.serial]

    with tempfile.TemporaryDirectory() as temp:
        work = Path(temp)

        def run(*command):
            return subprocess.check_output(command, cwd=work, text=True).strip()

        def tool(name):
            return bt / (name + (".bat" if name in ("d8", "apksigner") else ".exe")
                         if os.name == "nt" else name)

        def confirm():
            if run(*adb, "emu", "avd", "name").splitlines()[0] != args.avd:
                raise RuntimeError("Expected dedicated test emulator")

        confirm()
        relative = TOUCH / "RelativeTouchContext.java"
        source = run("git", "-C", ROOT, "show", args.base + ":" + relative.as_posix())
        copied = work / "BaselineTouchContext.java"
        copied.write_text(source.replace("RelativeTouchContext", "BaselineTouchContext"), encoding="utf-8")
        output = APP / "FlashLinkAudioOutput.java"
        old = run("git", "-C", ROOT, "show", args.base + ":" + output.as_posix())
        audio = work / "BaselineAudioOutput.java"
        audio.write_text(old.replace("FlashLinkAudioOutput", "BaselineAudioOutput"), encoding="utf-8")
        run("javac", "--release", "8", "-encoding", "UTF-8", "-classpath", android, "-d", "classes",
            ROOT / output, audio, ROOT / APP / "FlashLinkPlaybackSync.java",
            ROOT / relative, copied, ROOT / TOUCH / "TouchContext.java",
            ROOT / ENGINE / "nvstream/input/MouseButtonPacket.java",
            ROOT / APP / "FlashLinkTrackpadMotion.java", *HERE.glob("*.java"))
        run("jar", "cf", "app.jar", "-C", "classes", ".")
        run(tool("d8"), "--lib", android, "--min-api", "29", "--output", ".", "app.jar")
        run(tool("aapt"), "package", "-f", "-M", HERE / "AndroidManifest.xml", "-I", android,
            "-F", "unsigned.apk")
        with zipfile.ZipFile(work / "unsigned.apk", mode="a") as apk:
            apk.write(work / "classes.dex", "classes.dex")
        run(tool("zipalign"), "4", "unsigned.apk", "aligned.apk")
        run(tool("apksigner"), "sign", "--ks", keystore, "--ks-pass", "pass:android",
            "--out", "test.apk", "aligned.apk")
        confirm()
        run(*adb, "install", "-r", "test.apk")
        if args.echo_ffmpeg:
            measure(adb, PACKAGE + "/com.limelight.TrackpadTest", args.echo_ffmpeg, args.output)
            return
        report = run(*adb, "shell", "am", "instrument", "-w", "-r", PACKAGE + "/com.limelight.TrackpadTest")

    args.output.mkdir(parents=True, exist_ok=True)
    (args.output / "device.txt").write_text(report + "\n", encoding="utf-8")
    if "INSTRUMENTATION_RESULT: result=PASS" not in report:
        raise RuntimeError(report)
    lines = re.findall(r"^(?:base|head),.*", report, re.M)
    if len(lines) != 96:
        raise RuntimeError("Missing timing samples")
    lines.insert(0, "version,round,press_ms,release_ms,commit_ms")
    (args.output / "input.csv").write_text("\n".join(lines) + "\n", encoding="utf-8")
    print("\n".join(line for line in report.splitlines() if "case_" in line))
    for key in ("press_ms", "release_ms", "commit_ms"):
        for version in ("base", "head"):
            ms = sorted(int(r[key]) for r in csv.DictReader(lines) if r["version"] == version)
            assert len(ms) == 48
            print(key, version, "median", statistics.median(ms), "P95", ms[45], "max", max(ms))
    rows = re.findall(r"^av,(.*)", report, re.M)
    if len(rows) != 48:
        raise RuntimeError("Missing sync samples")
    rows.insert(0, "version,block_ms,round,trim_ms,underruns,marker_minus_commit_us,request_to_commit_us,"
                   "drawn,timely,head_checks,queued_peak_at_check,track_capacity,max_write_us,"
                   "raw_crossing_minus_commit_us,head_step_us")
    (args.output / "sync.csv").write_text("\n".join(rows) + "\n", encoding="utf-8")
    for size in ("5", "10"):
        for version in ("base", "head"):
            group = [r for r in csv.DictReader(rows) if r["block_ms"] == size and r["version"] == version]
            assert len(group) == 12
            skew = sorted(abs(int(r["marker_minus_commit_us"])) / 1000 for r in group)
            print("sync", size, version, "median abs ms", statistics.median(skew), "max", max(skew),
                  "trimmed ms", sum(int(r["trim_ms"]) for r in group),
                  "underruns", sum(int(r["underruns"]) for r in group))


if __name__ == "__main__":
    main()
