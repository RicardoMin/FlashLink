// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import java.util.Arrays;

public final class FlashLinkAudioSpliceTest {
    private static final long MS = 1_000_000L;

    private static final class Sink implements FlashLinkAudioOutput.Writer {
        final FlashLinkAudioOutput output;
        final short[] pcm, received;
        long now;
        int head, reads, calls, next, rebuilds;
        boolean failHead;
        short[] source;

        Sink(int channels, int frames) {
            pcm = new short[frames * channels];
            received = new short[pcm.length];
            output = new FlashLinkAudioOutput(channels, this, () -> ++rebuilds == 1, () -> now, () -> {
                reads++;
                if (failHead) throw new IllegalStateException();
                return head;
            });
        }

        void send(int sample, int pending) {
            Arrays.fill(pcm, (short) sample);
            play(pending);
        }

        void play(int pending) {
            source = pcm.clone();
            output.play(pcm, pending);
            assert Arrays.equals(pcm, source) : "modified input";
        }

        @Override public int write(short[] data, int offset, int length, boolean blocking) {
            calls++;
            assert offset + length == pcm.length;
            if (offset > 0) assert !blocking;
            int accepted = next == 0 ? length : next;
            next = 0;
            if (accepted > 0) System.arraycopy(data, offset, received, offset, accepted);
            return accepted;
        }
    }

    private static void channels(int count, int frames) {
        Sink s = new Sink(count, frames);
        for (int i = 0; i < frames; i++) {
            s.pcm[i * count] = Short.MAX_VALUE;
            s.pcm[i * count + 1] = Short.MIN_VALUE;
        }
        s.play(0);
        s.send(1000, 50);
        s.send(2000, 45);
        for (int i = 0; i < frames; i++) {
            s.pcm[i * count] = Short.MIN_VALUE;
            s.pcm[i * count + 1] = Short.MAX_VALUE;
            for (int c = 2; c < count; c++) s.pcm[i * count + c] = 0;
        }
        s.play(40);
        assert s.received[0] == Short.MAX_VALUE && s.received[1] == Short.MIN_VALUE;
        for (int i = 0; i < frames; i++) {
            int at = i * count;
            for (int c = 0; c < count; c++) {
                if (i >= 24 || c >= 2) assert s.received[at+c] == s.pcm[at+c];
                if (i > 0) assert Math.abs(s.received[at+c] - s.received[at+c-count]) < 4200;
            }
        }
        assert s.calls == 2 && s.reads == 1;
        assert s.output.summary().contains("audio_smoothed_splices=1 ");
        s.send(26000, 0); // No missing audio before this block.
        assert Arrays.equals(s.pcm, s.received) && s.reads == 1;
        s.output.stop();
        s.send(-26000, 0);
        assert s.calls == 3;
    }

    private static void playbackHead() {
        for (int ms : new int[]{5, 60, 80}) {
            Sink s = new Sink(2, 240);
            s.send(15000, 0);
            s.now += ms * MS;
            s.head = 240;
            s.send(3000, 45);
            s.send(-15000, 40);
            assert s.received[0] == (ms < 80 ? 0 : -15000);
            assert s.received[48] == -15000;
        }
        Sink stale = new Sink(2, 240);
        stale.send(15000, 0);
        stale.now += 40 * MS;
        stale.send(3000, 45);
        stale.send(-15000, 40);
        assert stale.received[0] == -15000;
    }

    private static void bypass() {
        for (int mode = 0; mode < 6; mode++) {
            Sink s = new Sink(2, 240);
            s.send(mode == 0 ? 0 : 20000, 0);
            s.send(1000, 45);
            if (mode == 1 || mode == 2) s.output.setMuted(true);
            if (mode == 2) s.output.setMuted(false);
            if (mode == 3) s.failHead = true;
            Arrays.fill(s.pcm, (short) (mode == 4 ? 19500 : -20000));
            if (mode == 5) { // Genuine steep transition within the signal.
                s.pcm[2] = 20000;
                s.pcm[3] = 20000;
            }
            s.play(40);
            assert Arrays.equals(s.received, s.pcm);
            assert s.output.summary().contains("audio_smoothed_splices=0 ");
        }
    }

    private static void partialAndDeadWrites() {
        Sink s = new Sink(2, 240);
        s.next = 240;
        s.send(19000, 0); // Tail accepted. No transition on the next contiguous block.
        s.send(-18000, 0);
        assert s.reads == 0 && s.received[0] == -18000;
        s.send(1000, 45);
        s.next = -6;
        s.send(18000, 35);
        assert s.rebuilds == 1 && Arrays.equals(s.received, s.pcm);
        assert s.output.summary().contains("audio_smoothed_splices=0 ");

        // The accepted prefix belongs to the old track. Don't mix it into
        // the tail on a replacement, or restart a transition on a short write.
        for (boolean replace : new boolean[]{false, true}) {
            int[] calls = {0};
            short[] original = new short[480];
            FlashLinkAudioOutput out = new FlashLinkAudioOutput(2, (data, offset, length, blocking) -> {
                switch (++calls[0]) {
                    case 1: return length;
                    case 2:
                        assert offset == 0 && data[0] == 20000 && blocking;
                        return 12;
                    case 3:
                        assert offset == 12 && !blocking && data[12] > 0;
                        return replace ? -6 : 0;
                    case 4:
                        if (replace) assert offset == 12 && !blocking && data[12] == -20000;
                        else assert offset == 0 && blocking && data[0] > 0;
                        return length;
                    default: throw new AssertionError();
                }
            }, () -> replace, () -> 0);
            Arrays.fill(original, (short) 20000);
            out.play(original, 0);
            out.play(original, 45);
            Arrays.fill(original, (short) -20000);
            out.play(original, 35);
            if (!replace) out.play(original, 0);
            assert calls[0] == 4 && original[0] == -20000;
        }
    }

    public static void main(String[] args) {
        for (int count : new int[]{2, 4, 6, 8}) {
            channels(count, 240);
            channels(count, 480);
        }
        playbackHead();
        bypass();
        partialAndDeadWrites();
        System.out.println("Android PCM splice checks passed");
    }
}
