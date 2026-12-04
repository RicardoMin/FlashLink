// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.content.Context;
import android.graphics.Rect;
import android.graphics.Typeface;
import android.graphics.drawable.Drawable;
import android.os.Build;
import android.view.DisplayCutout;
import android.view.Gravity;
import android.view.HapticFeedbackConstants;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.WindowInsets;
import android.widget.FrameLayout;
import android.widget.TextView;

import java.util.ArrayList;
import java.util.List;

/**
 * Translucent shortcut buttons pinned to the stream view.
 *
 * Only the buttons take touches: the container never consumes an event on its own, so the
 * desktop below stays fully clickable and draggable. Positions are stored as fractions of the
 * safe area and restored on the next connection. Long-pressing a button enters edit mode,
 * where dragging moves it and nothing is sent to the host.
 */
final class FlashLinkCustomKeysOverlay extends FrameLayout {
    private static final int BUTTON_HEIGHT_DP = 40;
    private static final int BUTTON_MIN_WIDTH_DP = 52;

    private final FlashLinkDesign.Palette palette;
    private final FlashLinkCustomKeysStore store;
    private final FlashLinkCustomKeys.Sender sender;
    private final Rect safe = new Rect();
    private final int[] location = new int[2];
    private final int[] rootLocation = new int[2];
    private final int slop;
    private final int longPressTimeout;
    private final List<TextView> buttons = new ArrayList<>();
    private final List<FlashLinkCustomKeys.Entry> pinned = new ArrayList<>();
    private final TextView doneChip;

    private boolean layerVisible = true;
    private boolean editing;
    private View draggingView;
    private int pointer = -1;
    private float downX, downY;
    private int initialLeft, initialTop;
    private boolean moved, longPressed;

    private final Runnable longPress = () -> {
        longPressed = true;
        if (!editing) setEditing(true);
    };

    FlashLinkCustomKeysOverlay(Context context, FlashLinkCustomKeysStore store,
                               FlashLinkCustomKeys.Sender sender) {
        super(context);
        this.store = store;
        this.sender = sender;
        palette = FlashLinkDesign.overVideo(context);
        slop = ViewConfiguration.get(context).getScaledTouchSlop();
        longPressTimeout = ViewConfiguration.getLongPressTimeout();
        setClickable(false);
        setFocusable(false);

        doneChip = new TextView(context);
        doneChip.setText("拖动调整位置 · 完成");
        doneChip.setTextSize(13);
        doneChip.setTextColor(palette.accentText);
        doneChip.setGravity(Gravity.CENTER);
        doneChip.setSingleLine(true);
        doneChip.setPadding(dp(16), 0, dp(16), 0);
        doneChip.setBackground(FlashLinkDesign.pressable(
                FlashLinkDesign.alpha(palette.paper, 0.92f), palette.accent,
                FlashLinkDesign.RADIUS_MD, FlashLinkDesign.alpha(palette.accent, 0.24f), context));
        doneChip.setContentDescription("完成调整位置");
        doneChip.setOnClickListener(v -> setEditing(false));
        doneChip.setVisibility(GONE);

        store.addListener(this::rebuild);
        rebuild();
    }

    boolean editing() {
        return editing;
    }

    void setEditing(boolean editing) {
        if (this.editing == editing) return;
        this.editing = editing;
        // Positions cannot be arranged while the buttons are hidden.
        if (editing && !store.shown()) store.setShown(true);
        applyMode();
    }

    /** Leaves edit mode; true when it was active. */
    boolean exitEditing() {
        if (!editing) return false;
        setEditing(false);
        return true;
    }

    void setLayerVisible(boolean visible) {
        layerVisible = visible;
        if (!visible) setEditing(false);
        applyMode();
    }

    private void rebuild() {
        for (TextView button : buttons) {
            removeView(button);
        }
        buttons.clear();
        pinned.clear();
        removeView(doneChip);
        for (FlashLinkCustomKeys.Entry entry : store.entries()) {
            if (!entry.pinned) continue;
            TextView button = createButton(entry);
            buttons.add(button);
            pinned.add(entry);
            addView(button, new LayoutParams(LayoutParams.WRAP_CONTENT, dp(BUTTON_HEIGHT_DP),
                    Gravity.TOP | Gravity.LEFT));
        }
        addView(doneChip, new LayoutParams(LayoutParams.WRAP_CONTENT, dp(36),
                Gravity.TOP | Gravity.CENTER_HORIZONTAL));
        applyMode();
    }

    private TextView createButton(FlashLinkCustomKeys.Entry entry) {
        TextView button = new TextView(getContext());
        button.setText(entry.label);
        button.setTextSize(13);
        button.setTypeface(Typeface.create("sans-serif-medium", Typeface.NORMAL));
        button.setGravity(Gravity.CENTER);
        button.setSingleLine(true);
        button.setMinWidth(dp(BUTTON_MIN_WIDTH_DP));
        button.setPadding(dp(12), 0, dp(12), 0);
        button.setContentDescription(entry.label + "，自定义快捷键");
        button.setOnClickListener(v -> {
            if (editing) return;
            v.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP);
            FlashLinkCustomKeys.send(entry.vk, entry.modifiers, sender);
        });
        button.setOnTouchListener((v, event) -> touchButton(v, entry, event));
        return button;
    }

    private Drawable buttonBackground(boolean active) {
        return FlashLinkDesign.pressable(
                FlashLinkDesign.alpha(palette.paper, active ? 0.88f : 0.52f),
                active ? palette.accent : FlashLinkDesign.alpha(palette.ink, 0.22f),
                FlashLinkDesign.RADIUS_MD,
                FlashLinkDesign.alpha(palette.accent, 0.30f), getContext());
    }

    private void applyMode() {
        boolean visible = layerVisible && store.shown() && !buttons.isEmpty();
        setVisibility(visible ? VISIBLE : GONE);
        doneChip.setVisibility(visible && editing ? VISIBLE : GONE);
        int color = editing ? palette.ink : FlashLinkDesign.alpha(palette.ink, 0.92f);
        for (TextView button : buttons) {
            button.setBackground(buttonBackground(editing));
            button.setTextColor(color);
        }
        requestLayout();
    }

    private boolean touchButton(View view, FlashLinkCustomKeys.Entry entry, MotionEvent event) {
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                pointer = event.getPointerId(0);
                downX = event.getRawX();
                downY = event.getRawY();
                initialLeft = view.getLeft();
                initialTop = view.getTop();
                moved = false;
                longPressed = false;
                view.setPressed(true);
                view.postDelayed(longPress, longPressTimeout);
                return true;
            case MotionEvent.ACTION_MOVE: {
                if (event.getPointerId(0) != pointer) return true;
                float dx = event.getRawX() - downX;
                float dy = event.getRawY() - downY;
                if (!moved && Math.hypot(dx, dy) > slop) {
                    moved = true;
                    view.removeCallbacks(longPress);
                    view.setPressed(false);
                }
                if (moved && editing) {
                    draggingView = view;
                    int width = view.getWidth();
                    int height = view.getHeight();
                    int x = FlashLinkVirtualKeyboardGeometry.clampPosition(
                            initialLeft + Math.round(dx), safe.left, safe.right, width);
                    int y = FlashLinkVirtualKeyboardGeometry.clampPosition(
                            initialTop + Math.round(dy), safe.top, safe.bottom, height);
                    view.layout(x, y, x + width, y + height);
                }
                return true;
            }
            case MotionEvent.ACTION_UP:
            case MotionEvent.ACTION_POINTER_UP: {
                if (event.getPointerId(event.getActionIndex()) != pointer) return true;
                view.removeCallbacks(longPress);
                pointer = -1;
                view.setPressed(false);
                boolean dragged = moved && editing;
                draggingView = null;
                moved = false;
                if (dragged) {
                    store.setPosition(entry.id,
                            FlashLinkVirtualKeyboardGeometry.fraction(view.getLeft(), safe.left,
                                    safe.width(), view.getWidth(), entry.x),
                            FlashLinkVirtualKeyboardGeometry.fraction(view.getTop(), safe.top,
                                    safe.height(), view.getHeight(), entry.y));
                    requestLayout();
                } else if (!longPressed) {
                    view.performClick();
                }
                longPressed = false;
                return true;
            }
            case MotionEvent.ACTION_CANCEL:
                view.removeCallbacks(longPress);
                pointer = -1;
                moved = false;
                longPressed = false;
                draggingView = null;
                view.setPressed(false);
                requestLayout();
                return true;
            default:
                return true;
        }
    }

    @Override public WindowInsets onApplyWindowInsets(WindowInsets insets) {
        requestLayout();
        return super.onApplyWindowInsets(insets);
    }

    private void updateSafeArea(int width, int height) {
        safe.set(0, 0, width, height);
        WindowInsets insets = getRootWindowInsets();
        if (insets != null) {
            int l = insets.getSystemWindowInsetLeft();
            int r = insets.getSystemWindowInsetRight();
            int t = insets.getSystemWindowInsetTop();
            int b = insets.getSystemWindowInsetBottom();
            if (Build.VERSION.SDK_INT >= 28) {
                DisplayCutout cutout = insets.getDisplayCutout();
                if (cutout != null) {
                    l = Math.max(l, cutout.getSafeInsetLeft());
                    r = Math.max(r, cutout.getSafeInsetRight());
                    t = Math.max(t, cutout.getSafeInsetTop());
                    b = Math.max(b, cutout.getSafeInsetBottom());
                }
            }
            View root = getRootView();
            root.getLocationInWindow(rootLocation);
            getLocationInWindow(location);
            int x = location[0] - rootLocation[0];
            int y = location[1] - rootLocation[1];
            if (root.getWidth() > 0 && root.getHeight() > 0) {
                safe.intersect(l - x, t - y, root.getWidth() - r - x, root.getHeight() - b - y);
            }
        }
        if (safe.width() > dp(60) && safe.height() > dp(60)) safe.inset(dp(4), dp(4));
    }

    @Override protected void onMeasure(int widthSpec, int heightSpec) {
        int width = MeasureSpec.getSize(widthSpec);
        int height = MeasureSpec.getSize(heightSpec);
        setMeasuredDimension(width, height);
        updateSafeArea(width, height);
        int available = Math.max(1, safe.width());
        for (TextView button : buttons) {
            button.measure(MeasureSpec.makeMeasureSpec(available, MeasureSpec.AT_MOST),
                    MeasureSpec.makeMeasureSpec(dp(BUTTON_HEIGHT_DP), MeasureSpec.EXACTLY));
        }
        if (doneChip.getVisibility() == VISIBLE) {
            doneChip.measure(MeasureSpec.makeMeasureSpec(available, MeasureSpec.AT_MOST),
                    MeasureSpec.makeMeasureSpec(dp(36), MeasureSpec.EXACTLY));
        }
    }

    @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
        updateSafeArea(r - l, b - t);
        for (int i = 0; i < buttons.size(); i++) {
            TextView button = buttons.get(i);
            FlashLinkCustomKeys.Entry entry = pinned.get(i);
            int width = button.getMeasuredWidth();
            int height = button.getMeasuredHeight();
            // A layout pass during a drag must not snap the button back to its saved spot.
            int x = button == draggingView
                    ? FlashLinkVirtualKeyboardGeometry.clampPosition(button.getLeft(), safe.left, safe.right, width)
                    : FlashLinkVirtualKeyboardGeometry.coordinate(safe.left, safe.width(), width, entry.x);
            int y = button == draggingView
                    ? FlashLinkVirtualKeyboardGeometry.clampPosition(button.getTop(), safe.top, safe.bottom, height)
                    : FlashLinkVirtualKeyboardGeometry.coordinate(safe.top, safe.height(), height, entry.y);
            button.layout(x, y, x + width, y + height);
        }
        if (doneChip.getVisibility() == VISIBLE) {
            int width = doneChip.getMeasuredWidth();
            int height = doneChip.getMeasuredHeight();
            int x = safe.left + Math.max(0, (safe.width() - width) / 2);
            int y = safe.top + dp(8);
            doneChip.layout(x, y, x + width, y + height);
        }
    }

    private int dp(int value) {
        return Math.round(getResources().getDisplayMetrics().density * value);
    }
}
