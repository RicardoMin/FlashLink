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
    private boolean boundaryTried, dead;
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

    private static boolean expired(int pendingMs, long elapsedNs) {
        return elapsedNs >= (LIMIT_MS - pendingMs) * 1_000_000L;
    }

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
        return !expired(pendingMs, lastAttemptNs - blockStartNs);
    }

    public void play(short[] pcm, int pendingMs) {
        if (stopped) return;
        if (pendingMs > peakMs) peakMs = pendingMs;
        // A burst can jump straight past 40 ms. Discarding older packets
        // must not spend the one nonblocking attempt when we reach 40 ms.
        boolean behind = pendingMs >= LIMIT_MS;
        if (!behind) {
            boundaryTried = false;
        } else if (pendingMs > LIMIT_MS || boundaryTried || dead) {
            skips++;
            unwrittenFrames += pcm.length / channels;
            return;
        } else {
            boundaryTried = true;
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
            // A blocking short write can consume the rest of this block's
            // budget. The immediate 40 ms probe never blocks.
            if (!behind && expired(pendingMs, clock.getAsLong() - blockStartNs)) break;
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
