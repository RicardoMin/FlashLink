// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

public final class FlashLinkPlaybackSyncTest {
    private static final long MS = 1_000_000L;
    private final FlashLinkPlaybackSync sync = new FlashLinkPlaybackSync();
    private final short[] pcm;
    private final FlashLinkAudioOutput output;
    private long now = 1_000 * MS;
    private int writes, submitted;
    private boolean unavailable, drained, dead;

    FlashLinkPlaybackSyncTest(int channels, int frames) {
        pcm = new short[channels * frames];
        output = new FlashLinkAudioOutput(channels, (data, offset, length, blocking) -> {
            assert data == pcm && length == pcm.length;
            if (dead) {
                dead = false;
                submitted = 0;
                return -6;
            }
            writes++;
            submitted += length / channels;
            return length;
        }, () -> true, () -> now, () -> {
            if (unavailable) throw new IllegalStateException();
            return drained ? submitted : submitted - frames;
        }, sync);
    }

    private boolean play(int age, int pending) {
        if (age >= 0) sync.submitted(now / 1000 - age * 1000L, now);
        int previous = writes;
        output.play(pcm, pending);
        now += 10 * MS;
        return writes != previous;
    }

    private void prime() {
        for (int i = 0; i < 9; i++) assert play(8, 30);
    }

    private static void guard(int frames, int channels) {
        FlashLinkPlaybackSyncTest t = new FlashLinkPlaybackSyncTest(channels, frames);
        t.prime();
        // A transient even at the end of the last channel is not silence.
        t.pcm[t.pcm.length - 1] = Short.MIN_VALUE;
        assert t.play(4, 30);
        t.pcm[t.pcm.length - 1] = 0;
        t.pcm[channels * 100] = 33; // impulse followed by zeroes
        assert t.play(4, 30);
        t.pcm[channels * 100] = 0;
        assert t.play(4, 30); // first quiet block after sound
        t.drained = true;
        assert t.play(4, 30);
        t.drained = false;
        t.unavailable = true;
        assert t.play(4, 30);
        t.unavailable = false;
        assert !t.play(4, 30);
        assert t.output.summary().contains("audio_sync_trimmed_ms=" + frames / 48 + " ");
        assert t.output.summary().endsWith("audio_unwritten_frames=" + frames);
        for (int i = 0; i < 8; i++) assert t.play(5, 30);
        assert t.play(5, 15); // queue recovered
        for (int i = 0; i < 20; i++) assert t.play(5, 15);
    }

    public static void main(String[] args) {
        for (boolean track : new boolean[]{false, true}) {
            FlashLinkPlaybackSyncTest s = new FlashLinkPlaybackSyncTest(2, 480);
            s.prime();
            assert s.play(4, 30); // first qualified quiet block
            if (track) {
                s.dead = true;
                s.drained = true; // write, lose the track and replace in the same call
                assert s.play(4, 30);
                s.drained = false;
            } else {
                s.sync.invalidateVideo(); // new video before the next audio callback
            }
            for (int i = 0; i < 9; i++) assert s.play(4, 30);
            assert !s.play(4, 30);
        }
        FlashLinkPlaybackSyncTest batch = new FlashLinkPlaybackSyncTest(2, 240);
        for (int i = 0; i < 4; i++) {
            assert batch.play(4, 30);
            batch.now += 34 * MS; // 44 ms between AudioTrack wakeups
        }
        assert !batch.play(4, 30);
        for (int frames : new int[]{240, 480})
            for (int channels : new int[]{2, 4, 6, 8}) guard(frames, channels);
        FlashLinkPlaybackSyncTest t = new FlashLinkPlaybackSyncTest(2, 480);
        for (int i = 0; i < 24; i++) assert t.play(-1, 30); // no picture yet
        for (int i = 0; i < 24; i++) assert t.play(16, 30); // video is behind too
        for (int i = 0; i < 24; i++) assert t.play(5, 20); // insufficient reserve
        for (int i = 0; i < 8; i++) assert t.play(5, 30);
        t.sync.invalidateVideo();
        assert t.play(-1, 30);
        assert t.play(3, 30);
        for (int i = 0; i < 24; i++) assert t.play(-1, 30); // static desktop
        for (int i = 0; i < 8; i++) assert t.play(5, 30);
        t.now += 80 * MS;
        assert t.play(4, 30);
        t.output.setMuted(true);
        for (int i = 0; i < 24; i++) assert t.play(1, 30);
        t.output.setMuted(false);
        t.prime();
        assert !t.play(1, 45); // normal overload path
        t.prime();
        assert t.play(1, 30);
        assert !t.play(1, 30);
        assert t.output.summary().contains("audio_sync_trimmed_ms=10 ");
        assert t.output.summary().contains("audio_backlog_skips=1 ");
    }
}
