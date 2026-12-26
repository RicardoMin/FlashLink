// SPDX-License-Identifier: GPL-3.0-only
package com.limelight.binding.video;

/**
 * Two decoded buffers for balanced pacing. A frame carries the output size from
 * dequeue time, even if the decoder changes format before the next vsync.
 * Only the queue state is locked. Both callers release codec buffers outside it.
 */
public final class OutputFrameQueue {
    OutputFrameQueue() {}

    public static final class Stats {
        public final int evictions, skips;
        public final long maxWaitMs;

        private Stats(int evictions, int skips, long maxWaitNs) {
            this.evictions = evictions;
            this.skips = skips;
            this.maxWaitMs = maxWaitNs / 1_000_000L;
        }
    }

    // MediaCodec output indices are nonnegative. Keep the low 32 bits for width and height.
    static final long EMPTY = -1L;
    private long first = EMPTY;
    private long second = EMPTY;
    private long firstAt, secondAt;
    private long firstTimestampUs, secondTimestampUs;
    private int evictions, skips;
    private long maxWaitNs;

    // Only the display thread selects and submits frames. The producer
    // never touches its selection, even if it refills both slots meanwhile.
    private int skipped = -1;
    private long selectedTimestampUs;
    private int rate;
    private long lastVsync, lastSubmit, lastGap, nextDue, pendingDue;
    private boolean scheduled;

    static int index(long frame) {
        return (int) (frame >>> 32);
    }

    static int size(long frame) {
        return (int) frame;
    }

    int offer(int index, int size, long nowNs) {
        return offer(index, size, nowNs, 0);
    }

    /** Returns the index to release without rendering, or -1 if no frame was evicted. */
    synchronized int offer(int index, int size, long nowNs, long enqueueUs) {
        long frame = ((long) index << 32) | (size & 0xffffffffL);
        if (first == EMPTY) {
            first = frame;
            firstAt = nowNs;
            firstTimestampUs = enqueueUs;
            return -1;
        }

        int evicted = -1;
        if (second != EMPTY) {
            evicted = index(first);
            evictions++;
            maxWaitNs = Math.max(maxWaitNs, nowNs - firstAt);
            first = second;
            firstAt = secondAt;
            firstTimestampUs = secondTimestampUs;
        }
        second = frame;
        secondAt = nowNs;
        secondTimestampUs = enqueueUs;
        return evicted;
    }

    /**
     * At most one submission per vsync. Accumulate the target cadence rather
     * than rounding each frame interval up to a whole number of vsyncs
     * (otherwise a 60 fps stream runs at 45 fps on a 90 Hz display).
     * Only compare queue timestamps with nowNs, never with adjusted vsync.
     */
    synchronized long poll(long vsyncNs, long nowNs, int fps) {
        skipped = -1;
        selectedTimestampUs = 0;
        if (fps <= 0) return EMPTY;
        long period = 1_000_000_000L / fps;
        if (rate != fps || vsyncNs < lastVsync) scheduled = false;
        boolean stalled = scheduled && vsyncNs - lastVsync >= 2 * period;
        lastVsync = vsyncNs;
        rate = fps;
        if (first == EMPTY) return EMPTY;
        long age = Math.max(0, nowNs - firstAt);
        long late = vsyncNs - nextDue;
        if (scheduled) {
            long gap = vsyncNs - lastSubmit;
            if (late < -period / 5 || gap <= period / 2) return EMPTY;
            // At 119.88 Hz, always waiting two ticks for 60 fps builds up
            // a full frame of delay every ~17 s. Permit one shorter interval
            // only after a regular pair of ticks and with a frame already
            // waiting. A missed tick must not cause a 3-tick / 1-tick pair.
            if (gap < period / 2 + period / 200 && (late < 0 || age < period / 4
                    || lastGap <= period || lastGap > period + period / 100)) return EMPTY;
        }

        // Carry only the portion of a late tick spent waiting for display.
        // Catching up for decode jitter would rush the next frame and
        // leave a longer gap after it. Restart after a stall or idle screen.
        pendingDue = vsyncNs + period;
        if (scheduled && !stalled && late > 0 && late < period) {
            pendingDue -= Math.min(late, age);
        }
        maxWaitNs = Math.max(maxWaitNs, age);
        // Keep the extra frame for ordinary jitter. After a missed callback
        // prefer a newer decoded frame, but always show a lone static frame.
        if (second != EMPTY && age >= (stalled ? period : 2 * period)) {
            skipped = index(first);
            skips++;
            first = second;
            firstTimestampUs = secondTimestampUs;
            second = EMPTY;
        }
        long frame = first;
        selectedTimestampUs = firstTimestampUs;
        first = second;
        firstAt = secondAt;
        firstTimestampUs = secondTimestampUs;
        second = EMPTY;
        return frame;
    }

    /** Display thread only, after poll and before its next callback. */
    int skippedIndex() { return skipped; }

    long selectedTimestampUs() { return selectedTimestampUs; }

    void submitted() {
        lastGap = scheduled ? lastVsync - lastSubmit : 0;
        lastSubmit = lastVsync;
        nextDue = pendingDue;
        scheduled = true;
    }

    synchronized Stats stats() {
        return new Stats(evictions, skips, maxWaitNs);
    }

    // During codec recovery all previously issued buffer indices become invalid.
    synchronized void clear() {
        first = second = EMPTY;
        skipped = -1;
        selectedTimestampUs = 0;
        scheduled = false;
        rate = 0;
    }
}
