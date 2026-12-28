# SPDX-License-Identifier: GPL-3.0-only
"""Run on Windows with Media Foundation and PyAV 19.1.0. No desktop capture."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[2]
TEST = "wallpaper::sources::tests::samples_real_video_without_a_streaming_session"


def write_clip(path, width, height):
    import av
    with av.open(str(path), "w") as output:
        stream = output.add_stream("libx264", rate=30)
        stream.cctx.width, stream.cctx.height = width, height
        stream.cctx.pix_fmt = "yuv420p"
        stream.cctx.options = {"profile": "high"}
        for i in range(90):
            frame = av.VideoFrame(width, height, "yuv420p")
            # A moving luma ramp gives the GIF decoder distinct frames without
            # checking videos into the repository or reading personal files.
            luma, u, v = frame.planes
            row = bytes(16 + (x // 8 + i * 4) % 220 for x in range(luma.line_size))
            luma.update(row * luma.height)
            for plane in (u, v):
                plane.update(bytes([128]) * plane.buffer_size)
            output.mux(stream.encode(frame))
        output.mux(stream.encode())


@unittest.skipUnless(sys.platform == "win32", "requires Windows Media Foundation")
class WallpaperVideoTest(unittest.TestCase):
    def test_h264_scaled_output_survives_format_changes(self):
        with tempfile.TemporaryDirectory() as tmp:
            for width, height in [(1280, 720), (1920, 1080)]:
                with self.subTest(width=width, height=height):
                    path = Path(tmp, f"{width}x{height}.mp4")
                    write_clip(path, width, height)
                    result = subprocess.run(
                        ["cargo", "test", "--locked", "-p", "flashlink-host", "--bin", "flashlink-host",
                         TEST, "--", "--ignored", "--exact"], cwd=ROOT, check=True, text=True,
                        stdout=subprocess.PIPE, env={**os.environ, "FLASHLINK_TEST_WALLPAPER_VIDEO": str(path)})
                    self.assertIn("1 passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
