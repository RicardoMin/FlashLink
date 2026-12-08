// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.content.Context;
import android.preference.PreferenceManager;

/** Pointer speed in tenths of the default trackpad speed, plus the trackpad drag gestures. */
public final class FlashLinkTrackpadPreferences {
    public static final String KEY = "flashlink_trackpad_sensitivity_tenths";
    public static final String LONG_PRESS_DRAG_KEY = "flashlink_trackpad_long_press_drag";
    public static final String THREE_FINGER_DRAG_KEY = "flashlink_trackpad_three_finger_drag";
    static final int MIN = 3;
    static final int MAX = 60;
    private static final int DEFAULT = 10;
    private static final boolean DEFAULT_LONG_PRESS_DRAG = true;
    private static final boolean DEFAULT_THREE_FINGER_DRAG = true;

    private FlashLinkTrackpadPreferences() {}

    public static int read(Context context) {
        try {
            return clamp(PreferenceManager.getDefaultSharedPreferences(context).getInt(KEY, DEFAULT));
        } catch (ClassCastException e) {
            return DEFAULT;
        }
    }

    public static void write(Context context, int tenths) {
        PreferenceManager.getDefaultSharedPreferences(context).edit().putInt(KEY, clamp(tenths)).apply();
    }

    /** Holds the left button after a single finger rests in place, then drags. */
    public static boolean longPressDrag(Context context) {
        return PreferenceManager.getDefaultSharedPreferences(context)
                .getBoolean(LONG_PRESS_DRAG_KEY, DEFAULT_LONG_PRESS_DRAG);
    }

    public static void writeLongPressDrag(Context context, boolean enabled) {
        PreferenceManager.getDefaultSharedPreferences(context).edit()
                .putBoolean(LONG_PRESS_DRAG_KEY, enabled).apply();
    }

    /** Holds the left button while three fingers move together. */
    public static boolean threeFingerDrag(Context context) {
        return PreferenceManager.getDefaultSharedPreferences(context)
                .getBoolean(THREE_FINGER_DRAG_KEY, DEFAULT_THREE_FINGER_DRAG);
    }

    public static void writeThreeFingerDrag(Context context, boolean enabled) {
        PreferenceManager.getDefaultSharedPreferences(context).edit()
                .putBoolean(THREE_FINGER_DRAG_KEY, enabled).apply();
    }

    static boolean isDragKey(String key) {
        return LONG_PRESS_DRAG_KEY.equals(key) || THREE_FINGER_DRAG_KEY.equals(key);
    }

    private static int clamp(int tenths) {
        return Math.max(MIN, Math.min(MAX, tenths));
    }

    static String format(int tenths) {
        return (tenths / 10) + "." + (tenths % 10) + "×";
    }
}
