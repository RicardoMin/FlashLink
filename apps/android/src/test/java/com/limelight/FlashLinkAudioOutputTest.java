// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

public final class FlashLinkAudioOutputTest {
    private static void shortWrite(int channels, int extra, boolean atLimit) {
        short[] block = new short[240 * channels];
        int[] calls = {0};
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(channels, (pcm, offset, length, blocking) -> {
            assert pcm == block;
            if (++calls[0] == 1) {
                assert blocking == !atLimit && offset == 0 && length == block.length;
                return 160 * channels;
            }
            assert !blocking && offset == 160 * channels && length == 80 * channels;
            return extra < 0 ? extra : extra * channels;
        }, () -> {
            assert extra == -6 && !atLimit;
            return false;
        }, () -> 0);
        output.play(block, atLimit ? 40 : 35);
        assert calls[0] == 2; // No spinning on a full or dead track.
        String summary = output.summary();
        assert summary.contains("audio_boundary_saved=" + (atLimit && extra == 80 ? 1 : 0));
        assert summary.contains("audio_short_writes=1");
        assert summary.contains("audio_write_errors=" + (extra < 0 ? 1 : 0));
        assert summary.endsWith("audio_unwritten_frames=" + (80 - Math.max(0, extra)));
    }

    private static void backlog() {
        int[] calls = {0};
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            int call = ++calls[0];
            assert offset == 0 && length == 480;
            assert blocking == (call == 1 || call == 3);
            return call == 4 ? 0 : length;
        }, () -> { throw new AssertionError(); });
        short[] block = new short[480];
        output.play(block, 35);
        output.play(block, 40); // Room to play this block immediately.
        output.play(block, 40); // Still behind. Do not extend the backlog.
        output.play(block, 55);
        output.play(block, 40);
        output.play(block, 0);
        output.play(block, 40); // No room. Drop without a blocking retry.
        assert calls[0] == 4;
        FlashLinkPlaybackReport report = new FlashLinkPlaybackReport(null, 1, false, 0, "ip", "native");
        report.audio(output);
        String summary = report.finish(500);
        assert summary.contains("audio_pending_peak_ms=55 audio_backlog_skips=4 audio_boundary_saved=1");
        assert summary.contains("audio_short_writes=0 audio_write_errors=0 audio_unwritten_frames=960");
        assert summary.contains("audio_underruns_delta=unknown");
    }

    private static void failedAndInterruptedWrites() {
        int[] calls = {0};
        short[] block = new short[480];
        FlashLinkAudioOutput failed = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) ->
                ++calls[0] == 1 ? -2 : 0, () -> { throw new AssertionError(); });
        failed.play(block, 0);
        failed.play(block, 0);
        assert calls[0] == 2;
        assert failed.summary().contains("audio_write_errors=2 audio_unwritten_frames=480");

        FlashLinkAudioOutput[] closing = new FlashLinkAudioOutput[1];
        closing[0] = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            calls[0]++;
            closing[0].stop(); // Device pause interrupted a write.
            return length / 2;
        }, () -> { throw new AssertionError(); });
        closing[0].play(block, 0);
        closing[0].play(block, 0);
        assert calls[0] == 3 && closing[0].summary().endsWith("audio_unwritten_frames=0");
    }

    private static void fallingBacklog(int channels, int ms) {
        int[] calls = {0};
        int frames = 48 * ms;
        short[] block = new short[frames * channels]; // Same JNI buffer, new contents on each callback.
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(channels, (pcm, offset, length, blocking) -> {
            assert pcm == block && offset == 0 && length == block.length;
            assert pcm[0] == (calls[0] == 1 ? 40 - ms : 40);
            assert blocking == (calls[0] == 1);
            calls[0]++;
            return length;
        }, () -> { throw new AssertionError(); });
        // Overshooting must neither use up the first write at 40 ms nor rearm it.
        for (int pending : new int[]{40 + 2 * ms, 40 + ms, 40, 40 + ms, 40, 40, 40 - ms, 40 + ms, 40}) {
            block[0] = (short) pending;
            output.play(block, pending);
        }
        assert calls[0] == 3;
        assert output.summary().contains("audio_backlog_skips=6 audio_boundary_saved=2");
        assert output.summary().endsWith("audio_unwritten_frames=" + 6 * frames);
    }

    private static void busyBoundary(int result) {
        short[] block = new short[480];
        int[] calls = {0}, attempts = {0};
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            calls[0]++;
            if (pcm[0] == 1) {
                assert blocking == (result != -6);
                return length;
            }
            assert !blocking;
            if (offset != 0) assert offset == 240 && length == 240;
            return offset == 0 ? result : 0;
        }, () -> ++attempts[0] == 1, () -> 0);
        for (int pending : new int[]{45, 40, 40, 45, 40}) output.play(block, pending);
        assert calls[0] == (result > 0 ? 2 : 1) && attempts[0] == 0;
        block[0] = 1;
        output.play(block, 35);
        assert attempts[0] == (result == -6 ? 1 : 0);
        assert calls[0] == (result > 0 ? 3 : 2);
        assert output.summary().endsWith("audio_unwritten_frames=" + (1200 - Math.max(0, result) / 2));
    }

    private static void tailDeadline(long elapsedNs, boolean expired) {
        long[] now = {0};
        int[] calls = {0};
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            calls[0]++;
            if (blocking) {
                now[0] += elapsedNs;
                return 240;
            }
            assert offset == 240 && length == 240;
            return length;
        }, () -> { throw new AssertionError(); }, () -> now[0]);
        output.play(new short[480], 35);
        assert calls[0] == (expired ? 1 : 2);
        assert output.summary().endsWith("audio_unwritten_frames=" + (expired ? 120 : 0));
    }

    private static void deadTrack(int channels, int frames, boolean partial) {
        short[] block = new short[frames * channels];
        int[] calls = {0}, attempts = {0};
        int accepted = partial ? frames / 2 * channels : 0;
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(channels, (pcm, offset, length, blocking) -> {
            assert pcm == block && offset + length == block.length;
            assert blocking == (calls[0] == 0);
            calls[0]++;
            if (partial && calls[0] == 1) return accepted;
            assert offset == accepted;
            return attempts[0] == 0 ? -6 : length;
        }, () -> ++attempts[0] == 1, () -> 0);
        output.play(block, 0);
        assert calls[0] == (partial ? 3 : 2) && attempts[0] == 1;
        assert output.summary().contains("audio_track_rebuilds=1 audio_rebuild_failures=0");
        assert output.summary().contains("audio_write_errors=1 audio_unwritten_frames=0");
    }

    private static void failedRebuildAndCooldown() {
        long[] now = {0};
        int[] calls = {0}, attempts = {0};
        short[] block = new short[480];
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            assert blocking == (calls[0] == 0);
            return ++calls[0] <= 2 ? -6 : length;
        }, () -> ++attempts[0] > 1, () -> now[0]);
        output.play(block, 0); // First open fails. No write to the dead device during cooldown.
        now[0] = 499_999_999L;
        for (int i = 0; i < 100; i++) output.play(block, 0);
        assert attempts[0] == 1 && calls[0] == 1;
        now[0]++;
        output.play(block, 0); // New track also fails on first write.
        output.play(block, 0);
        assert attempts[0] == 2 && calls[0] == 2;
        now[0] *= 2;
        output.play(block, 0);
        assert attempts[0] == 3 && calls[0] == 3;
        assert output.summary().contains("audio_track_rebuilds=2 audio_rebuild_failures=1");
        assert output.summary().contains("audio_write_errors=2 audio_unwritten_frames=" + (103 * 240));
    }

    private static void backlogAndSlowRebuild() {
        long[] now = {0};
        int[] calls = {0}, attempts = {0};
        short[] block = new short[480];
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            if (++calls[0] == 1) {
                assert !blocking;
                return -6;
            }
            assert blocking && pcm[0] == 2;
            return length;
        }, () -> {
            attempts[0]++;
            now[0] += 5_000_000L;
            return true;
        }, () -> now[0]);
        output.play(block, 40);
        output.play(block, 45);
        output.play(block, 40);
        assert attempts[0] == 0 && calls[0] == 1;
        block[0] = 1;
        output.play(block, 35); // By the time the new track is ready this block is stale.
        assert attempts[0] == 1 && calls[0] == 1;
        block[0] = 2;
        output.play(block, 0);
        assert calls[0] == 2 && output.summary().endsWith("audio_unwritten_frames=960");
    }

    private static void expiredDuringWrite(boolean partial) {
        long[] now = {0};
        int[] calls = {0};
        short[] block = new short[480];
        FlashLinkAudioOutput output = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            if (pcm[0] == 1) {
                assert blocking && offset == 0;
                return length;
            }
            calls[0]++;
            if (blocking) now[0] += 39_000_000L;
            return partial && blocking ? 240 : -6;
        }, () -> {
            now[0] += 1_000_000L;
            return true;
        }, () -> now[0]);
        output.play(block, 0);
        assert calls[0] == (partial ? 2 : 1);
        block[0] = 1;
        output.play(block, 0);
        assert output.summary().contains("audio_track_rebuilds=1");
        assert output.summary().endsWith("audio_unwritten_frames=" + (partial ? 120 : 240));
    }

    private static void stopDuringRebuild() {
        int[] calls = {0};
        FlashLinkAudioOutput[] ref = new FlashLinkAudioOutput[1];
        ref[0] = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            calls[0]++;
            return -6;
        }, () -> {
            ref[0].stop();
            return true;
        });
        ref[0].play(new short[480], 0);
        ref[0].play(new short[480], 0);
        assert calls[0] == 1;
        assert ref[0].summary().contains("audio_track_rebuilds=0 audio_rebuild_failures=0");
    }

    public static void main(String[] args) {
        for (int channels : new int[]{2, 4, 6, 8}) {
            fallingBacklog(channels, 5);
            fallingBacklog(channels, 10);
            for (int frames : new int[]{240, 480}) {
                deadTrack(channels, frames, false);
                deadTrack(channels, frames, true);
            }
            for (int extra : new int[]{80, 40, 0, -6}) {
                shortWrite(channels, extra, false);
                shortWrite(channels, extra, true);
            }
        }
        backlog();
        for (int result : new int[]{0, 240, -2, -6}) busyBoundary(result);
        tailDeadline(4_999_999L, false);
        tailDeadline(5_000_000L, true);
        failedAndInterruptedWrites();
        failedRebuildAndCooldown();
        backlogAndSlowRebuild();
        expiredDuringWrite(false);
        expiredDuringWrite(true);
        stopDuringRebuild();
        System.out.println("Android audio output checks passed");
    }
}
