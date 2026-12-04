// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import com.limelight.FlashLinkVirtualKeyboardLayout.Action;
import com.limelight.FlashLinkVirtualKeyboardLayout.Key;

import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;

/**
 * Pure input state machine for the 75% virtual keyboard.
 * Supports multi-touch, single-tap sticky modifiers, double-tap locked modifiers,
 * two-handed chording, local Fn layer, long-press key repeat, and safe releaseAll().
 */
final class FlashLinkVirtualKeyboardState {
    static final long DOUBLE_TAP_MS = 400L;
    static final long REPEAT_INITIAL_DELAY_MS = 420L;
    static final long REPEAT_INTERVAL_MS = 65L;

    enum LatchState { OFF, STICKY, LOCKED }

    interface Output {
        void keyEvent(int vk, boolean down, byte modifiers);
        void dockRequested();
        void stateChanged();
    }

    interface Timer {
        long now();
        void at(long uptimeMs, Runnable task);
        void remove(Runnable task);
    }

    private static final class ModSlot {
        final Key key;
        LatchState latch = LatchState.OFF;
        int heldCount;
        boolean hostDown;
        boolean usedInChord;
        boolean lockedOnDown;
        boolean releaseOnUp;
        long stickyAtMs;

        ModSlot(Key key) {
            this.key = key;
        }

        boolean physicallyHeld() {
            return heldCount > 0;
        }
    }

    private static final class ActiveTouch {
        final int pointerId;
        final int keyIndex;
        final int sentVk;
        final boolean isModifier;
        final boolean isFn;
        final boolean isDock;
        Runnable repeatTask;

        ActiveTouch(int pointerId, int keyIndex, int sentVk, boolean isModifier, boolean isFn, boolean isDock) {
            this.pointerId = pointerId;
            this.keyIndex = keyIndex;
            this.sentVk = sentVk;
            this.isModifier = isModifier;
            this.isFn = isFn;
            this.isDock = isDock;
        }
    }

    private final Output output;
    private final Timer timer;
    private final Map<Integer, ModSlot> modifiers = new LinkedHashMap<>();
    private final Map<Integer, ActiveTouch> activeTouches = new LinkedHashMap<>();
    private final Map<Integer, Integer> downNonModifierVks = new HashMap<>();

    private LatchState fnLatch = LatchState.OFF;
    private int fnHeldCount;
    private boolean fnUsedInChord;
    private boolean fnLockedOnDown;
    private boolean fnReleaseOnUp;
    private long fnStickyAtMs;
    private boolean capsLockIndicator;

    FlashLinkVirtualKeyboardState(Output output, Timer timer) {
        this.output = output;
        this.timer = timer;
        for (Key key : FlashLinkVirtualKeyboardLayout.KEYS) {
            if (key.action == Action.MODIFIER) {
                modifiers.put(key.index, new ModSlot(key));
            }
        }
    }

    void pointerDown(int pointerId, int keyIndex) {
        if (activeTouches.containsKey(pointerId)) {
            pointerCancel(pointerId);
        }
        if (keyIndex < 0 || keyIndex >= FlashLinkVirtualKeyboardLayout.KEYS.size()) return;
        Key key = FlashLinkVirtualKeyboardLayout.KEYS.get(keyIndex);

        if (key.action == Action.DOCK) {
            activeTouches.put(pointerId, new ActiveTouch(pointerId, keyIndex, FlashLinkVirtualKeyboardLayout.VK_NONE,
                    false, false, true));
            output.stateChanged();
            return;
        }

        if (key.action == Action.FN) {
            handleFnDown();
            activeTouches.put(pointerId, new ActiveTouch(pointerId, keyIndex, FlashLinkVirtualKeyboardLayout.VK_NONE,
                    false, true, false));
            output.stateChanged();
            return;
        }

        if (key.action == Action.MODIFIER && !(isFnActive() && key.hasFnAlternate())) {
            handleModifierDown(modifiers.get(keyIndex));
            activeTouches.put(pointerId, new ActiveTouch(pointerId, keyIndex, key.vk, true, false, false));
            output.stateChanged();
            return;
        }

        // Non-modifier key (including Caps Lock and Fn-remapped keys like Fn+RAlt -> Menu).
        markChordingOnHeldModifiers();
        int vk = (isFnActive() && key.hasFnAlternate()) ? key.fnVk : key.vk;
        if (key.action == Action.CAPS_LOCK) {
            capsLockIndicator = !capsLockIndicator;
        }
        ActiveTouch touch = new ActiveTouch(pointerId, keyIndex, vk, false, false, false);
        activeTouches.put(pointerId, touch);
        pressNonModifierVk(vk);
        if (key.repeatable && vk != FlashLinkVirtualKeyboardLayout.VK_NONE) {
            scheduleRepeat(touch, REPEAT_INITIAL_DELAY_MS);
        }
        output.stateChanged();
    }

    void pointerUp(int pointerId, int releaseKeyIndex) {
        ActiveTouch touch = activeTouches.remove(pointerId);
        if (touch == null) return;
        cancelRepeat(touch);

        if (touch.isDock) {
            output.stateChanged();
            if (releaseKeyIndex == touch.keyIndex) {
                releaseAll();
                output.dockRequested();
            }
            return;
        }

        if (touch.isFn) {
            handleFnUp();
            output.stateChanged();
            return;
        }

        if (touch.isModifier) {
            handleModifierUp(modifiers.get(touch.keyIndex));
            output.stateChanged();
            return;
        }

        releaseNonModifierVk(touch.sentVk);
        if (!hasDownNonModifierTouches()) {
            releaseStickyModifiers();
            if (fnLatch == LatchState.STICKY && fnHeldCount == 0) {
                fnLatch = LatchState.OFF;
            }
        }
        output.stateChanged();
    }

    void pointerCancel(int pointerId) {
        ActiveTouch touch = activeTouches.remove(pointerId);
        if (touch == null) return;
        cancelRepeat(touch);

        if (touch.isDock) {
            output.stateChanged();
            return;
        }
        if (touch.isFn) {
            fnHeldCount = Math.max(0, fnHeldCount - 1);
            if (fnHeldCount == 0) {
                fnUsedInChord = false;
                fnLockedOnDown = false;
                fnReleaseOnUp = false;
            }
            output.stateChanged();
            return;
        }
        if (touch.isModifier) {
            ModSlot slot = modifiers.get(touch.keyIndex);
            slot.heldCount = Math.max(0, slot.heldCount - 1);
            if (!slot.physicallyHeld()) {
                slot.usedInChord = false;
                slot.lockedOnDown = false;
                slot.releaseOnUp = false;
                if (slot.latch == LatchState.OFF && slot.hostDown) {
                    releaseModifierHost(slot);
                }
            }
            output.stateChanged();
            return;
        }

        releaseNonModifierVk(touch.sentVk);
        output.stateChanged();
    }

    /**
     * Releases every pressed key, cancels every repeat timer, and clears all sticky/locked
     * modifiers, sending matching KEY_UP packets so no key can stay stuck on Windows.
     */
    void releaseAll() {
        boolean changed = !activeTouches.isEmpty() || !downNonModifierVks.isEmpty()
                || fnLatch != LatchState.OFF || fnHeldCount > 0;

        for (ActiveTouch touch : activeTouches.values()) {
            cancelRepeat(touch);
        }
        activeTouches.clear();

        if (!downNonModifierVks.isEmpty()) {
            List<Integer> vks = new ArrayList<>(downNonModifierVks.keySet());
            downNonModifierVks.clear();
            byte mods = activeModifierMask();
            for (int vk : vks) {
                output.keyEvent(vk, false, mods);
            }
        }

        fnLatch = LatchState.OFF;
        fnHeldCount = 0;
        fnUsedInChord = false;
        fnLockedOnDown = false;
        fnReleaseOnUp = false;

        List<ModSlot> slots = new ArrayList<>(modifiers.values());
        for (int i = slots.size() - 1; i >= 0; i--) {
            ModSlot slot = slots.get(i);
            if (slot.latch != LatchState.OFF || slot.physicallyHeld() || slot.hostDown) {
                changed = true;
            }
            slot.latch = LatchState.OFF;
            slot.heldCount = 0;
            slot.usedInChord = false;
            slot.lockedOnDown = false;
            slot.releaseOnUp = false;
            if (slot.hostDown) {
                releaseModifierHost(slot);
            }
        }

        if (changed) {
            output.stateChanged();
        }
    }

    boolean isKeyPressed(int keyIndex) {
        for (ActiveTouch touch : activeTouches.values()) {
            if (touch.keyIndex == keyIndex) return true;
        }
        return false;
    }

    LatchState modifierLatch(int keyIndex) {
        Key key = FlashLinkVirtualKeyboardLayout.KEYS.get(keyIndex);
        if (key.action == Action.FN) return fnLatch;
        ModSlot slot = modifiers.get(keyIndex);
        return slot != null ? slot.latch : LatchState.OFF;
    }

    boolean isShiftActive() {
        return (activeModifierMask() & FlashLinkVirtualKeyboardLayout.MOD_SHIFT) != 0;
    }

    boolean isFnActive() {
        return fnHeldCount > 0 || fnLatch != LatchState.OFF;
    }

    boolean isCapsLockIndicator() {
        return capsLockIndicator;
    }

    byte activeModifierMask() {
        byte mask = 0;
        for (ModSlot slot : modifiers.values()) {
            if (slot.hostDown) {
                mask |= slot.key.modifierMask;
            }
        }
        return mask;
    }

    /** Human-readable summary of currently latched/held modifiers for the top status strip. */
    String activeModifierSummary() {
        StringBuilder sb = new StringBuilder();
        byte mask = activeModifierMask();
        if ((mask & FlashLinkVirtualKeyboardLayout.MOD_CTRL) != 0) appendBadge(sb, "Ctrl");
        if ((mask & FlashLinkVirtualKeyboardLayout.MOD_META) != 0) appendBadge(sb, "Win");
        if ((mask & FlashLinkVirtualKeyboardLayout.MOD_ALT) != 0) appendBadge(sb, "Alt");
        if ((mask & FlashLinkVirtualKeyboardLayout.MOD_SHIFT) != 0) appendBadge(sb, "Shift");
        if (isFnActive()) appendBadge(sb, "Fn");
        return sb.toString();
    }

    private static void appendBadge(StringBuilder sb, String label) {
        if (sb.length() > 0) sb.append(" + ");
        sb.append(label);
    }

    private void handleModifierDown(ModSlot slot) {
        long now = timer.now();
        boolean firstFinger = slot.heldCount == 0;
        slot.heldCount++;
        if (!firstFinger) return;
        slot.usedInChord = false;
        slot.lockedOnDown = false;
        slot.releaseOnUp = false;

        if (slot.latch == LatchState.OFF) {
            pressModifierHost(slot);
        } else if (slot.latch == LatchState.STICKY) {
            if (now - slot.stickyAtMs <= DOUBLE_TAP_MS) {
                slot.latch = LatchState.LOCKED;
                slot.lockedOnDown = true;
            } else {
                slot.releaseOnUp = true;
            }
        } else if (slot.latch == LatchState.LOCKED) {
            slot.releaseOnUp = true;
        }
    }

    private void handleModifierUp(ModSlot slot) {
        slot.heldCount = Math.max(0, slot.heldCount - 1);
        if (slot.physicallyHeld()) return;
        if (slot.usedInChord) {
            slot.latch = LatchState.OFF;
            if (slot.hostDown) releaseModifierHost(slot);
        } else if (slot.lockedOnDown) {
            slot.latch = LatchState.LOCKED;
        } else if (slot.releaseOnUp) {
            slot.latch = LatchState.OFF;
            if (slot.hostDown) releaseModifierHost(slot);
        } else if (slot.latch == LatchState.OFF) {
            slot.latch = LatchState.STICKY;
            slot.stickyAtMs = timer.now();
        }
        slot.usedInChord = false;
        slot.lockedOnDown = false;
        slot.releaseOnUp = false;
    }

    private void handleFnDown() {
        long now = timer.now();
        boolean firstFinger = fnHeldCount == 0;
        fnHeldCount++;
        if (!firstFinger) return;
        fnUsedInChord = false;
        fnLockedOnDown = false;
        fnReleaseOnUp = false;

        if (fnLatch == LatchState.STICKY) {
            if (now - fnStickyAtMs <= DOUBLE_TAP_MS) {
                fnLatch = LatchState.LOCKED;
                fnLockedOnDown = true;
            } else {
                fnReleaseOnUp = true;
            }
        } else if (fnLatch == LatchState.LOCKED) {
            fnReleaseOnUp = true;
        }
    }

    private void handleFnUp() {
        fnHeldCount = Math.max(0, fnHeldCount - 1);
        if (fnHeldCount > 0) return;
        if (fnUsedInChord) {
            fnLatch = LatchState.OFF;
        } else if (fnLockedOnDown) {
            fnLatch = LatchState.LOCKED;
        } else if (fnReleaseOnUp) {
            fnLatch = LatchState.OFF;
        } else if (fnLatch == LatchState.OFF) {
            fnLatch = LatchState.STICKY;
            fnStickyAtMs = timer.now();
        }
        fnUsedInChord = false;
        fnLockedOnDown = false;
        fnReleaseOnUp = false;
    }

    private void markChordingOnHeldModifiers() {
        for (ModSlot slot : modifiers.values()) {
            if (slot.physicallyHeld()) slot.usedInChord = true;
        }
        if (fnHeldCount > 0) fnUsedInChord = true;
    }

    private void pressModifierHost(ModSlot slot) {
        if (slot.hostDown) return;
        slot.hostDown = true;
        output.keyEvent(slot.key.vk, true, activeModifierMask());
    }

    private void releaseModifierHost(ModSlot slot) {
        if (!slot.hostDown) return;
        slot.hostDown = false;
        output.keyEvent(slot.key.vk, false, activeModifierMask());
    }

    private void releaseStickyModifiers() {
        List<ModSlot> slots = new ArrayList<>(modifiers.values());
        for (int i = slots.size() - 1; i >= 0; i--) {
            ModSlot slot = slots.get(i);
            if (slot.latch == LatchState.STICKY && !slot.physicallyHeld()) {
                slot.latch = LatchState.OFF;
                if (slot.hostDown) releaseModifierHost(slot);
            }
        }
    }

    private void pressNonModifierVk(int vk) {
        if (vk == FlashLinkVirtualKeyboardLayout.VK_NONE) return;
        Integer count = downNonModifierVks.get(vk);
        int next = (count == null ? 0 : count) + 1;
        downNonModifierVks.put(vk, next);
        if (next == 1) {
            output.keyEvent(vk, true, activeModifierMask());
        }
    }

    private void releaseNonModifierVk(int vk) {
        if (vk == FlashLinkVirtualKeyboardLayout.VK_NONE) return;
        Integer count = downNonModifierVks.get(vk);
        if (count == null) return;
        if (count <= 1) {
            downNonModifierVks.remove(vk);
            output.keyEvent(vk, false, activeModifierMask());
        } else {
            downNonModifierVks.put(vk, count - 1);
        }
    }

    private boolean hasDownNonModifierTouches() {
        for (ActiveTouch touch : activeTouches.values()) {
            if (!touch.isModifier && !touch.isFn && !touch.isDock) return true;
        }
        return false;
    }

    private void scheduleRepeat(ActiveTouch touch, long delayMs) {
        Runnable task = () -> {
            if (activeTouches.get(touch.pointerId) != touch) return;
            byte mods = activeModifierMask();
            // Send UP + DOWN so both Sunshine (which ignores duplicate DOWNs while pressed)
            // and other hosts emit reliable continuous repeat without colliding with host repeat.
            output.keyEvent(touch.sentVk, false, mods);
            output.keyEvent(touch.sentVk, true, mods);
            scheduleRepeat(touch, REPEAT_INTERVAL_MS);
        };
        touch.repeatTask = task;
        timer.at(timer.now() + delayMs, task);
    }

    private void cancelRepeat(ActiveTouch touch) {
        if (touch.repeatTask != null) {
            timer.remove(touch.repeatTask);
            touch.repeatTask = null;
        }
    }
}
