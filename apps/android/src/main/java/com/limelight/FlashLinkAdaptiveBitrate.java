// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

/** One stream, on the UI thread. All rates are total stream budgets in kbps. */
final class FlashLinkAdaptiveBitrate {
    private static final int MIN_KBPS = 500;
    private static final long MAX_GAP_MS = 2500;
    private static final long COOLDOWN_MS = 4000;
    private static final long REJECT_BACKOFF_MS = 30000;
    private static final int RECOVERY_WINDOWS = 8;
    private static final int FAST_WINDOWS = 5;
    private static final long PROBE_FAILURE_MS = 15000;
    private static final long GAP_BACKOFF_MS = 30000;
    private static final long RETRY_MS = 16000;
    // A smaller cut gets back to the known rate sooner. Do not spend that
    // time repeatedly testing the same ceiling.
    private static final long HIGH_RATE_RETRY_MS = 48000;

    private final FlashLinkLiveSetting bitrate;
    private boolean enabled, awaitingRecovery;
    private int ceilingKbps, pendingKbps, confirmedKbps;
    private long rttMs = -1, minRttMs = Long.MAX_VALUE, rttAt;
    private long cleanMinRttMs;
    private int cleanRtts;
    private long lastWindowAt, nextChangeAt;
    private int congested, healthy, mildLoss, loaded;
    private final FlashLinkStreamMetrics.VideoWindow[] recent =
            new FlashLinkStreamMetrics.VideoWindow[RECOVERY_WINDOWS];
    private int measuredWindows;
    // The in-flight request keeps its origin through a lost reply and verification.
    private enum Change { LOSS_CUT, PROBE_CUT, RTT_CUT, CLEAN_RISE, GAP_RISE, RISE }
    private Change pendingChange;
    private long requestedAt, appliedAt, gapBackoffUntil, retryDelay;
    private long widenedUntil, extraRetryMs;
    private int probeFrom, stableKbps, failedKbps, cleanRises;
    private long beforeProbeKbps;
    private boolean gapProbe, recoveringLoss;
    private int rises, cuts, reversals;

    FlashLinkAdaptiveBitrate(FlashLinkLiveSetting bitrate) {
        this.bitrate = bitrate;
    }

    void configure(boolean enabled, int ceilingKbps) {
        this.enabled = enabled;
        this.ceilingKbps = ceilingKbps;
        awaitingRecovery = false;
        clearRecovery();
        resetWindows();
    }

    private void clearRecovery() {
        pendingChange = null;
        gapBackoffUntil = 0;
        widenedUntil = 0;
        probeFrom = stableKbps = failedKbps = cleanRises = 0;
        recoveringLoss = false;
    }

    // Start from the persisted ceiling, including edits saved while the
    // host was unavailable. A new live SET still needs its own acknowledgement.
    void edit(boolean enabled, int savedKbps) {
        if (bitrate.state() == FlashLinkLiveSetting.State.UNKNOWN) {
            bitrate.supersedeUnconfirmed();
            pendingKbps = 0;
        }
        configure(enabled, savedKbps);
    }

    boolean enabled() { return enabled; }
    int ceiling() { return ceilingKbps; }
    int pending() { return pendingKbps; }
    int confirmed() { return confirmedKbps; }
    int rises() { return rises; }
    int cuts() { return cuts; }
    int reversals() { return reversals; }

    void resetWindows() {
        cleanRises = 0;
        resetSamples();
    }

    private void resetSamples() {
        congested = healthy = mildLoss = loaded = cleanRtts = measuredWindows = 0;
    }

    void updateRtt(long now, long packedRtt) {
        rttAt = now;
        rttMs = FlashLinkStreamMetrics.unpackRtt(packedRtt);
        if (rttMs >= 0) minRttMs = Math.min(minRttMs, rttMs);
    }

    // Return true for every callback belonging to an automatic SET, even if
    // the user has since disabled auto. UNKNOWN can be verified much later
    // when the user next opens the editor. Keep its origin until then.
    boolean onResult(long now, FlashLinkLiveSetting.Result result, int value) {
        boolean automatic = pendingKbps != 0;
        if (result == FlashLinkLiveSetting.Result.APPLIED) {
            // A limited rollback must not mask fresh queueing if capacity
            // keeps falling. A full cut still suppresses RTT-only repeats.
            awaitingRecovery = automatic && pendingChange != null && pendingChange != Change.PROBE_CUT
                    && value < confirmedKbps;
            if (automatic && pendingChange != null) confirmedChange(now, value);
            else clearRecovery();
            appliedAt = now;
        } else {
            cleanRises = 0;
            if (pendingChange == Change.CLEAN_RISE) pendingChange = Change.RISE;
            if (!automatic || (value > 0 && value != confirmedKbps)) clearRecovery();
        }
        if (value > 0) confirmedKbps = value;
        resetSamples();
        if (result != FlashLinkLiveSetting.Result.CURRENT) {
            boolean applied = result == FlashLinkLiveSetting.Result.APPLIED;
            if (applied && !automatic) ceilingKbps = value;
            nextChangeAt = now + (applied ? COOLDOWN_MS : REJECT_BACKOFF_MS);
            if (bitrate.state() != FlashLinkLiveSetting.State.UNKNOWN) {
                pendingKbps = 0;
                pendingChange = null;
            }
        }
        return automatic;
    }

    // A probe starts when the host confirms it. Charge a reversal only after
    // the subsequent cut succeeds, even if either ACK required verification.
    private void confirmedChange(long now, int value) {
        if (value > confirmedKbps) {
            rises++;
            probeFrom = confirmedKbps;
            gapProbe = pendingChange == Change.GAP_RISE;
            if (value - confirmedKbps > Math.max(250, ceilingKbps / 20)) {
                // A 1.5-step rise saves half a normal probe interval. If the
                // link fails soon, spend that time at the last working rate.
                if (now > widenedUntil) extraRetryMs = 0;
                extraRetryMs = Math.min(RETRY_MS, extraRetryMs + FAST_WINDOWS * 500L);
                widenedUntil = now + PROBE_FAILURE_MS;
            }
            cleanRises = pendingChange == Change.CLEAN_RISE ? Math.min(2, cleanRises + 1) : 0;
            return;
        }
        cuts++;
        boolean reversed = probeFrom > 0 && requestedAt - appliedAt <= PROBE_FAILURE_MS;
        if (reversed) {
            reversals++;
            if (pendingChange == Change.PROBE_CUT) retryDelay = HIGH_RATE_RETRY_MS;
            else if (failedKbps != 0) retryDelay = 2 * RETRY_MS;
            else retryDelay = RETRY_MS + (requestedAt <= widenedUntil ? extraRetryMs : 0);
            stableKbps = probeFrom;
            failedKbps = confirmedKbps;
            if (gapProbe) gapBackoffUntil = now + GAP_BACKOFF_MS;
        }
        widenedUntil = 0;
        probeFrom = 0;
        cleanRises = 0;
        recoveringLoss = pendingChange == Change.LOSS_CUT || pendingChange == Change.PROBE_CUT
                || (reversed && recoveringLoss);
    }

    private int probeTarget(long now, boolean fast) {
        // Raise the step from 5% to 7.5% of the ceiling only where it still
        // fits the 20% growth cap and stays out of the high-rate probe range.
        int widerStep = ceilingKbps * 3 / 40;
        boolean widen = fast && loaded >= FAST_WINDOWS && failedKbps == 0
                && widerStep <= confirmedKbps / 5
                && (confirmedKbps + widerStep) * 4 <= ceilingKbps * 3;
        int limit = widen ? widerStep : ceilingKbps / 20;
        int step = Math.max(250, Math.min(limit, confirmedKbps / 5));
        if (failedKbps == 0) return confirmedKbps + step;
        // Restore up to the previous stable rate normally. Only slow down
        // the crossing that failed, never emergency cuts or relay decisions.
        if (confirmedKbps < stableKbps) return Math.min(stableKbps, confirmedKbps + step);
        if (confirmedKbps == stableKbps && now - appliedAt < retryDelay) return confirmedKbps;
        // Limit relative growth to 10% without halving an already small step near the ceiling.
        int retryStep = Math.max(250, confirmedKbps / 10);
        return Math.min(failedKbps, confirmedKbps + Math.min(step, retryStep));
    }

    // A route change can invalidate the session minimum. Use the low end
    // of a run of independent, loss-free samples to learn the new path.
    private void observePath(boolean clean, boolean newRtt) {
        if (!clean) {
            cleanRtts = 0;
        } else if (newRtt) {
            cleanMinRttMs = cleanRtts == 0 ? rttMs : Math.min(cleanMinRttMs, rttMs);
            if (++cleanRtts >= RECOVERY_WINDOWS) {
                minRttMs = cleanMinRttMs;
                cleanRtts = 0;
            }
        }
    }

    // An isolated missing frame every seven seconds would otherwise prevent
    // recovery forever. Require independent low RTTs and two clean windows
    // after the gap. Never relax the loss-free rule for learning a path.
    private boolean isolatedGap(FlashLinkStreamMetrics.VideoWindow window, boolean measured) {
        if (!measured || window.lost > 1) {
            measuredWindows = 0;
            return false;
        }
        recent[measuredWindows++ % RECOVERY_WINDOWS] = window;
        if (measuredWindows < RECOVERY_WINDOWS || healthy < 2) return false;
        long received = 0;
        int gaps = 0;
        for (FlashLinkStreamMetrics.VideoWindow sample : recent) {
            received += sample.received;
            gaps += sample.lost;
        }
        return gaps == 1 && received + gaps >= 200; // At most 0.5% of expected frames.
    }

    // Called once per completed decoder window. A timer or a latched POOR
    // notification must never count the same loss burst twice.
    int onWindow(long now, FlashLinkStreamMetrics.VideoWindow window, int fps, boolean poor, boolean busy) {
        // A sample may have arrived while the encoder change was still in flight.
        boolean newRtt = rttAt > lastWindowAt && rttAt > appliedAt;
        if (now - lastWindowAt > MAX_GAP_MS) resetWindows();
        lastWindowAt = now;
        if (busy || bitrate.state() != FlashLinkLiveSetting.State.READY || confirmedKbps == 0
                || window.durationMs < 1000 || window.durationMs > MAX_GAP_MS
                || window.received <= 0 || window.lost < 0) {
            resetWindows();
            return 0;
        }

        // Use frame number gaps, not a low render rate, as evidence of loss.
        // Queueing is relative to this path's RTT, not an absolute WAN limit.
        boolean fresh = rttMs >= 0 && now >= rttAt && now - rttAt <= MAX_GAP_MS;
        boolean loss = window.lost >= (poor ? 1 : 2)
                && window.lost * 100L >= (window.received + (long)window.lost) * 5;
        boolean active = window.videoKbps >= confirmedKbps / 8 && window.received >= Math.min(5, fps);
        boolean slowDecoder = window.decodeMs * fps > window.received * 1000L
                || window.rendered * 2L < window.received;
        boolean smooth = fresh && !poor && active && !slowDecoder;
        observePath(smooth && window.lost == 0, newRtt);
        boolean queued = fresh && newRtt && rttMs - minRttMs >= Math.max(40, minRttMs / 2);

        // A full local decoder queue can also cause frame number gaps.
        // Require corroboration in that case, and never count an RTT spike twice.
        // After a full cut, another cut requires frame loss until recovery.
        boolean pressure = (loss && (!slowDecoder || poor || queued))
                || (!awaitingRecovery && queued && active && !slowDecoder);
        boolean stable = smooth && rttMs - minRttMs <= Math.max(15, minRttMs / 4);
        congested = pressure ? congested + 1 : 0;
        healthy = stable && window.lost == 0 ? healthy + 1 : 0;
        boolean measured = stable && newRtt && fps > 0 && window.decodeMs >= 0;
        // A successful SET alone says nothing about demand. Require more
        // video than before the probe, high utilization and timely display.
        loaded = measured && window.lost == 0 && window.rendered * 10L >= window.received * 9L
                && window.videoKbps * 3 >= confirmedKbps * 2L && window.videoKbps > beforeProbeKbps
                ? loaded + 1 : 0;
        // Only ease a cut if the last two windows still delivered most of
        // the pre-probe payload. A larger drop can mean capacity collapsed.
        mildLoss = loss && measured && window.lost * 5L < window.received + (long) window.lost
                && window.videoKbps * 5 >= beforeProbeKbps * 4 ? mildLoss + 1 : 0;
        boolean viaGap = isolatedGap(window, measured) && now >= gapBackoffUntil;
        // A late ACK can leave the first window without a post-ACK RTT. That
        // restarts measuredWindows, but does not invalidate previous rises.
        if (!stable || window.lost != 0) cleanRises = 0;
        boolean recovered = healthy >= RECOVERY_WINDOWS || viaGap;
        // Only speed up a loss recovery after two confirmed, clean rises.
        // Require the full observation period at the rate that failed.
        boolean fast = recoveringLoss && cleanRises >= 2 && confirmedKbps != failedKbps;
        if (failedKbps != 0 && confirmedKbps >= failedKbps && recovered)
            failedKbps = 0;
        int required = fast ? FAST_WINDOWS : RECOVERY_WINDOWS;
        boolean clean = measuredWindows >= FAST_WINDOWS && healthy >= required;
        if (healthy >= RECOVERY_WINDOWS) awaitingRecovery = false;
        if (now < nextChangeAt) return 0;

        int target;
        Change change;
        if (congested >= 2) {
            target = Math.max(MIN_KBPS, confirmedKbps * 3 / 5);
            change = loss ? Change.LOSS_CUT : Change.RTT_CUT;
            if (mildLoss >= 2 && !gapProbe && probeFrom * 4 >= ceilingKbps * 3
                    && now - appliedAt <= PROBE_FAILURE_MS && probeFrom * 9 / 10 > target) {
                target = probeFrom * 9 / 10;
                change = Change.PROBE_CUT;
            }
        } else if ((recovered || clean) && confirmedKbps < ceilingKbps) {
            target = probeTarget(now, fast);
            change = viaGap ? Change.GAP_RISE : clean ? Change.CLEAN_RISE : Change.RISE;
        } else {
            return 0;
        }
        target = Math.min(ceilingKbps, target);
        if (target == confirmedKbps || !FlashLinkLiveSetting.Kind.BITRATE.valid(target)) return 0;
        resetSamples();
        // Fixed mode records recommendations only. Never go through the
        // editor's multi-setting transaction or its virtual display action.
        if (enabled && bitrate.set(target)) {
            pendingKbps = target;
            requestedAt = now;
            pendingChange = change;
            if (target > confirmedKbps) beforeProbeKbps = window.videoKbps;
        }
        return target;
    }
}
