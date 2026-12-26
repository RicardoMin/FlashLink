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
    private int evictions, skips;
    private long maxWaitNs;

    // Only the display thread selects and submits frames. The producer
    // never touches its selection, even if it refills both slots meanwhile.
    private int skipped = -1;
    private int rate;
    private long lastVsync, lastSubmit, nextDue, pendingDue;
    private boolean scheduled;

    static int index(long frame) {
        return (int) (frame >>> 32);
    }

    static int size(long frame) {
        return (int) frame;
    }

    /** Returns the index to release without rendering, or -1 if no frame was evicted. */
    synchronized int offer(int index, int size, long nowNs) {
        long frame = ((long) index << 32) | (size & 0xffffffffL);
        if (first == EMPTY) {
            first = frame;
            firstAt = nowNs;
            return -1;
        }

        int evicted = -1;
        if (second != EMPTY) {
            evicted = index(first);
            evictions++;
            maxWaitNs = Math.max(maxWaitNs, nowNs - firstAt);
            first = second;
            firstAt = secondAt;
        }
        second = frame;
        secondAt = nowNs;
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
        if (fps <= 0) return EMPTY;
        long period = 1_000_000_000L / fps;
        if (rate != fps || vsyncNs < lastVsync) scheduled = false;
        boolean stalled = scheduled && vsyncNs - lastVsync >= 2 * period;
        lastVsync = vsyncNs;
        rate = fps;
        if (first == EMPTY) return EMPTY;
        // Keep the 20% early tolerance, but never bunch two submissions
        // within half a frame (allow 1% drift, e.g. 60 fps on 119.88 Hz).
        if (scheduled && (vsyncNs < nextDue - period / 5
                || vsyncNs - lastSubmit < period / 2 + period / 200)) return EMPTY;

        // Carry a late vsync's fractional delay, but never penalize an
        // early submission or try to catch up after a stall or idle screen.
        boolean restart = !scheduled || stalled || vsyncNs - nextDue >= period;
        pendingDue = (restart ? vsyncNs : Math.min(vsyncNs, nextDue)) + period;
        long age = nowNs - firstAt;
        maxWaitNs = Math.max(maxWaitNs, age);
        // Keep the extra frame for ordinary jitter. After a missed callback
        // prefer a newer decoded frame, but always show a lone static frame.
        if (second != EMPTY && age >= (stalled ? period : 2 * period)) {
            skipped = index(first);
            skips++;
            first = second;
            second = EMPTY;
        }
        long frame = first;
        first = second;
        firstAt = secondAt;
        second = EMPTY;
        return frame;
    }

    /** Display thread only, after poll and before its next callback. */
    int skippedIndex() { return skipped; }

    void submitted() {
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
        scheduled = false;
        rate = 0;
    }
}
