// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.util.function.BooleanSupplier;
import java.util.function.IntSupplier;
import java.util.function.LongSupplier;

/** One decoder thread per session. Never retain the JNI-owned interleaved PCM buffer. */
public final class FlashLinkAudioOutput {
    private static final int LIMIT_MS = 40;
    private static final int DEAD_OBJECT = -6; // AudioTrack.ERROR_DEAD_OBJECT (API 24)
    private static final long RETRY_NS = 500_000_000L;
    private static final int RAMP = 24; // 0.5 ms of 48 kHz PCM
    private static final int MIN_JUMP = 1024; // 1/32 of full scale

    public interface Writer {
        int write(short[] pcm, int offset, int length, boolean blocking);
    }

    private final Writer writer;
    private final int channels;
    private final BooleanSupplier rebuild;
    private final LongSupplier clock;
    private final IntSupplier playbackHead;
    private final FlashLinkPlaybackSync sync;
    private volatile long shortenedMs;
    private final short[] last, scratch;
    private int submittedFrames, lastRoute;
    private long lastBlockNs;
    private boolean gap, haveLast, quietBlock;
    private volatile int route; // Odd while muted. A mute/unmute pair also invalidates the old tail.
    private boolean boundaryTried, dead;
    private long lastAttemptNs;
    private volatile boolean stopped;
    private volatile int peakMs, skips, rescued, shortWrites, errors, rebuilds, failures, smoothed;
    private volatile long unwrittenFrames;

    public FlashLinkAudioOutput(int channels, Writer writer, BooleanSupplier rebuild) {
        this(channels, writer, rebuild, System::nanoTime);
    }

    FlashLinkAudioOutput(int channels, Writer writer, BooleanSupplier rebuild, LongSupplier clock) {
        this(channels, writer, rebuild, clock, null);
    }

    public FlashLinkAudioOutput(int channels, Writer writer, BooleanSupplier rebuild, LongSupplier clock,
                                IntSupplier playbackHead) {
        this(channels, writer, rebuild, clock, playbackHead, null);
    }

    public FlashLinkAudioOutput(int channels, Writer writer, BooleanSupplier rebuild, LongSupplier clock,
                                IntSupplier playbackHead, FlashLinkPlaybackSync sync) {
        this.sync = sync;
        this.channels = channels;
        this.writer = writer;
        this.rebuild = rebuild;
        this.clock = clock;
        this.playbackHead = playbackHead;
        last = new short[2 * channels];
        scratch = new short[480 * channels]; // Largest negotiated block, never queued.
    }

    public void stop() { stopped = true; }

    public void setMuted(boolean muted) {
        if ((route & 1) != (muted ? 1 : 0)) route++;
    }

    // Called only after locally discarding PCM. If the track has played
    // everything, the new waveform starts from silence, not the previous tail.
    private short[] resume(short[] pcm, long now, int currentRoute) {
        if (!haveLast || currentRoute != lastRoute || (currentRoute & 1) != 0 ||
                pcm.length < (RAMP + 1) * channels || pcm.length > scratch.length) return pcm;
        // Beyond two backlog windows treat the next onset as new audio.
        long elapsed = now - lastBlockNs;
        if (elapsed >= 2L * LIMIT_MS * 1_000_000L) return pcm;
        boolean drained;
        try {
            // Both counters wrap after 2^32 frames. Compare their low bits.
            drained = playbackHead != null && playbackHead.getAsInt() == submittedFrames;
        } catch (IllegalStateException unavailable) {
            return pcm;
        }
        if (!drained && elapsed >= LIMIT_MS * 1_000_000L) return pcm;
        boolean changed = false;
        for (int c = 0; c < channels; c++) {
            // Preserve genuine attacks after silence and ordinary signal slopes.
            if (last[c] == 0 && last[c + channels] == 0) continue;
            int start = drained ? 0 : last[c + channels];
            int jump = Math.abs(pcm[c] - start);
            if (jump < MIN_JUMP) continue;
            int slope = drained ? 0 : Math.abs(last[c] - start);
            for (int i = c; i < RAMP * channels; i += channels) {
                slope = Math.max(slope, Math.abs(pcm[i + channels] - pcm[i]));
            }
            if (jump <= 2 * slope) continue;
            if (!changed) System.arraycopy(pcm, 0, scratch, 0, pcm.length);
            changed = true;
            // Smoothstep has zero slope at both ends. Mix in place in the
            // working copy without inserting samples or retaining the JNI array.
            for (int frame = 0, i = c; frame < RAMP; frame++, i += channels) {
                int weight = frame * frame * (3 * RAMP - 2 * frame);
                scratch[i] = (short) (start + (long) (pcm[i] - start) * weight / (RAMP * RAMP * RAMP));
            }
        }
        return changed ? scratch : pcm;
    }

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

    private boolean shortenPause(short[] pcm, int pendingMs, long nowNs, int currentRoute) {
        if (sync == null) return false;
        boolean alreadyQuiet = quietBlock;
        quietBlock = false;
        if (gap || dead || !haveLast || currentRoute != lastRoute || playbackHead == null
                || pendingMs >= LIMIT_MS) {
            sync.resetAudio();
            return false;
        }
        int frames = pcm.length / channels;
        if (!sync.canShortenPause(nowNs, pendingMs, frames)) return false;
        // Inside a pause only. Even a single transient in a surround channel
        // must survive. Peak 32/32768 is about -60 dBFS.
        for (short value : pcm) if (Math.abs((int) value) > 32) return false;
        // Keep the entire first quiet block, including short pauses between
        // transients that happen to have ended on a zero crossing.
        quietBlock = true;
        if (!alreadyQuiet) return false;
        try {
            int queued = submittedFrames - playbackHead.getAsInt();
            if (queued < frames || queued > 48_000 || currentRoute != route) return false;
        } catch (IllegalStateException unavailable) {
            return false;
        }
        sync.resetAudio();
        shortenedMs += frames / 48;
        unwrittenFrames += frames;
        return true;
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
            gap = true;
            skips++;
            unwrittenFrames += pcm.length / channels;
            return;
        } else {
            boundaryTried = true;
        }

        // At most one tail write and one replacement per block. AudioTrack
        // offsets count interleaved shorts, even across a track change.
        long blockStartNs = clock.getAsLong();
        int currentRoute = route;
        if (shortenPause(pcm, pendingMs, blockStartNs, currentRoute)) return;
        short[] data = gap && !dead ? resume(pcm, blockStartNs, currentRoute) : pcm;
        int offset = 0;
        boolean replaced = false;
        while (!stopped) {
            if (dead) {
                if (behind || replaced || !recover(pendingMs, blockStartNs)) break;
                replaced = true;
            }
            boolean blocking = !behind && !replaced && offset == 0;
            if (currentRoute != route) data = pcm;
            int written = writer.write(data, offset, pcm.length - offset, blocking);
            if (stopped) return; // pause() may have interrupted the blocking write.
            if (written == DEAD_OBJECT) {
                errors++;
                dead = true;
                if (sync != null) sync.resetAudio();
                quietBlock = false;
                submittedFrames = 0;
                haveLast = false;
                data = pcm;
                continue;
            }
            if (written <= 0) {
                if (written < 0) haveLast = false;
                if (written < 0 || blocking) errors++;
                else if (behind && offset == 0) skips++;
                break;
            }
            boolean tail = offset != 0;
            if (!tail && data != pcm) smoothed++;
            submittedFrames += written / channels;
            offset += written;
            // A partially accepted block may also be followed by a gap.
            // Remember only samples actually accepted by this track.
            lastRoute = currentRoute;
            lastBlockNs = blockStartNs;
            haveLast = (currentRoute & 1) == 0 && written >= last.length;
            if (haveLast) System.arraycopy(data, offset - last.length, last, 0, last.length);
            if (offset == pcm.length) {
                gap = false;
                if (behind) rescued++;
                return;
            }
            if (tail) break;
            shortWrites++;
            // A blocking short write can consume the rest of this block's
            // budget. The immediate 40 ms probe never blocks.
            if (!behind && expired(pendingMs, clock.getAsLong() - blockStartNs)) break;
        }
        if (!stopped) {
            gap = true;
            unwrittenFrames += (pcm.length - offset) / channels;
        }
    }

    // Read at player teardown. These counters describe writes, not audible gaps.
    String summary() {
        return " audio_sync_trimmed_ms=" + shortenedMs + " audio_smoothed_splices=" + smoothed
                + " audio_track_rebuilds=" + rebuilds + " audio_rebuild_failures=" + failures
                + " audio_pending_peak_ms=" + peakMs + " audio_backlog_skips=" + skips
                + " audio_boundary_saved=" + rescued + " audio_short_writes=" + shortWrites
                + " audio_write_errors=" + errors + " audio_unwritten_frames=" + unwrittenFrames;
    }
}
