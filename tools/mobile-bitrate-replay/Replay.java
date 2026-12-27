// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.io.BufferedReader;
import java.io.InputStreamReader;
import java.util.Arrays;

/** Drive the Android controller through the real bitrate request state machine. */
final class Replay implements FlashLinkLiveSetting.Listener {
    private final FlashLinkLiveSetting wire =
            new FlashLinkLiveSetting(FlashLinkLiveSetting.Kind.BITRATE, this);
    private final FlashLinkAdaptiveBitrate adaptive = new FlashLinkAdaptiveBitrate(wire);
    private int id, command;
    private long now;

    private Replay(int ceiling, int initial) {
        adaptive.configure(true, ceiling);
        wire.probe();
        wire.response(id, 0, initial);
    }

    @Override public void send(int id, int value) {
        this.id = id;
        command = value;
    }

    @Override public void result(FlashLinkLiveSetting.Result result, int value) {
        adaptive.onResult(now, result, value);
    }

    private void window(int[] v) {
        // See windows() in run.py. Each RTT is sampled at the end of its window.
        now = v[0];
        adaptive.updateRtt(now, v[1] < 0 ? -1L : (long) v[1] << 32);
        FlashLinkStreamMetrics.VideoWindow sample = new FlashLinkStreamMetrics.VideoWindow(
                1000, v[2], v[3], v[4], v[5], v[6] * 125L);
        command = 0;
        int target = adaptive.onWindow(now, sample, v[7], v[8] != 0, v[9] != 0);
        if (command != target) throw new IllegalStateException("Unexpected bitrate request");
        if (target != 0) {
            now += v[10];
            if (v[11] == 1) wire.response(id, 2, adaptive.confirmed());
            else wire.response(id, 0, target);
        }
        System.out.println(target + " " + adaptive.confirmed() + " " + adaptive.cuts() +
                " " + adaptive.rises() + " " + adaptive.reversals());
    }

    public static void main(String[] args) throws Exception {
        BufferedReader input = new BufferedReader(new InputStreamReader(System.in));
        Replay session = null;
        for (String line; (line = input.readLine()) != null; ) {
            int[] v = Arrays.stream(line.split(" ")).mapToInt(Integer::parseInt).toArray();
            if (v.length == 2) session = new Replay(v[0], v[1]);
            else session.window(v);
        }
    }
}
