// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import com.limelight.FlashLinkStreamMetrics.VideoWindow;

/** Deterministic decoder windows and real live-setting transactions, without an Activity or badge. */
public final class FlashLinkAdaptiveBitrateTest {
    private static final class Session implements FlashLinkLiveSetting.Listener {
        final FlashLinkLiveSetting live = new FlashLinkLiveSetting(FlashLinkLiveSetting.Kind.BITRATE, this);
        final FlashLinkAdaptiveBitrate auto = new FlashLinkAdaptiveBitrate(live);
        final FlashLinkReconnect.RelayHealth health = new FlashLinkReconnect.RelayHealth();
        int id, target, sets, saved;
        long now;

        Session(int ceiling, boolean enabled) {
            saved = ceiling;
            auto.configure(enabled, ceiling);
            live.probe();
        }

        @Override public void send(int id, int value) {
            this.id = id;
            target = value;
            if (value != 0) sets++;
        }

        @Override public void result(FlashLinkLiveSetting.Result result, int value) {
            boolean temporary = auto.onResult(now, result, value);
            if (temporary) health.automaticResult(now);
            if (temporary && result == FlashLinkLiveSetting.Result.UNCONFIRMED) live.automaticUnknown(now);
            if (result == FlashLinkLiveSetting.Result.APPLIED && !temporary) saved = value;
        }

        void confirm(int kbps) { live.response(id, 0, kbps); }

        int window(int rtt, int lost, boolean busy) {
            now += 1000;
            auto.updateRtt(now, rtt < 0 ? -1 : (long)rtt << 32);
            int received = 60 - lost;
            VideoWindow video = new VideoWindow(1000, received, received, lost,
                    received * 3L, auto.confirmed() * 1000L / 16);
            return auto.onWindow(now, video, 60, false, busy);
        }

        int loss() { return window(30, 10, false); }
        int good() { return window(30, 0, false); }

        boolean direct(int second, int lost, boolean busy, boolean eligible) {
            now = second * 1000L;
            VideoWindow video = new VideoWindow(1000, 60 - lost, 59 - lost, lost, 120, 200000);
            return health.onWindow(now, video, 60, true, busy, eligible, live, auto);
        }

        boolean severe(int second) { return direct(second, 12, false, true); }
    }

    private static void adaptBeforeRelay() {
        // First try two real bitrate SETs. A reply just after a window
        // boundary leaves the following window partly at the previous rate.
        for (int delay : new int[]{0, 50}) {
            Session s = new Session(20000, true);
            s.confirm(20000);
            int secondCut = delay == 0 ? 6 : 7;
            for (int second = 1; second <= secondCut + 2; second++) {
                assert s.severe(second) == (second == secondCut + 2);
                if (second == 2 || second == secondCut) {
                    assert s.auto.pending() == (second == 2 ? 12000 : 7200);
                    s.now += delay;
                    s.confirm(s.target);
                }
            }
            assert s.sets == 2 && s.auto.confirmed() == 7200 && s.saved == 20000;
        }

        Session recovered = new Session(20000, true);
        recovered.confirm(20000);
        for (int i = 1; i <= 7; i++) {
            assert !recovered.severe(i);
            if (recovered.live.waiting()) recovered.confirm(recovered.target);
        }
        // Even a latched POOR edge cannot override recovery after a cut.
        assert !recovered.direct(8, 0, false, true);
        for (int i = 9; i <= 15; i++) {
            assert !recovered.severe(i);
            if (recovered.live.waiting()) recovered.confirm(recovered.target);
        }
    }

    private static void settleBeforeRelay() {
        for (boolean timedOut : new boolean[]{false, true}) {
            Session s = new Session(20000, true);
            s.confirm(20000);
            for (int i = 1; i <= 8; i++) {
                assert !s.severe(i);
                if (i == 2) s.confirm(12000);
            }
            assert s.auto.pending() == 7200 && s.live.state() == FlashLinkLiveSetting.State.SETTING;
            s.live.timeout(s.id);
            assert s.live.state() == FlashLinkLiveSetting.State.VERIFYING;
            assert !s.severe(9);
            s.now += 500;
            if (timedOut) {
                s.live.timeout(s.id);
                assert s.live.state() == FlashLinkLiveSetting.State.UNKNOWN && s.auto.pending() == 7200;
            } else s.confirm(7200);
            assert !s.severe(10);
            assert s.severe(11);
            assert s.sets == 2 && s.saved == 20000;
        }
    }

    private static void relayGuards() {
        Session fixed = new Session(20000, false);
        fixed.confirm(20000);
        for (int i = 1; i <= 7; i++) assert !fixed.severe(i);
        assert fixed.live.set(10000);
        assert !fixed.severe(8);
        fixed.confirm(10000);
        for (int i = 9; i <= 15; i++) assert !fixed.severe(i);
        assert !fixed.direct(16, 12, true, true); // Busy with a non-bitrate setting.
        for (int i = 17; i <= 23; i++) assert !fixed.severe(i);
        assert !fixed.direct(24, 12, false, false); // No longer eligible.
        for (int i = 25; i <= 32; i++) assert fixed.severe(i) == (i == 32);
        assert fixed.sets == 1 && fixed.saved == 10000;

        Session local = new Session(20000, true);
        local.confirm(20000);
        for (int i = 1; i <= 10; i++) {
            assert !local.direct(i, 12, false, false);
            if (local.live.waiting()) local.confirm(local.target);
        }
        assert local.sets == 3; // Unchanged adaptation without personal TURN.
    }

    private static void sustainedOverloadAndRecovery() {
        Session s = new Session(40000, true);
        s.confirm(40000);
        assert s.loss() == 0;
        assert s.good() == 0; // A spike does not count towards the next burst.
        assert s.loss() == 0;
        assert s.loss() == 24000;
        assert s.auto.pending() == 24000 && s.auto.confirmed() == 40000;
        assert s.loss() == 0 && s.loss() == 0 && s.sets == 1;
        s.confirm(24000);
        assert s.auto.pending() == 0 && s.auto.confirmed() == 24000;
        for (int target : new int[]{14400, 8640}) {
            for (int i = 0; i < 3; i++) assert s.loss() == 0;
            assert s.loss() == target;
            s.confirm(target);
        }
        for (int i = 0; i < 7; i++) assert s.good() == 0;
        assert s.loss() == 0; // Restart the longer recovery interval.
        int current = 8640;
        while (current < 40000) {
            int required = s.auto.rises() < 2 ? 8 : 5;
            for (int i = 1; i < required; i++) assert s.good() == 0;
            int probe = s.good();
            assert probe > current && probe <= current + 2000 && probe <= 40000;
            s.confirm(probe);
            current = probe;
        }
        for (int i = 0; i < 10; i++) assert s.good() == 0;
        assert s.saved == 40000 && s.auto.ceiling() == 40000;

        Session low = new Session(750, true);
        low.confirm(750);
        assert low.loss() == 0 && low.loss() == 500;
        low.confirm(500);
        for (int i = 0; i < 10; i++) assert low.loss() == 0;
        assert low.saved == 750;
    }

    // Replay the same 12 seconds of overload, followed by 180 seconds of
    // motion. Replies arrive 50 ms after each window, not on its boundary.
    private static void recoveryTrace(int gapEvery, int firstRise, int fullRate) {
        Session s = new Session(40000, true);
        s.confirm(40000);
        for (int second = -11; second <= 180; second++) {
            s.now = (second + 11) * 1000L;
            int gaps = second <= 0 ? 10 : gapEvery > 0 && second % gapEvery == 0 ? 1 : 0;
            int target = s.window(30, gaps, false);
            if (target != 0) {
                assert s.auto.pending() == target;
                s.now += 50;
                s.confirm(target);
            }
            if (second >= 0) {
                int current = s.auto.confirmed();
                assert second < firstRise ? current == 8640 : current > 8640;
                assert (current == 40000) == (second >= fullRate);
            }
        }
        assert s.saved == 40000 && s.auto.ceiling() == 40000;
    }

    private static Session beforeProbe() {
        Session s = new Session(40000, true);
        s.confirm(8640);
        assert s.window(30, 1, false) == 0;
        for (int i = 0; i < 6; i++) assert s.good() == 0;
        return s;
    }

    private static void isolatedGapRecovery() {
        recoveryTrace(0, 8, 86);
        recoveryTrace(9, 8, 137);
        recoveryTrace(7, 9, 135);
        recoveryTrace(4, Integer.MAX_VALUE, Integer.MAX_VALUE);

        assert beforeProbe().window(30, 0, true) == 0;
        assert beforeProbe().window(55, 0, false) == 0; // Above the stable RTT margin.
        Session s = beforeProbe();
        VideoWindow motion = new VideoWindow(1000, 60, 60, 0, 120, 500000);
        assert s.auto.onWindow(s.now + 1000, motion, 60, false, false) == 0; // Reused RTT.
        s = beforeProbe();
        s.now += 3000;
        assert s.good() == 0; // An interruption invalidates the entire history.
        s = beforeProbe();
        s.now += 1000;
        s.auto.updateRtt(s.now, 30L << 32);
        assert s.auto.onWindow(s.now, motion, 60, true, false) == 0;
        s = beforeProbe();
        s.now += 1000;
        s.auto.updateRtt(s.now, 30L << 32);
        VideoWindow slow = new VideoWindow(1000, 60, 60, 0, 1200, 500000);
        assert s.auto.onWindow(s.now, slow, 60, false, false) == 0;

        // One gap among 192 frames exceeds 0.5%, one among 200 does not.
        for (int fps : new int[]{24, 25}) {
            s = new Session(40000, true);
            s.confirm(8640);
            for (int i = 1; i <= 8; i++) {
                s.now += 1000;
                s.auto.updateRtt(s.now, 30L << 32);
                int lost = i == 1 ? 1 : 0;
                VideoWindow sample = new VideoWindow(1000, fps - lost, fps - lost, lost, 100, 500000);
                int target = s.auto.onWindow(s.now, sample, fps, false, false);
                assert target == (fps == 25 && i == 8 ? 10368 : 0);
            }
        }
    }

    private static void failedGapProbe() {
        for (boolean clean : new boolean[]{true, false}) {
            Session s = beforeProbe();
            assert s.good() == 10368;
            s.confirm(10368);
            // A persistent bottleneck reverses this probe at the normal cooldown.
            for (int i = 1; i <= 3; i++) assert s.loss() == 0;
            assert s.loss() == 6220;
            s.confirm(6220);
            int retry = clean ? 8 : 30;
            for (int i = 1; i <= retry; i++) {
                int target = s.window(30, !clean && i % 7 == 0 ? 1 : 0, false);
                assert target == (i == retry ? 7464 : 0);
            }
        }
    }

    private static void rise(Session s, int seconds, int target) {
        for (int i = 1; i < seconds; i++) assert s.good() == 0;
        assert s.good() == target;
        s.confirm(target);
    }

    private static Session accelerated() {
        Session s = new Session(40000, true);
        s.confirm(14400);
        assert s.loss() == 0 && s.loss() == 8640;
        s.confirm(8640);
        rise(s, 8, 10368);
        rise(s, 8, 12368);
        return s;
    }

    private static void accelerationGuards() {
        Session s = accelerated();
        rise(s, 5, 14368);
        assert s.window(30, 0, true) == 0; // Profile editor or another encoder operation.
        rise(s, 8, 16368);

        s = accelerated();
        VideoWindow frame = new VideoWindow(1000, 60, 60, 0, 120, 900000);
        s.now += 1000;
        assert s.auto.onWindow(s.now, frame, 60, false, false) == 0; // No new RTT.
        rise(s, 5, 14368); // Still require five independent samples after the reused one.
        s = accelerated();
        for (int i = 0; i < 5; i++) s.good();
        assert s.target == 14368 && s.live.waiting();
        s.auto.updateRtt(s.now + 100, 30L << 32);
        s.now += 900;
        s.confirm(14368);
        s.now += 100;
        assert s.auto.onWindow(s.now, frame, 60, false, false) == 0; // RTT predates this ACK.
        rise(s, 5, 16368);
        s = accelerated();
        s.now += 3000; // No feedback during a stalled video interval.
        rise(s, 8, 14368);
        s = accelerated();
        assert s.window(30, 1, false) == 0;
        rise(s, 7, 14368); // Isolated gap still requires eight windows.
        s = accelerated();
        s.auto.edit(false, 40000);
        s.auto.edit(true, 40000);
        rise(s, 8, 14368);
        assert s.saved == 40000;
    }

    private static int motion(Session s, int kbps, int rendered) {
        s.now += 1000;
        s.auto.updateRtt(s.now, 30L << 32);
        VideoWindow video = new VideoWindow(1000, 60, rendered, 0, 120, kbps * 125L);
        return s.auto.onWindow(s.now, video, 60, false, false);
    }

    private static void loadedRise(Session s, int seconds, int target) {
        int payload = s.auto.confirmed() * 3 / 4;
        for (int i = 1; i <= seconds; i++)
            assert motion(s, payload, 60) == (i == seconds ? target : 0);
        s.confirm(target);
    }

    private static Session midRecovery() {
        Session s = accelerated();
        loadedRise(s, 5, 14368);
        loadedRise(s, 5, 16368); // A 3 Mbps probe would exceed 20% below this rate.
        return s;
    }

    private static void sustainedDemand() {
        Session s = midRecovery();
        for (int target : new int[]{19368, 22368, 25368, 28368, 30368, 32368})
            loadedRise(s, 5, target); // No widened step into or above the upper quarter.
        assert s.auto.ceiling() == 40000 && s.saved == 40000;

        // One weak window invalidates the larger step, not the normal rise.
        for (boolean lowPayload : new boolean[]{false, true}) {
            s = midRecovery();
            assert motion(s, 12000, 60) == 0;
            assert motion(s, lowPayload ? 10911 : 12000, lowPayload ? 60 : 53) == 0;
            loadedRise(s, 3, 18368);
        }
        s = accelerated();
        rise(s, 5, 14368);
        for (int i = 1; i <= 5; i++) assert motion(s, 12000, 60) == (i == 5 ? 16368 : 0);
        s.confirm(16368);
        // Payload is high but has not grown since the last SET.
        for (int i = 1; i <= 5; i++) assert motion(s, 12000, 60) == (i == 5 ? 18368 : 0);

        s = midRecovery();
        loadedRise(s, 5, 19368);
        for (int i = 1; i <= 4; i++) assert s.loss() == (i == 4 ? 11620 : 0);
        s.confirm(11620);
        loadedRise(s, 8, 13620);
        loadedRise(s, 8, 15620);
        loadedRise(s, 5, 16368);
        loadedRise(s, 19, 18004); // 16 s + 2.5 s at the last stable rate.
        loadedRise(s, 5, 19368);
        loadedRise(s, 8, 21368); // Observe the failed rate before widening again.
        assert s.auto.reversals() == 1 && s.saved == 40000;
    }

    private static void confirmedProbeOnly() {
        Session s = new Session(40000, true);
        s.confirm(8640);
        for (int i = 0; i < 8; i++) s.good();
        assert s.target == 10368 && s.auto.rises() == 0;
        s.live.timeout(s.id);
        s.live.timeout(s.id);
        s.now += 17000;
        s.live.verifyAutomatic(s.now, true);
        assert s.target == 0;
        s.confirm(10368); // Late readback starts the observation period.
        assert s.auto.rises() == 1 && s.saved == 40000;
        for (int i = 1; i <= 4; i++) assert s.loss() == (i == 4 ? 6220 : 0);
        assert s.auto.reversals() == 0;
        s.confirm(6220);
        assert s.auto.reversals() == 1 && s.auto.cuts() == 1;
        rise(s, 8, 7464);
        rise(s, 8, 8640); // No hold below the last working rate.
        rise(s, 16, 9504);
        rise(s, 5, 10368);
        assert s.window(30, 1, false) == 0;
        rise(s, 7, 12368); // Recovered even with sparse gaps at the former failed rate.
        FlashLinkPlaybackReport report = new FlashLinkPlaybackReport(null, 1, false, 0, "lan", "native");
        report.adjustments(s.auto);
        assert report.finish(s.now).contains("auto_rises=6 auto_cuts=1 probe_reversals=1");

        s = new Session(40000, true);
        s.confirm(8640);
        for (int i = 0; i < 8; i++) s.good();
        s.live.response(s.id, 3, 8640); // A refused rise cannot be a reversal.
        for (int i = 0; i < 30; i++) s.loss();
        assert s.target == 5184;
        s.confirm(5184);
        assert s.auto.rises() == 0 && s.auto.reversals() == 0;
    }

    private static void recoveryBoundaries() {
        Session s = new Session(750, true);
        s.confirm(500);
        rise(s, 8, 750);
        for (int i = 1; i <= 4; i++) assert s.loss() == (i == 4 ? 500 : 0);
        s.confirm(500);
        rise(s, 16, 750); // At the floor, the cut already restored the stable rate.
        for (int i = 1; i <= 4; i++) assert s.loss() == (i == 4 ? 500 : 0);
        s.confirm(500);
        rise(s, 32, 750);

        s = accelerated();
        for (int i = 1; i <= 4; i++) assert s.loss() == (i == 4 ? 7420 : 0);
        s.confirm(7420);
        for (int i = 1; i <= 4; i++) assert s.loss() == (i == 4 ? 4452 : 0);
        s.confirm(4452); // A hold above the stable rate never blocks another cut.
        s.auto.edit(false, 10000);
        assert s.live.set(10000);
        s.confirm(10000);
        assert s.saved == 10000 && s.auto.rises() == 2 && s.auto.reversals() == 1;
        s.auto.edit(true, 20000);
        rise(s, 8, 11000); // The previous 10,368 kbps boundary no longer applies.

        s = new Session(40000, true);
        s.confirm(40000);
        assert s.good() == 0 && s.window(80, 0, false) == 0 && s.window(80, 0, false) == 24000;
        s.confirm(24000);
        // A higher path RTT with recurring gaps is insufficient evidence to probe.
        for (int i = 1; i <= 21; i++) assert s.window(80, i % 7 == 0 ? 1 : 0, false) == 0;
        for (int i = 1; i <= 15; i++) assert s.window(80, 0, false) == (i == 15 ? 26000 : 0);
    }

    // Closed-loop stress model, not measured network capacity. Over 10 Mbps
    // inject either frame loss or, after the initial cuts, only elevated RTT.
    private static void bottleneck(int duration, boolean rttOnlyAfterCuts) {
        Session s = new Session(40000, true);
        s.confirm(40000);
        int over = 0, full = 0;
        for (int t = -29; t <= duration + 180; t++) {
            s.now = (t + 29) * 1000L;
            boolean constrained = t > 0 && t <= duration;
            boolean overloaded = constrained && s.auto.confirmed() > 10000;
            if (overloaded) over++;
            boolean queued = overloaded && rttOnlyAfterCuts && t > 12;
            int target = s.window(queued ? 90 : 30, overloaded && !queued ? 10 : 0, false);
            if (target > 0) {
                s.now += 50;
                s.confirm(target);
            }
            if (t == duration) {
                assert s.auto.reversals() == (duration == 30 ? 1 : 3);
                assert over == (duration == 30 ? 17 : 27);
            }
            if (t > duration && s.auto.confirmed() == 40000 && full == 0) full = t - duration;
            assert s.saved == 40000 && s.auto.confirmed() <= 40000;
        }
        assert full == (duration == 30 ? 111 : 79);
        assert s.auto.confirmed() == 40000;
    }

    // RTT is sampled 100 ms into every window. An 800 ms ACK always lands
    // after that sample. Only the following windows can count toward five.
    private static void delayedRecovery() {
        Session s = new Session(40000, true);
        s.confirm(40000);
        VideoWindow frame = new VideoWindow(1000, 60, 60, 0, 120, 900000);
        long sample = 100;
        int full = 0, lowQualityWindows = 0;
        for (int t = -29; t <= 240; t++) {
            s.now = (t + 30) * 1000L;
            while (sample <= s.now) {
                s.auto.updateRtt(sample, 30L << 32);
                sample += 1000;
            }
            boolean over = t > 0 && t <= 180 && s.auto.confirmed() > 36000;
            if (t > 0 && t <= 180 && s.auto.confirmed() < 28800) lowQualityWindows++;
            VideoWindow window = over ? new VideoWindow(1000, 50, 50, 10, 120, 900000) : frame;
            int target = s.auto.onWindow(s.now, window, 60, false, false);
            if (target > 0) {
                s.now += 800;
                s.confirm(target);
            }
            if (t == 180) assert s.auto.reversals() == 2;
            if (t > 180 && s.auto.confirmed() == 40000 && full == 0) full = t - 180;
        }
        assert lowQualityWindows == 22; // Below 80% of capacity for 66 windows before limited rollback.
        assert full == 16 && s.saved == 40000;
    }

    private static Session highProbe() {
        Session s = new Session(40000, true);
        s.confirm(36000);
        rise(s, 8, 38000);
        for (int i = 0; i < 2; i++) assert s.good() == 0;
        return s;
    }

    private static void limitedRollback() {
        Session s = highProbe();
        assert s.loss() == 0 && s.loss() == 32400;
        s.confirm(32400);
        assert s.auto.reversals() == 1 && s.saved == 40000;
        rise(s, 8, 34400);
        rise(s, 8, 36000);
        rise(s, 48, 38000); // Spend the hold at the last stable rate.

        // Continuing loss or new queue pressure can still cause a full cut.
        for (boolean queue : new boolean[]{true, false}) {
            s = highProbe();
            assert s.loss() == 0 && s.loss() == 32400;
            s.confirm(32400);
            for (int i = 1; i <= 4; i++) {
                int target = queue ? s.window(90, 0, false) : s.loss();
                assert target == (i == 4 ? 19440 : 0);
            }
        }

        s = highProbe();
        assert s.window(30, 12, false) == 0 && s.loss() == 22800; // 20% loss in either window.
        s = highProbe();
        assert s.loss() == 0 && s.window(90, 10, false) == 22800;
        for (boolean poor : new boolean[]{true, false}) {
            s = highProbe();
            assert s.loss() == 0;
            s.now += 1000;
            if (poor) s.auto.updateRtt(s.now, 30L << 32);
            VideoWindow loss = new VideoWindow(1000, 50, 50, 10, 120, 2400000);
            assert s.auto.onWindow(s.now, loss, 60, poor, false) == 22800; // Warning or reused RTT.
        }
        s = highProbe();
        assert s.loss() == 0;
        s.now += 1000;
        s.auto.updateRtt(s.now, 30L << 32);
        VideoWindow drop = new VideoWindow(1000, 50, 50, 10, 120, 750000);
        assert s.auto.onWindow(s.now, drop, 60, false, false) == 22800; // Payload collapsed.
        s = highProbe();
        for (int i = 0; i < 12; i++) assert s.window(30, 0, true) == 0;
        assert s.loss() == 0 && s.loss() == 22800; // Outside the 15-second probe period.

        s = new Session(40000, true);
        s.confirm(36000);
        assert s.window(30, 1, false) == 0;
        rise(s, 7, 38000); // An isolated-gap probe never qualifies.
        for (int i = 1; i <= 4; i++) assert s.loss() == (i == 4 ? 22800 : 0);
    }

    private static void stablePathChange() {
        for (int initialRtt : new int[]{80, 30}) {
            Session s = new Session(20000, true);
            s.confirm(20000);
            for (int i = 0; i < 5; i++) assert s.window(initialRtt, 0, false) == 0;
            int cuts = 0;
            long lastChangeAt = 0;
            for (int i = 0; i < 120; i++) {
                int before = s.auto.confirmed();
                int target = s.window(80, 0, false);
                if (target == 0) continue;
                if (target < before) {
                    cuts++;
                    assert cuts == 1 && target == 12000;
                } else {
                    assert s.now - lastChangeAt >= 8000;
                    assert target > before && target <= before + 1000 && target <= 20000;
                }
                lastChangeAt = s.now;
                assert s.auto.pending() == target;
                s.confirm(target);
                assert s.saved == 20000 && s.auto.ceiling() == 20000;
            }
            assert cuts == (initialRtt == 80 ? 0 : 1);
            assert s.auto.confirmed() == 20000 && s.saved == 20000 && s.auto.pending() == 0;
            // A genuinely new rise still matters after the old path returns.
            for (int i = 0; i < 8; i++) assert s.good() == 0;
            assert s.window(80, 0, false) == 0 && s.window(80, 0, false) == 12000;
        }
    }

    private static void lossOnSlowerPath() {
        Session s = new Session(20000, true);
        s.confirm(20000);
        assert s.good() == 0;
        assert s.window(80, 10, false) == 0 && s.window(80, 10, false) == 12000;
        s.confirm(12000);
        // Unchanged RTT must not mask continuing loss or bypass the cooldown.
        for (int i = 0; i < 3; i++) assert s.window(80, 10, false) == 0;
        assert s.window(80, 10, false) == 7200;
        s.confirm(7200);
        for (int i = 0; i < 150; i++) {
            int target = s.window(80 + i % 3, 0, false);
            if (target == 0) continue;
            assert target > s.auto.confirmed() && target <= 20000;
            s.confirm(target);
        }
        assert s.auto.confirmed() == 20000 && s.saved == 20000;
    }

    private static void displayBacklog() {
        Session s = new Session(40000, true);
        s.confirm(40000);
        // Fewer display submissions do not create missing network frame numbers.
        VideoWindow late = new VideoWindow(1000, 60, 29, 0, 120, 2000000);
        for (int i = 1; i <= 12; i++) {
            s.now = i * 1000L;
            s.auto.updateRtt(s.now, 30L << 32);
            assert !s.health.onWindow(s.now, late, 60, true, false, true, s.live, s.auto);
        }
        assert s.sets == 0 && s.health.recommended() == 0;
    }

    private static void independentSignals() {
        Session s = new Session(40000, true);
        s.confirm(40000);
        // A healthy WAN with a large base RTT, then an idle desktop and a slow decoder.
        for (int i = 0; i < 5; i++) assert s.window(110, 0, false) == 0;
        for (int i = 0; i < 3; i++) {
            s.now += 1000;
            s.auto.updateRtt(s.now, 110L << 32);
            // Decoder queue overflow can produce frame gaps without network loss.
            VideoWindow overflow = new VideoWindow(1000, 45, 40, 15, 1125, 2500000);
            assert s.auto.onWindow(s.now, overflow, 60, false, false) == 0;
        }
        for (int i = 0; i < 6; i++) {
            s.now += 1000;
            s.auto.updateRtt(s.now, 220L << 32);
            VideoWindow idle = new VideoWindow(1000, 2, 2, 0, 5, 10000);
            assert s.auto.onWindow(s.now, idle, 60, true, false) == 0;
        }
        for (int i = 0; i < 6; i++) {
            s.now += 1000;
            s.auto.updateRtt(s.now, 220L << 32);
            VideoWindow slow = new VideoWindow(1000, 60, 20, 0, 1500, 2500000);
            assert s.auto.onWindow(s.now, slow, 60, false, false) == 0;
        }
        assert s.window(220, 0, false) == 0;
        s.now += 1000;
        VideoWindow motion = new VideoWindow(1000, 50, 50, 0, 100, 1000000);
        assert s.auto.onWindow(s.now, motion, 60, false, false) == 0;
        assert s.window(220, 0, false) == 0;
        s.now += 4000; // No frames. Never reuse the old burst.
        assert s.window(220, 0, false) == 0;
        assert s.window(220, 0, false) == 24000;
        s.confirm(24000);
        for (int i = 0; i < 10; i++) {
            s.now += 1000;
            s.auto.updateRtt(s.now, 110L << 32);
            VideoWindow still = new VideoWindow(1000, 50, 50, 0, 100, 10000);
            assert s.auto.onWindow(s.now, still, 60, false, false) == 0;
        }
        for (int i = 0; i < 12; i++) assert s.window(-1, 0, false) == 0;
        assert s.window(-1, 10, false) == 0;
        assert s.window(-1, 10, false) == 14400; // Loss is available even without an RTT.
    }

    private static void manualPriority() {
        Session s = new Session(40000, false);
        s.confirm(40000);
        assert s.loss() == 0 && s.loss() == 24000;
        assert s.sets == 0 && s.auto.pending() == 0; // Fixed mode only logs suggestions.
        s.auto.edit(true, 40000);
        for (int i = 0; i < 8; i++) assert s.window(30, 10, true) == 0; // Editor or other encoder SET.
        assert s.loss() == 0 && s.loss() == 24000;
        assert !s.live.set(12000); // Wait for the automatic SET before opening the editor.
        s.confirm(24000);
        assert s.saved == 40000;
        s.auto.edit(false, s.saved);
        assert s.live.set(12000);
        assert s.auto.ceiling() == 40000; // Not confirmed yet.
        s.confirm(12000);
        assert s.saved == 12000 && s.auto.confirmed() == 12000;
        for (int i = 0; i < 12; i++) s.loss();
        assert s.sets == 2;
        s.auto.edit(true, 12000);
        assert s.loss() == 0 && s.loss() == 7200;
        s.confirm(7200);
        assert s.saved == 12000;
        s.auto.edit(false, 12000);
        assert s.live.set(12000);
        s.live.response(s.id, 3, 7200);
        s.auto.edit(true, 12000); // A failed restore must not ratchet down the ceiling.
        assert s.auto.ceiling() == 12000;
        s.auto.edit(true, 7200); // User explicitly saves the already applied value.
        assert s.auto.ceiling() == 7200;
    }

    private static void deferredEdits() {
        Session s = new Session(40000, true);
        s.confirm(40000);
        assert s.loss() == 0 && s.loss() == 24000;
        s.confirm(24000);
        s.auto.edit(false, s.saved);
        assert s.live.set(40000); // Restore after turning auto off.
        s.live.timeout(s.id);
        s.live.timeout(s.id);
        assert s.live.state() == FlashLinkLiveSetting.State.UNKNOWN;
        s.saved = 10000; // New manual choice saved for the next session.
        s.auto.edit(false, s.saved);
        s.live.probe();
        s.confirm(40000);
        assert s.auto.confirmed() == 40000 && s.saved == 10000;
        s.auto.edit(true, s.saved);
        assert s.auto.ceiling() == 10000;
        s.now += 30000;
        assert s.loss() == 0 && s.loss() == 10000;
        assert s.target == 10000;
    }

    private static void decoderOverflowWithOneRttSpike() {
        Session s = new Session(40000, true);
        s.confirm(40000);
        VideoWindow overflow = new VideoWindow(1000, 45, 40, 15, 1125, 2500000);
        s.auto.updateRtt(1000, 110L << 32);
        s.auto.updateRtt(2000, 220L << 32);
        assert s.auto.onWindow(2000, overflow, 60, false, false) == 0;
        assert s.auto.onWindow(3000, overflow, 60, false, false) == 0;
        assert s.sets == 0;
        s.auto.updateRtt(4000, 220L << 32);
        assert s.auto.onWindow(4000, overflow, 60, false, false) == 0;
        s.auto.updateRtt(5000, 220L << 32);
        assert s.auto.onWindow(5000, overflow, 60, false, false) == 24000;
    }

    private static void unsupportedAndRejected() {
        Session legacy = new Session(20000, true);
        legacy.live.timeout(legacy.id);
        legacy.confirm(20000); // Late probe.
        assert legacy.loss() == 0 && legacy.loss() == 0 && legacy.sets == 0;
        legacy.live.probe();
        legacy.live.response(legacy.id, 1, 0);
        for (int i = 0; i < 32; i++) assert legacy.loss() == 0;
        assert legacy.sets == 0 && legacy.id == 2;

        Session s = new Session(20000, true);
        s.confirm(20000);
        assert s.loss() == 0 && s.loss() == 12000;
        s.live.response(s.id, 3, 18000); // Use the actual host budget after rejection.
        assert s.auto.confirmed() == 18000 && s.saved == 20000;
        for (int i = 0; i < 29; i++) assert s.loss() == 0;
        assert s.loss() == 10800;
        s.live.response(s.id, 1, 0);
        for (int i = 0; i < 32; i++) assert s.loss() == 0;
        assert s.sets == 2 && s.saved == 20000;
    }

    private static void recheckDuringLoss() {
        Session s = new Session(40000, true);
        s.confirm(40000);
        assert !s.severe(1) && !s.severe(2);
        s.live.timeout(s.id);
        s.live.timeout(s.id);
        for (int i = 3; i <= 7; i++) assert !s.severe(i);
        s.live.verifyAutomatic(7000, true);
        assert s.target == 0 && !s.severe(8);
        s.confirm(24000);
        assert s.auto.confirmed() == 24000 && s.saved == 40000 && s.sets == 1;
        assert s.severe(9); // The query must not erase evidence or block the handoff.
    }

    private static void verificationAndReconnect() {
        for (boolean timeoutAgain : new boolean[]{false, true}) {
            Session s = new Session(20000, true);
            s.confirm(20000);
            assert s.loss() == 0 && s.loss() == 12000;
            int setId = s.id;
            s.live.timeout(setId);
            assert s.target == 0 && s.id != setId;
            s.live.response(setId, 0, 12000);
            assert s.auto.confirmed() == 20000;
            if (timeoutAgain) {
                s.live.timeout(s.id);
                assert s.live.state() == FlashLinkLiveSetting.State.UNKNOWN;
                for (int i = 0; i < 32; i++) assert s.loss() == 0;
                s.live.probe(); // User reopens the editor after a lost verification.
                assert s.live.state() == FlashLinkLiveSetting.State.VERIFYING;
                assert s.auto.pending() == 12000; // No intervening edit superseded it.
            }
            s.confirm(12000);
            assert s.auto.confirmed() == 12000 && s.saved == 20000;
            assert s.auto.pending() == 0;
            assert s.live.set(18000);
            s.confirm(18000);
            assert s.saved == 18000;
        }

        Session first = new Session(20000, true);
        first.confirm(20000);
        assert first.loss() == 0 && first.loss() == 12000;
        first.live.close();
        Session next = new Session(first.saved, true);
        first.confirm(12000);
        first.live.timeout(first.id);
        assert first.auto.confirmed() == 20000 && first.loss() == 0;
        assert next.auto.pending() == 0 && next.auto.confirmed() == 0;
        next.confirm(20000);
        assert next.loss() == 0 && next.loss() == 12000;
    }

    public static void main(String[] args) {
        adaptBeforeRelay();
        settleBeforeRelay();
        relayGuards();
        sustainedOverloadAndRecovery();
        isolatedGapRecovery();
        failedGapProbe();
        accelerationGuards();
        sustainedDemand();
        confirmedProbeOnly();
        recoveryBoundaries();
        bottleneck(30, false);
        bottleneck(180, false);
        bottleneck(180, true);
        delayedRecovery();
        limitedRollback();
        stablePathChange();
        lossOnSlowerPath();
        independentSignals();
        displayBacklog();
        manualPriority();
        deferredEdits();
        decoderOverflowWithOneRttSpike();
        unsupportedAndRejected();
        recheckDuringLoss();
        verificationAndReconnect();
        System.out.println("Android adaptive bitrate checks passed");
    }
}
