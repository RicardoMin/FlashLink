// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import com.limelight.FlashLinkVirtualKeyboardLayout.Action;
import com.limelight.FlashLinkVirtualKeyboardLayout.Key;
import com.limelight.FlashLinkVirtualKeyboardState.LatchState;

import java.util.ArrayList;
import java.util.Arrays;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

public final class FlashLinkVirtualKeyboardTest {
    private static final class Fixture implements FlashLinkVirtualKeyboardState.Output,
            FlashLinkVirtualKeyboardState.Timer {
        final List<String> events = new ArrayList<>();
        final Map<Runnable, Long> pending = new LinkedHashMap<>();
        final FlashLinkVirtualKeyboardState state = new FlashLinkVirtualKeyboardState(this, this);
        long clock;
        int dockRequests;
        int stateChanges;

        @Override public void keyEvent(int vk, boolean down, byte modifiers) {
            events.add(String.format("0x%02X %s m=%d", vk, down ? "down" : "up", modifiers & 0xFF));
        }
        @Override public void dockRequested() { dockRequests++; }
        @Override public void stateChanged() { stateChanges++; }
        @Override public long now() { return clock; }
        @Override public void at(long uptimeMs, Runnable task) { pending.put(task, uptimeMs); }
        @Override public void remove(Runnable task) { pending.remove(task); }

        void advance(long target) {
            while (!pending.isEmpty()) {
                Map.Entry<Runnable, Long> next = null;
                for (Map.Entry<Runnable, Long> entry : pending.entrySet()) {
                    if (next == null || entry.getValue() < next.getValue()) next = entry;
                }
                if (next.getValue() > target) break;
                clock = next.getValue();
                Runnable task = next.getKey();
                pending.remove(task);
                task.run();
            }
            clock = target;
        }

        void tap(int pointerId, int keyIndex) {
            state.pointerDown(pointerId, keyIndex);
            clock += 20;
            state.pointerUp(pointerId, keyIndex);
        }

        void expect(String... expected) {
            if (!events.equals(Arrays.asList(expected))) {
                throw new AssertionError("Expected " + Arrays.toString(expected) + " but got " + events);
            }
            events.clear();
        }
    }

    private static int findKey(String label) {
        return findKey(label, 0);
    }

    private static int findKey(String label, int occurrence) {
        int seen = 0;
        for (Key key : FlashLinkVirtualKeyboardLayout.KEYS) {
            if (label.equals(key.label)) {
                if (seen == occurrence) return key.index;
                seen++;
            }
        }
        throw new AssertionError("Missing key: " + label + " #" + occurrence);
    }

    private static void verifyLayout() {
        List<Key> keys = FlashLinkVirtualKeyboardLayout.KEYS;
        int pcKeys = 0;
        int dockKeys = 0;
        float[] rowEnd = new float[FlashLinkVirtualKeyboardLayout.ROWS];
        for (Key key : keys) {
            if (key.row < 0 || key.row >= FlashLinkVirtualKeyboardLayout.ROWS) {
                throw new AssertionError("Invalid row for " + key.label);
            }
            if (key.xU + 1e-4f < rowEnd[key.row]) {
                throw new AssertionError("Overlapping key " + key.label + " on row " + key.row);
            }
            rowEnd[key.row] = key.xU + key.widthU;
            if (rowEnd[key.row] > FlashLinkVirtualKeyboardLayout.TOTAL_UNITS + 1e-4f) {
                throw new AssertionError("Row overflow on row " + key.row + ": " + rowEnd[key.row]);
            }
            if (key.action == Action.DOCK) {
                dockKeys++;
            } else {
                pcKeys++;
                if (key.action != Action.FN && key.vk == FlashLinkVirtualKeyboardLayout.VK_NONE) {
                    throw new AssertionError("Missing VK for " + key.label);
                }
            }
        }
        if (pcKeys != 80 || dockKeys != 1) {
            throw new AssertionError("Expected 80 PC keys + 1 dock slot, got " + pcKeys + " + " + dockKeys);
        }
        for (int row : new int[]{0, 1, 2, 3, 5}) {
            if (Math.abs(rowEnd[row] - 16.0f) > 1e-4f) {
                throw new AssertionError("Row " + row + " should end at 16.0U, got " + rowEnd[row]);
            }
        }
        if (Math.abs(rowEnd[4] - 15.0f) > 1e-4f) {
            throw new AssertionError("Row 4 should end at 15.0U (1U empty beside Up), got " + rowEnd[4]);
        }

        // Hit-testing every key center must resolve back to that exact key.
        float gridW = 1600f, gridH = 600f;
        for (Key key : keys) {
            float cx = (key.xU + key.widthU * 0.5f) * 100f;
            float cy = (key.row + 0.5f) * 100f;
            int hit = FlashLinkVirtualKeyboardLayout.hitTest(cx, cy, gridW, gridH);
            if (hit != key.index) {
                throw new AssertionError("Hit test mismatch for " + key.label + ": expected " + key.index + ", got " + hit);
            }
        }
        // Empty slots and gaps must return -1.
        if (FlashLinkVirtualKeyboardLayout.hitTest(112f, 50f, gridW, gridH) != -1) {
            throw new AssertionError("Gap after Esc should not hit a key");
        }
        if (FlashLinkVirtualKeyboardLayout.hitTest(1550f, 450f, gridW, gridH) != -1) {
            throw new AssertionError("Empty slot beside Up arrow should not hit a key");
        }
        if (FlashLinkVirtualKeyboardLayout.hitTest(1275f, 550f, gridW, gridH) != -1) {
            throw new AssertionError("Gap before Left arrow should not hit a key");
        }
    }

    private static void stickyCombos() {
        Fixture f = new Fixture();
        int ctrl = findKey("Ctrl");
        int alt = findKey("Alt", 0);
        int win = findKey("Win");
        int shift = findKey("Shift", 0);
        int c = findKey("C");
        int tab = findKey("Tab");
        int d = findKey("D");
        int esc = findKey("Esc");
        int del = findKey("Del");

        // Ctrl + C
        f.tap(1, ctrl);
        if (f.state.modifierLatch(ctrl) != LatchState.STICKY) throw new AssertionError("Ctrl should be sticky");
        if (!"Ctrl".equals(f.state.activeModifierSummary())) throw new AssertionError("Unexpected badge");
        f.tap(1, c);
        f.expect("0xA2 down m=2", "0x43 down m=2", "0x43 up m=2", "0xA2 up m=0");
        if (f.state.modifierLatch(ctrl) != LatchState.OFF) throw new AssertionError("Ctrl should release after C");

        // Alt + Tab
        f.tap(1, alt);
        f.tap(1, tab);
        f.expect("0xA4 down m=4", "0x09 down m=4", "0x09 up m=4", "0xA4 up m=0");

        // Win + D
        f.tap(1, win);
        f.tap(1, d);
        f.expect("0x5B down m=8", "0x44 down m=8", "0x44 up m=8", "0x5B up m=0");

        // Multi-modifier sticky combo: Ctrl + Shift + Esc
        f.tap(1, ctrl);
        f.tap(1, shift);
        if (!"Ctrl + Shift".equals(f.state.activeModifierSummary())) {
            throw new AssertionError("Unexpected multi badge: " + f.state.activeModifierSummary());
        }
        f.tap(1, esc);
        f.expect("0xA2 down m=2", "0xA0 down m=3", "0x1B down m=3", "0x1B up m=3", "0xA2 up m=1", "0xA0 up m=0");

        // Multi-modifier sticky combo: Ctrl + Alt + Del
        f.tap(1, ctrl);
        f.tap(1, alt);
        f.tap(1, del);
        f.expect("0xA2 down m=2", "0xA4 down m=6", "0x2E down m=6", "0x2E up m=6", "0xA4 up m=2", "0xA2 up m=0");

        // Cancel sticky modifier by tapping again after double-tap window expires.
        f.tap(1, ctrl);
        f.expect("0xA2 down m=2");
        f.clock += FlashLinkVirtualKeyboardState.DOUBLE_TAP_MS + 50;
        f.tap(1, ctrl);
        f.expect("0xA2 up m=0");
        if (f.state.modifierLatch(ctrl) != LatchState.OFF) throw new AssertionError("Late second tap should cancel sticky");
    }

    private static void doubleTapLock() {
        Fixture f = new Fixture();
        int alt = findKey("Alt", 0);
        int tab = findKey("Tab");

        f.tap(1, alt);
        f.clock += 100;
        f.tap(1, alt);
        if (f.state.modifierLatch(alt) != LatchState.LOCKED) throw new AssertionError("Double-tap should lock Alt");
        f.expect("0xA4 down m=4");

        // Multiple Tab presses keep Alt held down.
        f.tap(1, tab);
        f.tap(1, tab);
        f.expect("0x09 down m=4", "0x09 up m=4", "0x09 down m=4", "0x09 up m=4");
        if (f.state.modifierLatch(alt) != LatchState.LOCKED) throw new AssertionError("Alt should stay locked");

        // Next tap unlocks and releases Alt.
        f.tap(1, alt);
        f.expect("0xA4 up m=0");
        if (f.state.modifierLatch(alt) != LatchState.OFF) throw new AssertionError("Alt should unlock");
    }

    private static void twoHandedChordingAndDualShift() {
        Fixture f = new Fixture();
        int lShift = findKey("Shift", 0);
        int rShift = findKey("Shift", 1);
        int a = findKey("A");
        int b = findKey("B");

        // Hold L-Shift with pointer 1, tap A and B with pointer 2, then lift L-Shift.
        f.state.pointerDown(1, lShift);
        f.tap(2, a);
        f.tap(2, b);
        f.state.pointerUp(1, lShift);
        f.expect("0xA0 down m=1", "0x41 down m=1", "0x41 up m=1", "0x42 down m=1", "0x42 up m=1", "0xA0 up m=0");
        if (f.state.modifierLatch(lShift) != LatchState.OFF) {
            throw new AssertionError("Chording should release Shift immediately on lift without sticking");
        }

        // Simultaneous L-Shift and R-Shift: releasing L-Shift keeps MOD_SHIFT active until R-Shift lifts.
        f.state.pointerDown(1, lShift);
        f.state.pointerDown(2, rShift);
        f.tap(3, a);
        f.state.pointerUp(1, lShift);
        f.tap(3, b);
        f.state.pointerUp(2, rShift);
        f.expect(
                "0xA0 down m=1",
                "0xA1 down m=1",
                "0x41 down m=1", "0x41 up m=1",
                "0xA0 up m=1",
                "0x42 down m=1", "0x42 up m=1",
                "0xA1 up m=0");
    }

    private static void fnLayer() {
        Fixture f = new Fixture();
        int fn = findKey("Fn");
        int home = findKey("Home");
        int del = findKey("Del");
        int pgUp = findKey("PgUp");
        int pgDn = findKey("PgDn");
        int rAlt = findKey("Alt", 1);
        int left = findKey("←");
        int right = findKey("→");

        // Sticky Fn + Home -> End
        f.tap(1, fn);
        if (!f.state.isFnActive()) throw new AssertionError("Fn should be active");
        f.tap(1, home);
        f.expect("0x23 down m=0", "0x23 up m=0");
        if (f.state.isFnActive()) throw new AssertionError("Sticky Fn should clear after key");

        // Sticky Fn + Del -> Ins
        f.tap(1, fn);
        f.tap(1, del);
        f.expect("0x2D down m=0", "0x2D up m=0");

        // Sticky Fn + PgUp -> PrtSc (VK_SNAPSHOT = 0x2C), Fn + PgDn -> Pause (0x13)
        f.tap(1, fn);
        f.tap(1, pgUp);
        f.tap(1, fn);
        f.tap(1, pgDn);
        f.expect("0x2C down m=0", "0x2C up m=0", "0x13 down m=0", "0x13 up m=0");

        // Sticky Fn + R-Alt -> Menu (VK_APPS = 0x5D), not Alt modifier!
        f.tap(1, fn);
        f.tap(1, rAlt);
        f.expect("0x5D down m=0", "0x5D up m=0");

        // Locked Fn + arrows -> Home / End
        f.tap(1, fn);
        f.clock += 100;
        f.tap(1, fn);
        if (f.state.modifierLatch(fn) != LatchState.LOCKED) throw new AssertionError("Fn should lock");
        f.tap(1, left);
        f.tap(1, right);
        f.expect("0x24 down m=0", "0x24 up m=0", "0x23 down m=0", "0x23 up m=0");
        f.tap(1, fn);
        if (f.state.isFnActive()) throw new AssertionError("Fn should unlock");
    }

    private static void keyRepeat() {
        Fixture f = new Fixture();
        int ctrl = findKey("Ctrl");
        int bs = findKey("Backspace");
        int esc = findKey("Esc");

        // Sticky Ctrl + hold Backspace repeats with MOD_CTRL held and releases Ctrl on lift.
        f.tap(1, ctrl);
        f.state.pointerDown(1, bs);
        f.expect("0xA2 down m=2", "0x08 down m=2");
        f.advance(f.clock + FlashLinkVirtualKeyboardState.REPEAT_INITIAL_DELAY_MS - 1);
        f.expect();
        f.advance(f.clock + 1);
        f.expect("0x08 up m=2", "0x08 down m=2");
        f.advance(f.clock + FlashLinkVirtualKeyboardState.REPEAT_INTERVAL_MS);
        f.expect("0x08 up m=2", "0x08 down m=2");
        f.state.pointerUp(1, bs);
        f.expect("0x08 up m=2", "0xA2 up m=0");
        if (!f.pending.isEmpty()) throw new AssertionError("Repeat timer should be cancelled on lift");

        // Non-repeatable key (Esc) does not repeat when held.
        f.state.pointerDown(1, esc);
        f.expect("0x1B down m=0");
        f.advance(f.clock + 1000);
        f.expect();
        f.state.pointerUp(1, esc);
        f.expect("0x1B up m=0");
    }

    private static void dockAndReleaseAll() {
        Fixture f = new Fixture();
        int ctrl = findKey("Ctrl");
        int shift = findKey("Shift", 0);
        int left = findKey("←");
        int dock = findKey("收起");
        int fn = findKey("Fn");

        // Sticky Ctrl + locked Shift + sticky Fn + held repeating Left (Fn->Home 0x24) -> releaseAll clears everything.
        f.tap(1, ctrl);
        f.tap(1, shift);
        f.clock += 100;
        f.tap(1, shift);
        f.tap(1, fn);
        f.state.pointerDown(2, left);
        f.expect("0xA2 down m=2", "0xA0 down m=3", "0x24 down m=3");

        f.state.releaseAll();
        f.expect("0x24 up m=3", "0xA2 up m=1", "0xA0 up m=0");
        if (!f.pending.isEmpty()) throw new AssertionError("releaseAll must cancel repeat timers");
        if (f.state.activeModifierMask() != 0 || f.state.isFnActive()) {
            throw new AssertionError("releaseAll must clear all modifiers and Fn");
        }
        // Idempotent second call emits nothing.
        f.state.releaseAll();
        f.expect();

        // Tapping Dock key releases sticky modifier before requesting dock.
        f.tap(1, ctrl);
        f.expect("0xA2 down m=2");
        f.tap(1, dock);
        f.expect("0xA2 up m=0");
        if (f.dockRequests != 1) throw new AssertionError("Expected 1 dock request, got " + f.dockRequests);
    }

    private static void geometryChecks() {
        // Landscape phone (800x360 dp at density 3)
        FlashLinkVirtualKeyboardGeometry.Size land =
                FlashLinkVirtualKeyboardGeometry.measure(2400, 1080, 100, 30, 3f, 1.0f);
        if (land.cardWidth <= 0 || land.cardWidth > 2400 || land.gridHeight <= 0 || land.gridHeight + 100 > 1080) {
            throw new AssertionError("Landscape size out of safe bounds: " + land.cardWidth + "x" + land.gridHeight);
        }

        // Portrait phone (360x760 dp at density 3)
        FlashLinkVirtualKeyboardGeometry.Size port =
                FlashLinkVirtualKeyboardGeometry.measure(1080, 2280, 100, 30, 3f, 1.0f);
        if (port.cardWidth > 1080 || port.cardWidth < 900 || port.gridHeight + 100 > 2280) {
            throw new AssertionError("Portrait size unexpected: " + port.cardWidth + "x" + port.gridHeight);
        }

        // Scaling down makes card narrower; scaling up widens up to safe bounds.
        FlashLinkVirtualKeyboardGeometry.Size small =
                FlashLinkVirtualKeyboardGeometry.measure(2400, 1080, 100, 30, 3f, 0.60f);
        FlashLinkVirtualKeyboardGeometry.Size large =
                FlashLinkVirtualKeyboardGeometry.measure(2400, 1080, 100, 30, 3f, 1.25f);
        if (!(small.cardWidth < land.cardWidth && land.cardWidth < large.cardWidth && large.cardWidth <= 2400)) {
            throw new AssertionError("Scale monotonicity failed: " + small.cardWidth + ", " + land.cardWidth + ", " + large.cardWidth);
        }

        // Clamping & NaN safety
        if (Math.abs(FlashLinkVirtualKeyboardGeometry.clampOpacity(0.1f) - 0.25f) > 1e-4f ||
                Math.abs(FlashLinkVirtualKeyboardGeometry.clampOpacity(Float.NaN) - 0.82f) > 1e-4f ||
                Math.abs(FlashLinkVirtualKeyboardGeometry.clampScale(2.0f) - 1.25f) > 1e-4f) {
            throw new AssertionError("Clamping failed");
        }

        // Position coordinate <-> fraction round-trip
        int pos = FlashLinkVirtualKeyboardGeometry.coordinate(100, 1000, 400, 0.25f);
        if (pos != 250) throw new AssertionError("Expected 250, got " + pos);
        float frac = FlashLinkVirtualKeyboardGeometry.fraction(250, 100, 1000, 400, 0.5f);
        if (Math.abs(frac - 0.25f) > 1e-4f) throw new AssertionError("Expected 0.25, got " + frac);

        // Dock side selection
        if (FlashLinkVirtualKeyboardGeometry.chooseDockSide(100, 400, 0, 1000, true)) {
            throw new AssertionError("Keyboard on left half should dock left");
        }
        if (!FlashLinkVirtualKeyboardGeometry.chooseDockSide(550, 400, 0, 1000, false)) {
            throw new AssertionError("Keyboard on right half should dock right");
        }
        if (FlashLinkVirtualKeyboardGeometry.chooseDockSide(300, 400, 0, 1000, false)) {
            throw new AssertionError("Centered keyboard should keep current side (left)");
        }
    }

    public static void main(String[] args) {
        verifyLayout();
        stickyCombos();
        doubleTapLock();
        twoHandedChordingAndDualShift();
        fnLayer();
        keyRepeat();
        dockAndReleaseAll();
        geometryChecks();
        System.out.println("Virtual keyboard tests passed");
    }
}
