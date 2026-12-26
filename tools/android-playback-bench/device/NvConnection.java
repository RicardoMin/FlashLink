// SPDX-License-Identifier: GPL-3.0-only
package com.limelight.nvstream;

/** Local-only receiver. No sockets, native methods, or desktop input. */
public final class NvConnection {
    public final StringBuilder events = new StringBuilder();
    public Runnable onRelease;
    public long pressedAt;

    public void sendMouseButtonDown(byte button) {
        pressedAt = android.os.SystemClock.uptimeMillis();
        events.append('D');
    }

    public void sendMouseButtonUp(byte button) {
        events.append('U');
        if (onRelease != null) onRelease.run();
    }

    public void sendMouseMove(short x, short y) { events.append('M'); }
    public void sendMouseMoveAsMousePosition(short x, short y, short width, short height) { events.append('P'); }
    public void sendMouseHighResScroll(short delta) { events.append('S'); }
}
