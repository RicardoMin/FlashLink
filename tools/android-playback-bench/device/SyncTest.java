// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioTrack;
import android.os.SystemClock;
import android.view.View;

/** Impose a known 50 ms lead on a local visual cue. No desktop or microphone. */
final class SyncTest {
    private final FlashLinkPlaybackSync sync = new FlashLinkPlaybackSync();
    private final View view;
    private volatile boolean running = true;
    private volatile long request, commit;
    private volatile int marker;
    private int written, signals;
    private int checks, peak;
    private volatile int drawn, timely;

    private SyncTest(View view) { this.view = view; }

    // Draw a synthetic local video stream. Only committed frames feed the
    // controller. The first frame after the cue request changes colour.
    private void draw() {
        if (!running) return;
        long enqueueUs = System.nanoTime() / 1000;
        boolean cue = request != 0;
        view.getViewTreeObserver().registerFrameCommitCallback(() -> {
            long now = System.nanoTime();
            sync.submitted(enqueueUs, now);
            drawn++;
            if (now / 1000 - enqueueUs <= 15000) timely++;
            if (cue && commit == 0) commit = now;
        });
        view.setBackgroundColor(cue ? 0xff607080 : 0xff303840);
        view.invalidate();
        view.postOnAnimation(this::draw);
    }

    private int write(AudioTrack track, short[] pcm, int off, int len, boolean blocking) {
        if (pcm[0] != 0) signals++;
        for (int i = 0; i < len; i += 2)
            if (pcm[i] == 9000) marker = written + i / 2;
        int n = track.write(pcm, off, len, AudioTrack.WRITE_BLOCKING);
        if (!blocking || n != len || off != 0) throw new AssertionError("unexpected track write " + n);
        written += n / 2;
        return n;
    }

    private String sample(boolean old, int ms, int phaseMs) throws Exception {
        AudioTrack track = new AudioTrack.Builder()
                .setAudioAttributes(new AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_GAME).build())
                .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
                .setAudioFormat(new AudioFormat.Builder().setSampleRate(48000)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_STEREO)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
                .setBufferSizeInBytes(2 * ms * 48 * 4).build();
        long[] crossed = {0, 0, 0};
        Thread observer = new Thread(() -> {
            long priorTime = 0;
            int prior = 0;
            while (running) {
                int head = track.getPlaybackHeadPosition();
                long now = System.nanoTime();
                if (head > prior) {
                    if (head >= (400 + phaseMs) * 48 && request == 0) request = now;
                    int target = marker;
                    if (target > 0 && head >= target) {
                        // The emulator exposes the head in large steps. Keep
                        // the raw crossing and interpolate between two updates.
                        if (target <= prior || priorTime == 0) return;
                        crossed[0] = priorTime + (now - priorTime) * (target - prior) / (head - prior);
                        crossed[1] = now;
                        crossed[2] = now - priorTime;
                        return;
                    }
                    prior = head;
                    priorTime = now;
                }
                SystemClock.sleep(1);
            }
        });
        try {
            if (track.setVolume(0f) != AudioTrack.SUCCESS) throw new AssertionError("mute failed");
            FlashLinkAudioOutput current = new FlashLinkAudioOutput(2,
                    (p, o, n, b) -> write(track, p, o, n, b), () -> false, System::nanoTime,
                    () -> {
                        int head = track.getPlaybackHeadPosition();
                        checks++;
                        peak = Math.max(peak, written - head);
                        return head;
                    }, sync);
            BaselineAudioOutput base = new BaselineAudioOutput(2,
                    (p, o, n, b) -> write(track, p, o, n, b), () -> false, System::nanoTime,
                    track::getPlaybackHeadPosition);
            short[] pcm = new short[ms * 48 * 2];
            view.postOnAnimation(this::draw);
            track.play();
            observer.start();
            int underruns = 0;
            long last = System.nanoTime(), maxWrite = 0;
            for (int t = 0; t < 600; t += ms) {
                if (t == 60) underruns = track.getUnderrunCount();
                // Replay 30 ms of native backlog. Every block removed from
                // the pause also removes one block from the backlog.
                int pending = 30 - (t - written / 48);
                pcm[0] = (short) (t < 100 || t >= 400 ? 8000 : 0);
                int cue = 450 + phaseMs - t;
                if (cue >= 0 && cue < ms) pcm[cue * 96] = 9000;
                if (old) base.play(pcm, pending);
                else current.play(pcm, pending);
                if (cue >= 0 && cue < ms) pcm[cue * 96] = 0;
                long now = System.nanoTime();
                maxWrite = Math.max(maxWrite, now - last);
                last = now;
            }
            observer.join(1000);
            if (request == 0 || commit == 0 || crossed[0] == 0 || signals != 300 / ms)
                throw new AssertionError("lost marker or signal");
            return (600 - written / 48) + "," + (track.getUnderrunCount() - underruns) + ","
                    + (crossed[0] - commit) / 1000 + "," + (commit - request) / 1000
                    + "," + drawn + "," + timely + "," + checks + "," + peak
                    + "," + track.getBufferSizeInFrames() + "," + maxWrite / 1000
                    + "," + (crossed[1] - commit) / 1000 + "," + crossed[2] / 1000;
        } finally {
            running = false;
            observer.join();
            track.release();
        }
    }

    static String run(View view) throws Exception {
        StringBuilder csv = new StringBuilder();
        for (int ms : new int[]{5, 10}) {
            for (int round = 0; round < 6; round++) {
                for (boolean old : new boolean[]{true, false, false, true}) {
                    csv.append("\nav,").append(old ? "base" : "head").append(',').append(ms)
                            .append(',').append(round).append(',').append(new SyncTest(view).sample(old, ms, round * 4));
                }
            }
        }
        return csv.toString();
    }
}
