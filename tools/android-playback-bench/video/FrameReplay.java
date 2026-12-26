// SPDX-License-Identifier: GPL-3.0-only
package com.limelight.binding.video;

import java.util.Arrays;
import java.util.Locale;
import java.util.Random;

/** Synthetic decode and display clocks driving the actual balanced queue. */
public final class FrameReplay {
    private static final long SECOND = 1_000_000_000L, MS = 1_000_000L;
    private static final int WARM = 3, SECONDS = 30, PHASES = 8;
    private final int fps;
    private final double hz;
    private final long[] waits;
    private int submitted, dropped, singleTick, longGaps;
    private long totalError;

    private FrameReplay(int fps, double hz) {
        this.fps = fps;
        this.hz = hz;
        waits = new long[PHASES * (SECONDS + 1) * fps];
    }

    private void replay(int phase, int jitterMs, boolean stalls) {
        OutputFrameQueue queue = new OutputFrameQueue();
        Random random = new Random(0x196aaL + 137 * phase + 2971 * fps);
        long[] arrivals = new long[(WARM + SECONDS + 1) * fps];
        int range = (int) (jitterMs * MS);
        for (int i = 0; i < arrivals.length; i++) {
            int jitter = random.nextInt(2 * range + 1) - range;
            arrivals[i] = Math.round((i + phase / (double) PHASES) * SECOND / fps) + jitter;
            if (i > 0 && arrivals[i] <= arrivals[i - 1]) throw new AssertionError("arrival order");
        }

        int next = 0, last = -1, lastTick = 0, retired = 0;
        for (int tick = 0; ; tick++) {
            long now = Math.round(tick * (double) SECOND / hz);
            if (now >= (WARM + SECONDS) * SECOND) break;
            boolean sample = now >= WARM * SECOND;
            while (next < arrivals.length && arrivals[next] <= now) {
                if (queue.offer(next, 0, arrivals[next]) >= 0) {
                    retired++;
                    if (sample) dropped++;
                }
                next++;
            }
            if (sample && stalls && now % (5 * SECOND) < 120 * MS) continue;
            // Vsync uses an offset. Queue residence uses only the arrival clock.
            long frame = queue.poll(now - 4 * MS, now, fps);
            if (frame == OutputFrameQueue.EMPTY) continue;
            if (queue.skippedIndex() >= 0) {
                retired++;
                if (sample) dropped++;
            }
            queue.submitted();
            int id = OutputFrameQueue.index(frame);
            if (id <= last || id != retired++ || arrivals[id] > now) throw new AssertionError("ownership");
            if (sample) {
                waits[submitted++] = now - arrivals[id];
                int ticks = tick - lastTick;
                if (ticks == 1) singleTick++;
                if (ticks > Math.ceil(hz / fps)) longGaps++;
                totalError += Math.abs(Math.round((ticks / hz - 1.0 / fps) * SECOND));
            }
            last = id;
            lastTick = tick;
        }
    }

    private double percentile(double fraction) {
        return waits[(int) Math.ceil(fraction * submitted) - 1] / (double) MS;
    }

    private void run(int jitterMs, boolean stalls) {
        for (int p = 0; p < PHASES; p++) replay(p, jitterMs, stalls);
        Arrays.sort(waits, 0, submitted);
        System.out.printf(Locale.ROOT, "%d,%.3f,%d,%b,%d,%d,%d,%d,%.4f,%.4f,%.4f,%.4f%n",
                fps, hz, jitterMs, stalls, submitted, dropped, singleTick, longGaps,
                percentile(.50), percentile(.95), percentile(.99), totalError / (double) MS / submitted);
    }

    public static void main(String[] args) {
        System.out.println("fps,hz,jitter_ms,stalls,submitted,dropped,one_tick,long_gaps,"
                + "wait_p50_ms,wait_p95_ms,wait_p99_ms,mean_abs_interval_error_ms");
        for (int fps : new int[]{30, 60, 90, 120}) {
            for (double hz : new double[]{59.94, 60, 90, 119.88, 120, 144, 165, 240}) {
                new FrameReplay(fps, hz).run(0, false);
                new FrameReplay(fps, hz).run(2, false);
                new FrameReplay(fps, hz).run(4, false);
                new FrameReplay(fps, hz).run(2, true);
            }
        }
    }
}
