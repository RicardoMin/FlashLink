// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.util.function.BooleanSupplier;
import java.util.function.LongSupplier;

/** One decoder thread per session. Never retain the JNI-owned interleaved PCM buffer. */
public final class FlashLinkAudioOutput {
    private static final int LIMIT_MS = 40;
    private static final int DEAD_OBJECT = -6; // AudioTrack.ERROR_DEAD_OBJECT (API 24)
    private static final long RETRY_NS = 500_000_000L;

    public interface Writer {
        int write(short[] pcm, int offset, int length, boolean blocking);
    }

    private final Writer writer;
    private final int channels;
    private final BooleanSupplier rebuild;
    private final LongSupplier clock;
    private boolean draining, dead;
    private long lastAttemptNs;
    private volatile boolean stopped;
    private volatile int peakMs, skips, rescued, shortWrites, errors, rebuilds, failures;
    private volatile long unwrittenFrames;

    public FlashLinkAudioOutput(int channels, Writer writer, BooleanSupplier rebuild) {
        this(channels, writer, rebuild, System::nanoTime);
    }

    FlashLinkAudioOutput(int channels, Writer writer, BooleanSupplier rebuild, LongSupplier clock) {
        this.channels = channels;
        this.writer = writer;
        this.rebuild = rebuild;
        this.clock = clock;
    }

    public void stop() { stopped = true; }

    private boolean recover(int pendingMs, long blockStartNs) {
        if ((rebuilds != 0 || failures != 0) && clock.getAsLong() - lastAttemptNs < RETRY_NS) return false;
        boolean ready = rebuild.getAsBoolean();
        lastAttemptNs = clock.getAsLong();
        if (stopped) return false;
        if (!ready) {
            failures++;
            return false;
        }
        dead = false;
        rebuilds++;
        // Include time spent blocked on the old device before it reported the failure.
        return lastAttemptNs - blockStartNs < (LIMIT_MS - pendingMs) * 1_000_000L;
    }

    public void play(short[] pcm, int pendingMs) {
        if (stopped) return;
        if (pendingMs > peakMs) peakMs = pendingMs;
        // At the first 40 ms boundary a drained device may have room right
        // now. Never wait there, and discard stale blocks during a backlog.
        boolean behind = pendingMs >= LIMIT_MS;
        boolean skip = pendingMs > LIMIT_MS || (behind && (draining || dead));
        draining = behind;
        if (skip) {
            skips++;
            unwrittenFrames += pcm.length / channels;
            return;
        }

        // At most one tail write and one replacement per block. AudioTrack
        // offsets count interleaved shorts, even across a track change.
        long blockStartNs = clock.getAsLong();
        int offset = 0;
        boolean replaced = false;
        while (!stopped) {
            if (dead) {
                if (behind || replaced || !recover(pendingMs, blockStartNs)) break;
                replaced = true;
            }
            boolean blocking = !behind && !replaced && offset == 0;
            int written = writer.write(pcm, offset, pcm.length - offset, blocking);
            if (stopped) return; // pause() may have interrupted the blocking write.
            if (written == DEAD_OBJECT) {
                errors++;
                dead = true;
                continue;
            }
            if (written <= 0) {
                if (written < 0 || blocking) errors++;
                else if (behind && offset == 0) skips++;
                break;
            }
            boolean tail = offset != 0;
            offset += written;
            if (offset == pcm.length) {
                if (behind) rescued++;
                return;
            }
            if (tail) break;
            shortWrites++;
        }
        if (!stopped) unwrittenFrames += (pcm.length - offset) / channels;
    }

    // Read at player teardown. These counters describe writes, not audible gaps.
    String summary() {
        return " audio_track_rebuilds=" + rebuilds + " audio_rebuild_failures=" + failures
                + " audio_pending_peak_ms=" + peakMs + " audio_backlog_skips=" + skips
                + " audio_boundary_saved=" + rescued + " audio_short_writes=" + shortWrites
                + " audio_write_errors=" + errors + " audio_unwritten_frames=" + unwrittenFrames;
    }
}
