// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.InputDevice;
import android.view.MotionEvent;
import android.view.PixelCopy;
import android.view.View;

import com.limelight.binding.input.touch.BaselineTouchContext;
import com.limelight.binding.input.touch.RelativeTouchContext;
import com.limelight.binding.input.touch.TouchContext;
import com.limelight.nvstream.NvConnection;
import com.limelight.preferences.PreferenceConfiguration;

import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Instrument a local release-activated target, alternating original and updated Android handlers. */
public final class TrackpadTest extends Instrumentation {
    public static final class Screen extends Activity {
        View target;
        TouchContext touch;

        @Override public void onCreate(Bundle saved) {
            super.onCreate(saved);
            target = new View(this);
            target.setBackgroundColor(Color.BLACK);
            target.setOnTouchListener((view, event) -> {
                float x = event.getX(), y = event.getY();
                long t = event.getEventTime();
                switch (event.getActionMasked()) {
                    case MotionEvent.ACTION_DOWN:
                        view.requestUnbufferedDispatch(event);
                        touch.setPointerCount(1);
                        touch.touchDownEvent(x, y, t, true);
                        break;
                    case MotionEvent.ACTION_UP:
                        touch.touchUpEvent(x, y, t);
                        touch.setPointerCount(0);
                        break;
                    case MotionEvent.ACTION_CANCEL:
                        touch.cancelTouch();
                        break;
                }
                return true;
            });
            setContentView(target);
        }
    }

    private Screen screen;
    private String endpoint;
    private boolean white;
    private static void check(boolean ok, String message) {
        if (!ok) throw new AssertionError(message);
    }

    private TouchContext context(boolean baseline, NvConnection sink, boolean absolute) {
        PreferenceConfiguration config = new PreferenceConfiguration();
        config.absoluteMouseMode = absolute;
        FlashLinkTrackpadMotion motion = new FlashLinkTrackpadMotion();
        return baseline ? new BaselineTouchContext(sink, 0, 1280, 720, screen.target, config, motion)
                        : new RelativeTouchContext(sink, 0, 1280, 720, screen.target, config, motion);
    }

    private long inject(long downTime, int action) {
        long now = SystemClock.uptimeMillis();
        MotionEvent event = MotionEvent.obtain(action == MotionEvent.ACTION_DOWN ? now : downTime,
                now, action, 140, 140, 0);
        event.setSource(InputDevice.SOURCE_TOUCHSCREEN);
        try { sendPointerSync(event); } finally { event.recycle(); }
        return now;
    }

    private String sample(boolean baseline) throws InterruptedException {
        CountDownLatch copied = new CountDownLatch(1);
        NvConnection sink = new NvConnection();
        int color = (white = !white) ? Color.WHITE : Color.BLACK;
        Bitmap pixel = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888);
        long[] time = new long[3];
        runOnMainSync(() -> {
            screen.touch = context(baseline, sink, false);
            sink.onRelease = () -> {
                time[0] = SystemClock.uptimeMillis();
                screen.target.getViewTreeObserver().registerFrameCommitCallback(() -> {
                    time[1] = SystemClock.uptimeMillis();
                    PixelCopy.request(screen.getWindow(), new Rect(140, 140, 141, 141), pixel, result -> {
                        time[2] = result;
                        copied.countDown();
                    }, new Handler(Looper.getMainLooper()));
                });
                screen.target.setBackgroundColor(color);
            };
        });
        long down = inject(0, MotionEvent.ACTION_DOWN);
        SystemClock.sleep(36);
        long up = inject(down, MotionEvent.ACTION_UP);
        check(copied.await(3, TimeUnit.SECONDS), "no committed frame");
        check(time[2] == PixelCopy.SUCCESS && pixel.getPixel(0, 0) == color, "pixel mismatch");
        check("DU".contentEquals(sink.events), "unexpected events " + sink.events);
        check(time[0] - sink.pressedAt >= (baseline ? 100 : 50), "tap released too early");
        return (sink.pressedAt - up) + "," + (time[0] - up) + "," + (time[1] - up);
    }

    // Deliver queued input in one turn. A slow UI must not merge taps or turn a swipe into a drag.
    private String replay(boolean baseline, boolean absolute, int scenario) {
        NvConnection sink = new NvConnection();
        runOnMainSync(() -> {
            TouchContext t = screen.touch = context(baseline, sink, absolute);
            t.setPointerCount(1);
            t.touchDownEvent(10, 10, 0, true);
            if (scenario == 0) t.cancelTouch();
            if (scenario != 4) t.touchUpEvent(10, 10, 30);
            if (scenario == 1 || scenario == 2) {
                t.touchDownEvent(10, 10, 55, true);
                t.touchUpEvent(scenario == 1 ? 10 : 110, 10, 80);
            }
            if (scenario == 3) {
                t.cancelTouch();
                t.cancelTouch();
            }
            if (scenario == 5) {
                t.touchDownEvent(10, 10, 55, true);
                sink.events.append('|'); // State immediately after a new DOWN and before other fingers join.
                t.cancelTouch(); // FlashLink takes over for a two-finger right-click.
            }
        });
        SystemClock.sleep(scenario == 4 ? 750 : 135);
        runOnMainSync(() -> {
            if (scenario == 4) {
                screen.touch.touchMoveEvent(110, 10, 760);
                screen.touch.touchUpEvent(110, 10, 810);
            }
            screen.touch.cancelTouch();
        });
        return sink.events.toString();
    }

    @Override public void onCreate(Bundle args) {
        endpoint = args == null ? null : args.getString("echo");
        start();
    }

    private String echo() throws Exception {
        StringBuilder rows = new StringBuilder();
        try (EchoTest echo = new EchoTest(endpoint)) {
            runOnMainSync(() -> echo.attach(screen));
            echo.start();
            for (int round = -1; round < 12; round++) {
                for (boolean old : new boolean[]{true, false, false, true}) {
                    CountDownLatch released = new CountDownLatch(1);
                    NvConnection sink = new NvConnection();
                    long[] sent = {0};
                    runOnMainSync(() -> {
                        screen.touch = context(old, sink, false);
                        sink.onRelease = () -> {
                            sent[0] = SystemClock.uptimeMillis();
                            released.countDown();
                        };
                    });
                    long down = inject(0, MotionEvent.ACTION_DOWN);
                    SystemClock.sleep(36);
                    long up = inject(down, MotionEvent.ACTION_UP);
                    check(released.await(2, TimeUnit.SECONDS), "missing release");
                    long visible = echo.exchange();
                    if (round >= 0) rows.append("\necho,").append(old ? "base" : "head").append(',')
                            .append(round).append(',').append(visible - down).append(',')
                            .append(visible - up).append(',').append(visible - sent[0]);
                }
            }
        }
        return rows.toString();
    }

    @Override public void onStart() {
        Bundle result = new Bundle();
        try {
            screen = (Screen)startActivitySync(new Intent(getTargetContext(), Screen.class)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
            waitForIdleSync();
            if (endpoint != null) {
                result.putString("echo", echo());
                result.putString("result", "PASS");
                finish(Activity.RESULT_OK, result);
                return;
            }
            StringBuilder rows = new StringBuilder("version,round,press_ms,release_ms,commit_ms");
            for (int block = -1; block < 24; block++) {
                for (boolean old : new boolean[]{true, false, false, true}) {
                    String measurement = sample(old);
                    if (block >= 0) rows.append("\n").append(old ? "base" : "head").append(',')
                            .append(block).append(',').append(measurement);
                }
            }
            result.putString("timings", rows.toString());
            result.putString("sync", SyncTest.run(screen.target));
            for (boolean absolute : new boolean[]{false, true}) {
                String move = absolute ? "P" : "M";
                String[] expected = {"", "DUDU", "DU" + move, "DU", "D" + move + "U", "DU|"};
                for (int i = 0; i < expected.length; i++) {
                    String old = replay(true, absolute, i), current = replay(false, absolute, i);
                    result.putString("case_" + move + i, old + " -> " + current);
                    check(expected[i].equals(current), "case " + move + i + ": " + current);
                }
            }
            result.putString("result", "PASS");
            finish(Activity.RESULT_OK, result);
        } catch (Throwable error) {
            result.putString("error", error.toString());
            finish(Activity.RESULT_CANCELED, result);
        }
    }
}
