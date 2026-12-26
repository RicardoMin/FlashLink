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
        });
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
        });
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
                ++calls[0] == 1 ? -6 : 0);
        failed.play(block, 0);
        failed.play(block, 0);
        assert calls[0] == 2;
        assert failed.summary().contains("audio_write_errors=2 audio_unwritten_frames=480");

        FlashLinkAudioOutput[] closing = new FlashLinkAudioOutput[1];
        closing[0] = new FlashLinkAudioOutput(2, (pcm, offset, length, blocking) -> {
            calls[0]++;
            closing[0].stop(); // Device pause interrupted a write.
            return length / 2;
        });
        closing[0].play(block, 0);
        closing[0].play(block, 0);
        assert calls[0] == 3 && closing[0].summary().endsWith("audio_unwritten_frames=0");
    }

    public static void main(String[] args) {
        for (int channels : new int[]{2, 4, 6, 8}) {
            for (int extra : new int[]{80, 40, 0, -6}) {
                shortWrite(channels, extra, false);
                shortWrite(channels, extra, true);
            }
        }
        backlog();
        failedAndInterruptedWrites();
        System.out.println("Android audio output checks passed");
    }
}
