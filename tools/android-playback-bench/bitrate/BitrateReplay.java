// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

/** One-second synthetic decoder windows. Only the policy and its live SET/ACK handling are real. */
public final class BitrateReplay implements FlashLinkLiveSetting.Listener {
    private final FlashLinkLiveSetting live =
            new FlashLinkLiveSetting(FlashLinkLiveSetting.Kind.BITRATE, this);
    private final FlashLinkAdaptiveBitrate auto = new FlashLinkAdaptiveBitrate(live);
    private int id, requested;
    private long now;

    @Override public void send(int id, int value) {
        this.id = id;
        requested = value;
    }

    @Override public void result(FlashLinkLiveSetting.Result result, int value) {
        auto.onResult(now, result, value);
    }

    private void run(String scenario, int cap, int duration) {
        auto.configure(true, 40000);
        live.probe();
        live.response(id, 0, 40000);
        int ackMs = scenario.equals("late_ack") ? 800 : 50;
        boolean partial = scenario.startsWith("partial_");
        // t=0 ends the restriction. Feed the same capacity curve to
        // both controllers. Loss follows the last confirmed target, not a SET.
        for (int t = -duration - 29; t <= 180; t++) {
            now = (t + duration + 30) * 1000L;
            int capacity = t > -duration && t <= 0 ? cap : 40000;
            if (partial && t > -duration && t <= -120) capacity = 10000;
            if (scenario.equals("second_drop") && t > 40 && t <= 55) capacity = 10000;
            if (scenario.equals("unstable") && t > 0 && t <= 90) {
                capacity = ((t - 1) / 10) % 2 == 0 ? 28000 : 14000;
            }
            int budget = auto.confirmed();
            boolean idle = scenario.equals("idle") && t > 0 && t <= 30;
            int lost = budget > capacity ? 10 : 0;
            if (scenario.equals("sparse_loss") && t > 0 && t % 7 == 0) lost = 1;
            int received = idle ? 1 : 60 - lost;
            int payload = idle ? 8 : Math.min(budget, capacity) * (scenario.equals("light") ? 2 : 3) / 4;
            int rtt = scenario.equals("jitter") && t > 0 && t % 7 == 0 ? 50 : 30;
            auto.updateRtt(now - 900, (long) rtt << 32);
            FlashLinkStreamMetrics.VideoWindow window = new FlashLinkStreamMetrics.VideoWindow(
                    1000, received, received, lost, received * 3L, payload * 125L);
            int target = auto.onWindow(now, window, 60, false, false);
            if (live.waiting()) {
                if (requested != target || requested <= 0) throw new AssertionError("unexpected SET");
                now += ackMs;
                live.response(id, 0, requested);
            }
            if (auto.ceiling() != 40000 || auto.confirmed() > auto.ceiling())
                throw new AssertionError("changed or exceeded ceiling");
            System.out.println(scenario + "," + t + "," + capacity + "," + rtt + "," + lost + ","
                    + payload + "," + budget + "," + target + "," + auto.confirmed() + ","
                    + auto.reversals() + "," + ackMs);
        }
    }

    public static void main(String[] args) {
        System.out.println("scenario,second,capacity_kbps,rtt_ms,lost,video_kbps,budget_kbps,"
                + "set_kbps,confirmed_kbps,reversals,ack_ms");
        for (String scenario : new String[]{"clean", "late_ack", "light", "idle", "sparse_loss",
                "jitter", "second_drop", "unstable"}) new BitrateReplay().run(scenario, 10000, 12);
        for (int mbps = 6; mbps < 40; mbps++) {
            new BitrateReplay().run("limit_" + mbps, mbps * 1000, 180);
            new BitrateReplay().run("partial_" + mbps, mbps * 1000, 132);
        }
    }
}
