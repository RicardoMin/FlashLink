// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.animation.ValueAnimator;
import android.app.AlertDialog;
import android.content.Context;
import android.content.res.ColorStateList;
import android.content.res.Configuration;
import android.graphics.Color;
import android.graphics.Insets;
import android.graphics.drawable.GradientDrawable;
import android.graphics.drawable.RippleDrawable;
import android.os.Build;
import android.provider.Settings;
import android.view.DisplayCutout;
import android.view.Window;
import android.view.WindowInsets;
import android.view.WindowManager;
import android.widget.Button;

/**
 * The pink-blue design tokens and motion rules shared with
 * apps/flashlink/lib/design on the native Android surfaces. Text pairs keep a
 * WCAG AA contrast ratio of at least 4.5:1 in both palettes.
 */
public final class FlashLinkDesign {
    public static final int QUICK = 140;
    public static final int MEDIUM = 240;
    public static final int SLOW = 380;

    public static final float RADIUS_SM = 10;
    public static final float RADIUS_MD = 16;
    public static final float RADIUS_LG = 22;

    /** One light or dark colour set, matching FlPalette. */
    public static final class Palette {
        public final boolean dark;
        public final int ink, muted, paper, surface, outline;
        public final int blue, onBlue, blueSoft, pink, onPink, pinkSoft;
        public final int online, offline, danger;
        public final int[] cover;

        private Palette(boolean dark, int ink, int muted, int paper, int surface, int outline,
                        int blue, int onBlue, int blueSoft, int pink, int onPink, int pinkSoft,
                        int online, int offline, int danger, int[] cover) {
            this.dark = dark;
            this.ink = ink;
            this.muted = muted;
            this.paper = paper;
            this.surface = surface;
            this.outline = outline;
            this.blue = blue;
            this.onBlue = onBlue;
            this.blueSoft = blueSoft;
            this.pink = pink;
            this.onPink = onPink;
            this.pinkSoft = pinkSoft;
            this.online = online;
            this.offline = offline;
            this.danger = danger;
            this.cover = cover;
        }
    }

    public static final Palette LIGHT = new Palette(false,
            0xff2c2228, 0xff7d6d76, 0xfffdf9fb, 0xffffffff, 0x1873445a,
            0xffe47ea8, 0xffffffff, 0xfffdf1f6, 0xffe885ad, 0xffffffff, 0xfffef0f5,
            0xff72c6a1, 0xffc7b8c0, 0xffd95b73,
            new int[]{0xfffff6fa, 0xfffee6f0, 0xfff8cde0});

    public static final Palette DARK = new Palette(true,
            0xfff5eef2, 0xffb5a5ae, 0xff161217, 0xff211b22, 0x26f2cddc,
            0xffee99bc, 0xff421629, 0xff301f29, 0xfff2a2c3, 0xff421629, 0xff38222e,
            0xff82d3b0, 0xff7c6e76, 0xfff28a9d,
            new int[]{0xff3b2331, 0xff522e43, 0xff6e3d59});

    private FlashLinkDesign() {}

    public static Palette of(Context context) {
        int mode = context.getResources().getConfiguration().uiMode
                & Configuration.UI_MODE_NIGHT_MASK;
        return mode == Configuration.UI_MODE_NIGHT_YES ? DARK : LIGHT;
    }

    public static int dp(Context context, float value) {
        return Math.round(value * context.getResources().getDisplayMetrics().density);
    }

    /**
     * Honours "Remove animations" and a zero animator duration scale. The
     * setting is read on demand because users can change it while the app runs.
     */
    public static boolean reduced(Context context) {
        if (Build.VERSION.SDK_INT >= 26 && !ValueAnimator.areAnimatorsEnabled()) {
            return true;
        }
        try {
            return Settings.Global.getFloat(context.getContentResolver(),
                    Settings.Global.ANIMATOR_DURATION_SCALE, 1f) == 0f;
        } catch (RuntimeException unavailable) {
            return false;
        }
    }

    public static int duration(Context context, int milliseconds) {
        return reduced(context) ? 0 : milliseconds;
    }

    /** Blends an accent into a base colour; used for the soft page wash. */
    public static int mix(int base, int accent, float ratio) {
        float blend = Math.max(0f, Math.min(1f, ratio));
        int alpha = Color.alpha(base);
        return Color.argb(alpha,
                Math.round(Color.red(base) + (Color.red(accent) - Color.red(base)) * blend),
                Math.round(Color.green(base) + (Color.green(accent) - Color.green(base)) * blend),
                Math.round(Color.blue(base) + (Color.blue(accent) - Color.blue(base)) * blend));
    }

    public static int alpha(int color, float alpha) {
        return Color.argb(Math.round(255 * Math.max(0f, Math.min(1f, alpha))),
                Color.red(color), Color.green(color), Color.blue(color));
    }

    public static GradientDrawable shape(int color, float radiusDp, Context context) {
        GradientDrawable shape = new GradientDrawable();
        shape.setColor(color);
        shape.setCornerRadius(dp(context, radiusDp));
        return shape;
    }

    public static GradientDrawable outlined(int fill, int strokeColor, float radiusDp, Context context) {
        GradientDrawable shape = shape(fill, radiusDp, context);
        shape.setStroke(Math.max(1, dp(context, 1)), strokeColor);
        return shape;
    }

    public static GradientDrawable circle(int color) {
        GradientDrawable shape = new GradientDrawable();
        shape.setShape(GradientDrawable.OVAL);
        shape.setColor(color);
        return shape;
    }

    public static GradientDrawable gradient(int[] colors, float radiusDp, Context context) {
        GradientDrawable shape = new GradientDrawable(
                GradientDrawable.Orientation.TL_BR, colors);
        shape.setCornerRadius(dp(context, radiusDp));
        return shape;
    }

    /** Rounded pressable surface with a bounded ripple. */
    public static RippleDrawable pressable(int fill, int strokeColor, float radiusDp,
                                           int rippleColor, Context context) {
        GradientDrawable content = strokeColor == Color.TRANSPARENT
                ? shape(fill, radiusDp, context)
                : outlined(fill, strokeColor, radiusDp, context);
        GradientDrawable mask = shape(0xffffffff, radiusDp, context);
        return new RippleDrawable(ColorStateList.valueOf(rippleColor), content, mask);
    }

    /** Rounded translucent dialog used by the in-stream overlays. */
    public static void styleDialog(AlertDialog dialog, Context context, int background,
                                   float radiusDp, int maxWidthDp) {
        Window window = dialog.getWindow();
        if (window == null) return;
        window.setBackgroundDrawable(shape(background, radiusDp, context));
        int available = context.getResources().getDisplayMetrics().widthPixels
                - dp(context, 24);
        int width = Math.min(dp(context, maxWidthDp), available);
        if (width > 0) window.setLayout(width, WindowManager.LayoutParams.WRAP_CONTENT);
    }

    public static void tintDialogButtons(AlertDialog dialog, int accent, int muted) {
        Button positive = dialog.getButton(AlertDialog.BUTTON_POSITIVE);
        if (positive != null) positive.setTextColor(accent);
        Button negative = dialog.getButton(AlertDialog.BUTTON_NEGATIVE);
        if (negative != null) negative.setTextColor(muted);
        Button neutral = dialog.getButton(AlertDialog.BUTTON_NEUTRAL);
        if (neutral != null) neutral.setTextColor(accent);
    }

    /** System bars plus display cutout, in window coordinates. */
    public static int[] safeInsets(WindowInsets insets) {
        if (insets == null) return new int[]{0, 0, 0, 0};
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Insets bars = insets.getInsets(WindowInsets.Type.systemBars());
            Insets cutout = insets.getInsets(WindowInsets.Type.displayCutout());
            return FlashLinkSettingsLayout.safePadding(
                    bars.left, bars.top, bars.right, bars.bottom,
                    cutout.left, cutout.top, cutout.right, cutout.bottom);
        }
        int cutLeft = 0, cutTop = 0, cutRight = 0, cutBottom = 0;
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            DisplayCutout cutout = insets.getDisplayCutout();
            if (cutout != null) {
                cutLeft = cutout.getSafeInsetLeft();
                cutTop = cutout.getSafeInsetTop();
                cutRight = cutout.getSafeInsetRight();
                cutBottom = cutout.getSafeInsetBottom();
            }
        }
        return FlashLinkSettingsLayout.safePadding(
                insets.getSystemWindowInsetLeft(),
                insets.getSystemWindowInsetTop(),
                insets.getSystemWindowInsetRight(),
                insets.getSystemWindowInsetBottom(),
                cutLeft, cutTop, cutRight, cutBottom);
    }
}
