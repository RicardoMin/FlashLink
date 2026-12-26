// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

/**
 * Local queue skew only. There is no common sender timestamp on the two Java
 * callbacks. Never delay video, stretch speech or infer sync from a static screen.
 */
public final class FlashLinkPlaybackSync {
    private static final long MS = 1_000_000L;
    private volatile long freshVideoNs;
    private volatile int generation;
    private int observed;
    private long sinceNs, lastNs; // audio decoder thread only

    // Codec PTS is the local enqueue time, not a host capture time. Only
    // count a successful surface submission, including balanced queue wait.
    public void submitted(long enqueueUs, long nowNs) {
        long ageUs = nowNs / 1000 - enqueueUs;
        if (enqueueUs > 0 && ageUs >= 0 && ageUs <= 15_000) freshVideoNs = nowNs;
        else invalidateVideo();
    }

    public void invalidateVideo() {
        freshVideoNs = 0;
        generation++;
    }

    void resetAudio() {
        sinceNs = 0;
    }

    boolean canShortenPause(long nowNs, int pendingMs, int frames) {
        long videoNs = freshVideoNs;
        int current = generation;
        // Recovery and another submission can both occur during a blocking write.
        if (observed != current) {
            observed = current;
            resetAudio();
        }
        // Pending excludes the current block. Leave at least 15 ms behind
        // the next block, even if the decoder immediately consumes it.
        if ((frames != 240 && frames != 480) || pendingMs < 15 + frames / 48
                || videoNs == 0 || nowNs < videoNs || nowNs - videoNs > 50 * MS) {
            resetAudio();
            return false;
        }
        // AudioTrack can wake the writer in batches (e.g. a 2,132-frame
        // device minimum is 44.4 ms). A single stall must never qualify.
        if (sinceNs == 0 || nowNs < lastNs || nowNs - lastNs >= 80 * MS) sinceNs = nowNs;
        lastNs = nowNs;
        return nowNs - sinceNs >= 80 * MS;
    }
}
