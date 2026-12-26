// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

/** One AudioTrack, one decoder thread. Never retain the JNI-owned interleaved PCM buffer. */
public final class FlashLinkAudioOutput {
    private static final int LIMIT_MS = 40;

    public interface Writer {
        int write(short[] pcm, int offset, int length, boolean blocking);
    }

    private final Writer writer;
    private final int channels;
    private boolean draining;
    private volatile boolean stopped;
    private volatile int peakMs, skips, rescued, shortWrites, errors;
    private volatile long unwrittenFrames;

    public FlashLinkAudioOutput(int channels, Writer writer) {
        this.channels = channels;
        this.writer = writer;
    }

    public void stop() { stopped = true; }

    public void play(short[] pcm, int pendingMs) {
        if (stopped) return;
        if (pendingMs > peakMs) peakMs = pendingMs;
        // At the first 40 ms boundary a drained device may have room right
        // now. Never wait there, and discard stale blocks during a backlog.
        boolean behind = pendingMs >= LIMIT_MS;
        boolean skip = pendingMs > LIMIT_MS || (behind && draining);
        draining = behind;
        if (skip) {
            skips++;
            unwrittenFrames += pcm.length / channels;
            return;
        }

        int written = writer.write(pcm, 0, pcm.length, !behind);
        if (stopped) return; // pause() may have interrupted the blocking write.
        if (written == pcm.length) {
            if (behind) rescued++;
            return;
        }
        if (written <= 0) {
            if (written == 0 && behind) skips++;
            else errors++;
            unwrittenFrames += pcm.length / channels;
            return;
        }

        // AudioTrack counts shorts, not bytes or sample frames. Retry only
        // the tail, once, without blocking or replaying any accepted samples.
        shortWrites++;
        int remaining = pcm.length - written;
        int extra = writer.write(pcm, written, remaining, false);
        if (stopped) return;
        if (extra < 0) errors++;
        unwrittenFrames += (remaining - Math.max(0, extra)) / channels;
        if (behind && extra == remaining) rescued++;
    }

    // Read at player teardown. These counters describe writes, not audible gaps.
    String summary() {
        return " audio_pending_peak_ms=" + peakMs + " audio_backlog_skips=" + skips
                + " audio_boundary_saved=" + rescued + " audio_short_writes=" + shortWrites
                + " audio_write_errors=" + errors + " audio_unwritten_frames=" + unwrittenFrames;
    }
}
