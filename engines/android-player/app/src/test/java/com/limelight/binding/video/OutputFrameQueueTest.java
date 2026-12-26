// SPDX-License-Identifier: GPL-3.0-only
package com.limelight.binding.video;

public final class OutputFrameQueueTest {
    private static final int HD = (1280 << 16) | 720;
    private static final int FULL_HD = (1920 << 16) | 1080;
    private static final long MS = 1_000_000L;
    private static final long SECOND = 1_000_000_000L;

    private static void checkFrame(long frame, int index, int size) {
        assert frame != OutputFrameQueue.EMPTY;
        assert OutputFrameQueue.index(frame) == index;
        assert OutputFrameQueue.size(frame) == size;
    }

    public static void main(String[] args) throws InterruptedException {
        handoffAndReset();
        cadence(24, 60);
        cadence(50, 60);
        cadence(60, 60);
        cadence(60, 90);
        cadence(60, 110);
        cadence(60, 120);
        cadence(60, 144);
        cadence(90, 120);
        cadence(90, 144);
        cadence(90, 165);
        cadence(120, 60);
        jitter();
        decodeJitter();
        fractionalRefresh(30, 59_940);
        fractionalRefresh(60, 119_880);
        lateCallback();
        changedRate();
        concurrentHandoff(new OutputFrameQueue());
    }

    private static void handoffAndReset() {
        OutputFrameQueue queue = new OutputFrameQueue();
        assert queue.poll(0, 0, 60) == OutputFrameQueue.EMPTY;
        assert queue.offer(0, 0, MS) == -1;
        checkFrame(queue.poll(MS, MS, 60), 0, 0);
        assert queue.selectedTimestampUs() == 0;
        queue.submitted();

        // A format change must not relabel the frame still awaiting vsync.
        assert queue.offer(3, HD, 4 * MS, 2_000) == -1;
        assert queue.offer(7, FULL_HD, 12 * MS, 9_000) == -1;
        checkFrame(queue.poll(17 * MS, 17 * MS, 60), 3, HD);
        assert queue.selectedTimestampUs() == 2_000;
        assert queue.skippedIndex() == -1;
        queue.submitted();
        checkFrame(queue.poll(34 * MS, 34 * MS, 60), 7, FULL_HD);
        assert queue.selectedTimestampUs() == 9_000;
        queue.submitted();

        // When the display falls behind, only the last two frames stay queued.
        assert queue.offer(0, HD, 35 * MS) == -1;
        assert queue.offer(1, HD, 36 * MS) == -1;
        assert queue.offer(2, FULL_HD, 37 * MS, 34_000) == 0;
        assert queue.offer(3, FULL_HD, 38 * MS, 35_000) == 1;
        checkFrame(queue.poll(50 * MS, 50 * MS, 60), 2, FULL_HD);
        assert queue.selectedTimestampUs() == 34_000;
        queue.submitted();
        checkFrame(queue.poll(67 * MS, 67 * MS, 60), 3, FULL_HD);
        assert queue.selectedTimestampUs() == 35_000;
        queue.submitted();
        assert queue.poll(68 * MS, 68 * MS, 60) == OutputFrameQueue.EMPTY;

        // Codec recovery invalidates both slots and can reuse the same indices.
        queue.offer(1, HD, 69 * MS);
        queue.offer(2, FULL_HD, 70 * MS);
        queue.clear();
        assert queue.selectedTimestampUs() == 0;
        assert queue.poll(71 * MS, 71 * MS, 60) == OutputFrameQueue.EMPTY;
        assert queue.offer(1, 0x80000001, 72 * MS) == -1;
        checkFrame(queue.poll(73 * MS, 73 * MS, 60), 1, 0x80000001);
        assert queue.stats().evictions == 2 && queue.stats().skips == 0;
    }

    private static void cadence(int fps, int hz) {
        OutputFrameQueue queue = new OutputFrameQueue();
        int input = 0, count = 0, last = -1;
        for (int tick = 0; tick < hz * 10; tick++) {
            long time = tick * SECOND / hz;
            while (input * SECOND / fps <= time) {
                queue.offer(input, HD, input * SECOND / fps);
                input++;
            }
            long frame = queue.poll(time, time, fps);
            if (frame == OutputFrameQueue.EMPTY) continue;
            assert OutputFrameQueue.index(frame) > last;
            last = OutputFrameQueue.index(frame);
            queue.submitted();
            count++;
        }
        assert count == Math.min(fps, hz) * 10 : fps + "/" + hz + " submitted " + count;
        if (fps <= hz) assert queue.stats().evictions == 0 && queue.stats().skips == 0;
    }

    private static void jitter() {
        // A slightly early tick at 50 fps / 60 Hz shouldn't push the next
        // submission back one whole display refresh.
        OutputFrameQueue queue = new OutputFrameQueue();
        for (int i = 0; i < 5; i++) {
            queue.offer(i, HD, i * 20 * MS);
            long tick = 15 * MS + i * SECOND / 60;
            checkFrame(queue.poll(tick, tick, 50), i, HD);
            queue.submitted();
        }
        // Just missed the second refresh on a 119.88 Hz screen. Don't
        // alternate three ticks and one tick when a second buffer arrives.
        queue.clear();
        long step = 8_341_675L;
        queue.offer(5, HD, 0);
        checkFrame(queue.poll(0, 0, 60), 5, HD);
        queue.submitted();
        assert queue.poll(2 * step, 2 * step, 60) == OutputFrameQueue.EMPTY;
        queue.offer(6, HD, 17 * MS);
        checkFrame(queue.poll(3 * step, 3 * step, 60), 6, HD);
        queue.submitted();
        queue.offer(7, HD, 33 * MS);
        assert queue.poll(4 * step, 4 * step, 60) == OutputFrameQueue.EMPTY;
        checkFrame(queue.poll(5 * step, 5 * step, 60), 7, HD);

        // Even a queued, due frame cannot trigger a one-tick correction
        // immediately after a three-tick gap (missed display callback).
        queue.clear();
        queue.offer(8, HD, 0);
        checkFrame(queue.poll(0, 0, 60), 8, HD);
        queue.submitted();
        queue.offer(9, HD, 16 * MS);
        checkFrame(queue.poll(3 * step, 3 * step, 60), 9, HD);
        queue.submitted();
        queue.offer(10, HD, 27 * MS);
        assert queue.poll(4 * step, 4 * step, 60) == OutputFrameQueue.EMPTY;
        checkFrame(queue.poll(5 * step, 5 * step, 60), 10, HD);
    }

    private static void decodeJitter() {
        // 90 fps / 165 Hz. Frame 1 arrives just before its tick. Trying
        // to recover its decode delay submits frame 4 on tick 7 instead of
        // 8 and leaves the screen unchanged until tick 10 (three refreshes).
        OutputFrameQueue queue = new OutputFrameQueue();
        long[] arrivalsUs = {0, 12_000, 22_000, 34_000, 42_300, 55_500};
        int next = 0;
        for (int tick = 0; tick <= 10; tick++) {
            long now = tick * SECOND / 165;
            while (next < arrivalsUs.length && arrivalsUs[next] * 1000 <= now) {
                queue.offer(next, HD, arrivalsUs[next] * 1000);
                next++;
            }
            long frame = queue.poll(now - 4 * MS, now, 90);
            if ((tick & 1) == 0) {
                checkFrame(frame, tick / 2, HD);
                queue.submitted();
            } else {
                assert frame == OutputFrameQueue.EMPTY : tick;
            }
        }
    }

    private static void fractionalRefresh(int fps, int milliHz) {
        OutputFrameQueue queue = new OutputFrameQueue();
        int next = 0, shown = 0, lastTick = -2;
        // Over two frames of accumulated drift if every frame waits two ticks.
        for (int tick = 0; tick < 5000; tick++) {
            long now = tick * SECOND * 1000 / milliHz;
            while (next * SECOND / fps <= now) {
                assert queue.offer(next, HD, next * SECOND / fps) == -1;
                next++;
            }
            long frame = queue.poll(now, now, fps);
            if (frame == OutputFrameQueue.EMPTY) continue;
            checkFrame(frame, shown, HD);
            assert now - shown * SECOND / fps < SECOND / fps;
            assert tick - lastTick <= 2;
            lastTick = tick;
            shown++;
            queue.submitted();
        }
        assert shown > 2500;
    }

    private static void lateCallback() {
        OutputFrameQueue queue = new OutputFrameQueue();
        queue.offer(1, HD, 0);
        checkFrame(queue.poll(0, 0, 60), 1, HD);
        queue.submitted();
        queue.offer(2, HD, 65 * MS, 63_000);
        queue.offer(3, FULL_HD, 82 * MS, 81_000);
        checkFrame(queue.poll(83 * MS, 85 * MS, 60), 3, FULL_HD);
        queue.offer(4, FULL_HD, 86 * MS); // Producer refills before the codec releases both indices.
        assert queue.selectedTimestampUs() == 81_000;
        assert queue.skippedIndex() == 2 && queue.stats().skips == 1;
        assert queue.stats().maxWaitMs == 20;
        queue.submitted();
        assert queue.poll(91 * MS, 93 * MS, 60) == OutputFrameQueue.EMPTY;
        assert queue.selectedTimestampUs() == 0;
        assert queue.skippedIndex() == -1;
        checkFrame(queue.poll(100 * MS, 102 * MS, 60), 4, FULL_HD);
        queue.submitted();

        // The only available frame is still useful after a long pause.
        queue.offer(5, HD, 103 * MS);
        checkFrame(queue.poll(SECOND, SECOND, 60), 5, HD);
        assert queue.skippedIndex() == -1;
        queue.submitted();
        queue.offer(6, HD, SECOND + MS);
        assert queue.poll(SECOND + 8 * MS, SECOND + 8 * MS, 60) == OutputFrameQueue.EMPTY;
    }

    private static void changedRate() {
        OutputFrameQueue queue = new OutputFrameQueue();
        queue.offer(1, HD, 0);
        checkFrame(queue.poll(0, 0, 30), 1, HD);
        queue.submitted();
        queue.offer(2, HD, MS);
        assert queue.poll(8 * MS, 8 * MS, 30) == OutputFrameQueue.EMPTY;
        checkFrame(queue.poll(16 * MS, 16 * MS, 60), 2, HD);
        // Failed submission must not advance the deadline.
        queue.offer(3, HD, 17 * MS);
        checkFrame(queue.poll(24 * MS, 24 * MS, 60), 3, HD);
        queue.submitted();
        queue.offer(4, HD, 25 * MS);
        checkFrame(queue.poll(2 * MS, 26 * MS, 60), 4, HD); // Vsync clock reset.
    }

    private static void concurrentHandoff(OutputFrameQueue queue) throws InterruptedException {
        // Unique indices make a dropped, duplicated or stale buffer observable.
        int frames = 100_000;
        int[] evicted = new int[frames];
        Thread producer = new Thread(() -> {
            for (int i = 0; i < frames; i++) {
                int old = queue.offer(i, (i & 1) == 0 ? HD : FULL_HD, 0, i + 1L);
                if (old >= 0) evicted[old]++;
            }
        });
        producer.start();

        int last = -1;
        long tick = 0;
        boolean[] rendered = new boolean[frames];
        int[] skipped = new int[frames];
        while (true) {
            boolean done = !producer.isAlive();
            tick += 17 * MS;
            long frame = queue.poll(tick, tick, 60);
            if (frame == OutputFrameQueue.EMPTY) {
                if (done) break;
                Thread.yield();
                continue;
            }
            int index = OutputFrameQueue.index(frame);
            if (queue.skippedIndex() >= 0) skipped[queue.skippedIndex()]++;
            assert index > last;
            assert queue.selectedTimestampUs() == index + 1L;
            checkFrame(frame, index, (index & 1) == 0 ? HD : FULL_HD);
            rendered[index] = true;
            queue.submitted();
            last = index;
        }
        producer.join();
        assert last == frames - 1;
        for (int i = 0; i < frames; i++) assert evicted[i] + skipped[i] == (rendered[i] ? 0 : 1) : i;
    }
}
