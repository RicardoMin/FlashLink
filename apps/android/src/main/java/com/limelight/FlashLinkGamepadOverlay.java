// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.content.Context;
import android.content.res.ColorStateList;
import android.graphics.Rect;
import android.graphics.Region;
import android.os.Build;
import android.view.DisplayCutout;
import android.view.Gravity;
import android.view.MotionEvent;
import android.view.View;
import android.view.ViewConfiguration;
import android.view.WindowInsets;
import android.widget.FrameLayout;
import android.widget.LinearLayout;
import android.widget.SeekBar;
import android.widget.TextView;

import java.util.EnumMap;
import java.util.Map;

/**
 * Translucent on-screen virtual wheel and virtual gamepad overlay pinned over the stream.
 *
 * Only active control views consume touches; the container itself is non-clickable with motion
 * event splitting enabled so simultaneous wheel, shortcut, and stream-touch gestures never clash.
 */
final class FlashLinkGamepadOverlay extends FrameLayout {
    private static final int WHEEL_BASE_DP = 148;
    private static final int RIGHT_STICK_BASE_DP = 136;
    private static final int FACE_CLUSTER_BASE_DP = 154;
    private static final int DPAD_BASE_DP = 136;
    private static final int TRIGGER_W_DP = 72;
    private static final int TRIGGER_H_DP = 44;
    private static final int BUMPER_W_DP = 72;
    private static final int BUMPER_H_DP = 38;
    private static final int MENU_W_DP = 58;
    private static final int MENU_H_DP = 32;
    private static final int STICK_CLICK_W_DP = 48;
    private static final int STICK_CLICK_H_DP = 38;

    private static final int SRC_DPAD = 1;
    private static final int SRC_FACE = 2;
    private static final int SRC_LB = 3;
    private static final int SRC_RB = 4;
    private static final int SRC_BACK = 5;
    private static final int SRC_START = 6;
    private static final int SRC_L3 = 7;
    private static final int SRC_R3 = 8;

    interface HostSink {
        void sendVirtualKey(int vk, boolean down);
        void sendGamepadState(int buttonFlags,
                              short leftStickX, short leftStickY,
                              short rightStickX, short rightStickY,
                              byte leftTrigger, byte rightTrigger);
    }

    private static final class Slot {
        final FlashLinkGamepadLayout.ElementId id;
        final View view;
        final int baseWidthDp;
        final int baseHeightDp;
        final Runnable cancelTouch;
        final EditVisualUpdater editVisual;
        final AppearanceUpdater appearance;
        boolean dragging;

        Slot(FlashLinkGamepadLayout.ElementId id, View view, int baseWidthDp, int baseHeightDp,
             Runnable cancelTouch, EditVisualUpdater editVisual, AppearanceUpdater appearance) {
            this.id = id;
            this.view = view;
            this.baseWidthDp = baseWidthDp;
            this.baseHeightDp = baseHeightDp;
            this.cancelTouch = cancelTouch;
            this.editVisual = editVisual;
            this.appearance = appearance;
        }
    }

    interface EditVisualUpdater {
        void update(boolean editing, boolean selected);
    }

    interface AppearanceUpdater {
        void update(float opacity, boolean haptic);
    }

    private final FlashLinkDesign.Palette palette;
    private final FlashLinkGamepadStore store;
    private final FlashLinkGamepadState gamepadState;
    private final FlashLinkVirtualWheelLogic wheelLogic;
    private final FlashLinkVirtualWheelLogic rightStickLogic;
    private final Rect safe = new Rect();
    private final int[] location = new int[2];
    private final int[] rootLocation = new int[2];
    private final int slop;
    private final EnumMap<FlashLinkGamepadLayout.ElementId, Slot> slots =
            new EnumMap<>(FlashLinkGamepadLayout.ElementId.class);

    private final LinearLayout editBar;
    private final TextView editTitle;
    private final SeekBar elementScaleBar;
    private final TextView elementScaleValue;
    private final TextView hideElementBtn;
    private final TextView restoreHiddenBtn;

    private boolean layerVisible = true;
    private boolean editing;
    private FlashLinkGamepadLayout.ElementId selectedId = FlashLinkGamepadLayout.ElementId.WHEEL;
    private int dragPointer = MotionEvent.INVALID_POINTER_ID;
    private Slot dragSlot;
    private float dragGrabX, dragGrabY;
    private int dragInitialLeft, dragInitialTop;
    private boolean dragMoved;

    FlashLinkGamepadOverlay(Context context, FlashLinkGamepadStore store, HostSink sink) {
        super(context);
        this.store = store;
        this.palette = FlashLinkDesign.overVideo(context);
        this.slop = ViewConfiguration.get(context).getScaledTouchSlop();

        setClickable(false);
        setFocusable(false);
        setFocusableInTouchMode(false);
        setMotionEventSplittingEnabled(true);

        gamepadState = new FlashLinkGamepadState(sink::sendGamepadState);
        wheelLogic = new FlashLinkVirtualWheelLogic(
                sink::sendVirtualKey,
                gamepadState::setLeftStick);
        wheelLogic.setMode(store.wheelMode());
        rightStickLogic = new FlashLinkVirtualWheelLogic(
                null,
                gamepadState::setRightStick);
        rightStickLogic.setMode(FlashLinkVirtualWheelLogic.MappingMode.LEFT_STICK);

        // Primary directional wheel (WASD / Arrows / Left Analog Stick).
        FlashLinkVirtualWheelView wheelView = new FlashLinkVirtualWheelView(
                context, palette, wheelLogic, false,
                (v, event) -> handleEditTouch(FlashLinkGamepadLayout.ElementId.WHEEL, event));
        registerSlot(new Slot(
                FlashLinkGamepadLayout.ElementId.WHEEL, wheelView,
                WHEEL_BASE_DP, WHEEL_BASE_DP,
                wheelView::cancelTouch,
                wheelView::setEditState,
                (opacity, haptic) -> {
                    wheelView.setOverlayOpacity(opacity);
                    wheelView.setHapticEnabled(haptic);
                }));

        // Right analog stick (always analog).
        FlashLinkVirtualWheelView rightStickView = new FlashLinkVirtualWheelView(
                context, palette, rightStickLogic, true,
                (v, event) -> handleEditTouch(FlashLinkGamepadLayout.ElementId.RIGHT_STICK, event));
        registerSlot(new Slot(
                FlashLinkGamepadLayout.ElementId.RIGHT_STICK, rightStickView,
                RIGHT_STICK_BASE_DP, RIGHT_STICK_BASE_DP,
                rightStickView::cancelTouch,
                rightStickView::setEditState,
                (opacity, haptic) -> {
                    rightStickView.setOverlayOpacity(opacity);
                    rightStickView.setHapticEnabled(haptic);
                }));

        // 8-way D-Pad.
        FlashLinkDpadView dpadView = new FlashLinkDpadView(
                context, palette,
                flags -> gamepadState.setSourceButtons(SRC_DPAD, flags),
                (v, event) -> handleEditTouch(FlashLinkGamepadLayout.ElementId.DPAD, event));
        registerSlot(new Slot(
                FlashLinkGamepadLayout.ElementId.DPAD, dpadView,
                DPAD_BASE_DP, DPAD_BASE_DP,
                dpadView::cancelTouch,
                dpadView::setEditState,
                dpadView::setAppearance));

        // ABXY diamond face button cluster.
        FlashLinkFaceButtonsView faceButtonsView = new FlashLinkFaceButtonsView(
                context, palette,
                flags -> gamepadState.setSourceButtons(SRC_FACE, flags),
                (v, event) -> handleEditTouch(FlashLinkGamepadLayout.ElementId.FACE_BUTTONS, event));
        registerSlot(new Slot(
                FlashLinkGamepadLayout.ElementId.FACE_BUTTONS, faceButtonsView,
                FACE_CLUSTER_BASE_DP, FACE_CLUSTER_BASE_DP,
                faceButtonsView::cancelTouch,
                faceButtonsView::setEditState,
                faceButtonsView::setAppearance));

        // Triggers & bumpers.
        registerButton(context, FlashLinkGamepadLayout.ElementId.LT, "LT",
                FlashLinkGamepadButtonView.Variant.TRIGGER, TRIGGER_W_DP, TRIGGER_H_DP,
                gamepadState::setLeftTrigger);
        registerButton(context, FlashLinkGamepadLayout.ElementId.RT, "RT",
                FlashLinkGamepadButtonView.Variant.TRIGGER, TRIGGER_W_DP, TRIGGER_H_DP,
                gamepadState::setRightTrigger);
        registerButton(context, FlashLinkGamepadLayout.ElementId.LB, "LB",
                FlashLinkGamepadButtonView.Variant.BUMPER, BUMPER_W_DP, BUMPER_H_DP,
                pressed -> gamepadState.setSourceButtons(SRC_LB, pressed ? FlashLinkGamepadState.LB_FLAG : 0));
        registerButton(context, FlashLinkGamepadLayout.ElementId.RB, "RB",
                FlashLinkGamepadButtonView.Variant.BUMPER, BUMPER_W_DP, BUMPER_H_DP,
                pressed -> gamepadState.setSourceButtons(SRC_RB, pressed ? FlashLinkGamepadState.RB_FLAG : 0));

        // System & stick-click pills.
        registerButton(context, FlashLinkGamepadLayout.ElementId.BACK, "Back",
                FlashLinkGamepadButtonView.Variant.COMPACT, MENU_W_DP, MENU_H_DP,
                pressed -> gamepadState.setSourceButtons(SRC_BACK, pressed ? FlashLinkGamepadState.BACK_FLAG : 0));
        registerButton(context, FlashLinkGamepadLayout.ElementId.START, "Start",
                FlashLinkGamepadButtonView.Variant.COMPACT, MENU_W_DP, MENU_H_DP,
                pressed -> gamepadState.setSourceButtons(SRC_START, pressed ? FlashLinkGamepadState.PLAY_FLAG : 0));
        registerButton(context, FlashLinkGamepadLayout.ElementId.L3, "L3",
                FlashLinkGamepadButtonView.Variant.COMPACT, STICK_CLICK_W_DP, STICK_CLICK_H_DP,
                pressed -> gamepadState.setSourceButtons(SRC_L3, pressed ? FlashLinkGamepadState.LS_CLK_FLAG : 0));
        registerButton(context, FlashLinkGamepadLayout.ElementId.R3, "R3",
                FlashLinkGamepadButtonView.Variant.COMPACT, STICK_CLICK_W_DP, STICK_CLICK_H_DP,
                pressed -> gamepadState.setSourceButtons(SRC_R3, pressed ? FlashLinkGamepadState.RS_CLK_FLAG : 0));

        // Floating top edit toolbar (shown only during layout editing).
        editBar = new LinearLayout(context);
        editBar.setOrientation(LinearLayout.VERTICAL);
        editBar.setPadding(dp(12), dp(8), dp(12), dp(8));
        editBar.setBackground(FlashLinkDesign.outlined(
                FlashLinkDesign.alpha(palette.surface, 0.94f),
                palette.accent, FlashLinkDesign.RADIUS_MD, context));
        editBar.setElevation(dp(8));
        editBar.setClickable(true);
        editBar.setFocusable(false);
        editBar.setVisibility(GONE);

        LinearLayout headerRow = new LinearLayout(context);
        headerRow.setOrientation(LinearLayout.HORIZONTAL);
        headerRow.setGravity(Gravity.CENTER_VERTICAL);

        editTitle = new TextView(context);
        editTitle.setTextSize(13);
        editTitle.setTextColor(palette.ink);
        editTitle.setSingleLine(true);
        headerRow.addView(editTitle, new LinearLayout.LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f));

        hideElementBtn = editPill("隐藏", palette.muted, this::hideSelectedElement);
        LinearLayout.LayoutParams pillParams = new LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, dp(30));
        pillParams.setMarginEnd(dp(6));
        headerRow.addView(hideElementBtn, pillParams);

        restoreHiddenBtn = editPill("恢复隐藏", palette.accentText, () -> {
            store.showAllForCurrentPreset();
            syncFromStore();
        });
        LinearLayout.LayoutParams restoreParams = new LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, dp(30));
        restoreParams.setMarginEnd(dp(6));
        headerRow.addView(restoreHiddenBtn, restoreParams);

        TextView resetBtn = editPill("重置", palette.muted, () -> {
            store.resetLayout();
            syncFromStore();
        });
        LinearLayout.LayoutParams resetParams = new LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, dp(30));
        resetParams.setMarginEnd(dp(6));
        headerRow.addView(resetBtn, resetParams);

        TextView doneBtn = editPill("完成", palette.accentText, () -> setEditing(false));
        doneBtn.setBackground(FlashLinkDesign.pressable(
                FlashLinkDesign.alpha(palette.accent, 0.22f), palette.accent,
                FlashLinkDesign.RADIUS_SM, FlashLinkDesign.alpha(palette.accent, 0.36f), context));
        headerRow.addView(doneBtn, new LinearLayout.LayoutParams(LayoutParams.WRAP_CONTENT, dp(30)));

        editBar.addView(headerRow, new LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT));

        LinearLayout sliderRow = new LinearLayout(context);
        sliderRow.setOrientation(LinearLayout.HORIZONTAL);
        sliderRow.setGravity(Gravity.CENTER_VERTICAL);
        sliderRow.setPadding(0, dp(4), 0, 0);

        TextView scaleLabel = new TextView(context);
        scaleLabel.setText("尺寸");
        scaleLabel.setTextSize(12);
        scaleLabel.setTextColor(palette.muted);
        sliderRow.addView(scaleLabel, new LinearLayout.LayoutParams(dp(34), LayoutParams.WRAP_CONTENT));

        elementScaleBar = new SeekBar(context);
        elementScaleBar.setMax(Math.round((FlashLinkGamepadLayout.MAX_ELEMENT_SCALE
                - FlashLinkGamepadLayout.MIN_ELEMENT_SCALE) * 100f));
        elementScaleBar.setThumbTintList(ColorStateList.valueOf(palette.accent));
        elementScaleBar.setProgressTintList(ColorStateList.valueOf(palette.accent));
        elementScaleBar.setProgressBackgroundTintList(ColorStateList.valueOf(palette.outline));
        elementScaleBar.setFocusable(false);
        elementScaleBar.setOnSeekBarChangeListener(new SeekBar.OnSeekBarChangeListener() {
            @Override public void onProgressChanged(SeekBar bar, int progress, boolean fromUser) {
                if (!fromUser || selectedId == null) return;
                float scale = FlashLinkGamepadLayout.MIN_ELEMENT_SCALE + progress / 100f;
                store.setElementScale(selectedId, scale);
                updateEditBar();
            }
            @Override public void onStartTrackingTouch(SeekBar bar) {}
            @Override public void onStopTrackingTouch(SeekBar bar) {}
        });
        sliderRow.addView(elementScaleBar, new LinearLayout.LayoutParams(0, dp(30), 1f));

        elementScaleValue = new TextView(context);
        elementScaleValue.setTextSize(12);
        elementScaleValue.setTextColor(palette.ink);
        elementScaleValue.setGravity(Gravity.END | Gravity.CENTER_VERTICAL);
        sliderRow.addView(elementScaleValue, new LinearLayout.LayoutParams(dp(42), LayoutParams.WRAP_CONTENT));

        editBar.addView(sliderRow, new LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT));
        addView(editBar, new LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT,
                Gravity.TOP | Gravity.CENTER_HORIZONTAL));

        store.addListener(this::syncFromStore);
        syncFromStore();
    }

    private void registerButton(Context context, FlashLinkGamepadLayout.ElementId id, String label,
                                FlashLinkGamepadButtonView.Variant variant, int widthDp, int heightDp,
                                FlashLinkGamepadButtonView.PressListener listener) {
        FlashLinkGamepadButtonView view = new FlashLinkGamepadButtonView(
                context, palette, label, variant, listener,
                (v, event) -> handleEditTouch(id, event));
        registerSlot(new Slot(id, view, widthDp, heightDp,
                view::cancelTouch, view::setEditState, view::setAppearance));
    }

    private void registerSlot(Slot slot) {
        slots.put(slot.id, slot);
        addView(slot.view, new LayoutParams(dp(slot.baseWidthDp), dp(slot.baseHeightDp),
                Gravity.TOP | Gravity.LEFT));
    }

    FlashLinkGamepadStore store() {
        return store;
    }

    boolean editing() {
        return editing;
    }

    void setEditing(boolean editing) {
        if (this.editing == editing) return;
        this.editing = editing;
        releaseAll();
        cancelDrag();
        if (editing && !store.overlayActive()) {
            store.toggleOverlay(true);
        }
        ensureValidSelection();
        applyVisualState();
    }

    boolean exitEditing() {
        if (!editing) return false;
        setEditing(false);
        return true;
    }

    void setLayerVisible(boolean visible) {
        layerVisible = visible;
        if (!visible) {
            setEditing(false);
            releaseAll();
        }
        applyVisualState();
    }

    boolean holdsVirtualKey(int vk) {
        return wheelLogic.holdsVirtualKey(vk);
    }

    void releaseAll() {
        for (Slot slot : slots.values()) {
            slot.cancelTouch.run();
        }
        wheelLogic.release();
        rightStickLogic.release();
        gamepadState.releaseAll();
    }

    private void syncFromStore() {
        FlashLinkVirtualWheelLogic.MappingMode desiredMode = store.wheelMode();
        if (wheelLogic.mode() != desiredMode) {
            wheelLogic.setMode(desiredMode);
            Slot wheel = slots.get(FlashLinkGamepadLayout.ElementId.WHEEL);
            if (wheel != null) wheel.view.invalidate();
        }
        if (!store.overlayActive()) {
            editing = false;
            releaseAll();
        }
        ensureValidSelection();
        applyVisualState();
    }

    private void ensureValidSelection() {
        if (selectedId != null && isSlotShown(selectedId)) return;
        selectedId = null;
        for (Map.Entry<FlashLinkGamepadLayout.ElementId, Slot> entry : slots.entrySet()) {
            if (isSlotShown(entry.getKey())) {
                selectedId = entry.getKey();
                return;
            }
        }
    }

    private boolean isSlotShown(FlashLinkGamepadLayout.ElementId id) {
        return store.overlayActive() && slots.containsKey(id) && store.profile().element(id).visible;
    }

    private void hideSelectedElement() {
        if (selectedId == null) return;
        // Keep at least one control visible so the user cannot hide everything by accident.
        int visibleCount = 0;
        for (FlashLinkGamepadLayout.ElementId id : slots.keySet()) {
            if (isSlotShown(id)) visibleCount++;
        }
        if (visibleCount <= 1) return;
        store.setElementVisible(selectedId, false);
        ensureValidSelection();
        applyVisualState();
    }

    private void applyVisualState() {
        boolean anyVisible = false;
        float opacity = store.opacity();
        boolean haptic = store.hapticEnabled();
        for (Map.Entry<FlashLinkGamepadLayout.ElementId, Slot> entry : slots.entrySet()) {
            FlashLinkGamepadLayout.ElementId id = entry.getKey();
            Slot slot = entry.getValue();
            boolean show = layerVisible && isSlotShown(id);
            if (show) anyVisible = true;
            slot.view.setVisibility(show ? VISIBLE : GONE);
            slot.appearance.update(opacity, haptic);
            slot.editVisual.update(editing, editing && id == selectedId);
        }
        boolean overlayVisible = layerVisible && store.overlayActive() && anyVisible;
        setVisibility(overlayVisible ? VISIBLE : GONE);
        editBar.setVisibility(overlayVisible && editing ? VISIBLE : GONE);
        if (overlayVisible && editing) {
            updateEditBar();
        }
        requestLayout();
    }

    private void updateEditBar() {
        if (selectedId != null) {
            FlashLinkGamepadLayout.ElementConfig cfg = store.profile().element(selectedId);
            editTitle.setText("拖动调整 · " + selectedId.label);
            int progress = Math.round((cfg.scale - FlashLinkGamepadLayout.MIN_ELEMENT_SCALE) * 100f);
            elementScaleBar.setProgress(Math.max(0, Math.min(elementScaleBar.getMax(), progress)));
            elementScaleValue.setText(Math.round(cfg.scale * 100f) + "%");
            elementScaleBar.setEnabled(true);
        } else {
            editTitle.setText("拖动调整布局");
            elementScaleBar.setEnabled(false);
            elementScaleValue.setText("—");
        }
        int visibleCount = 0;
        for (FlashLinkGamepadLayout.ElementId id : slots.keySet()) {
            if (isSlotShown(id)) visibleCount++;
        }
        boolean canHide = selectedId != null && visibleCount > 1;
        hideElementBtn.setVisibility(canHide ? VISIBLE : GONE);
        boolean hasHidden = store.profile().hiddenCountForCurrentPreset() > 0;
        restoreHiddenBtn.setVisibility(hasHidden ? VISIBLE : GONE);
    }

    private boolean handleEditTouch(FlashLinkGamepadLayout.ElementId id, MotionEvent event) {
        Slot slot = slots.get(id);
        if (slot == null) return false;
        switch (event.getActionMasked()) {
            case MotionEvent.ACTION_DOWN:
                selectedId = id;
                dragPointer = event.getPointerId(0);
                dragSlot = slot;
                dragGrabX = event.getX();
                dragGrabY = event.getY();
                dragInitialLeft = slot.view.getLeft();
                dragInitialTop = slot.view.getTop();
                dragMoved = false;
                applyVisualState();
                return true;
            case MotionEvent.ACTION_MOVE: {
                if (dragSlot != slot || dragPointer == MotionEvent.INVALID_POINTER_ID) return true;
                int index = event.findPointerIndex(dragPointer);
                if (index >= 0) updateDrag(slot, event.getX(index), event.getY(index));
                return true;
            }
            case MotionEvent.ACTION_POINTER_UP:
            case MotionEvent.ACTION_UP: {
                if (dragSlot != slot || dragPointer == MotionEvent.INVALID_POINTER_ID) return true;
                int index = event.getActionIndex();
                if (event.getPointerId(index) != dragPointer) return true;
                updateDrag(slot, event.getX(index), event.getY(index));
                if (slot.dragging) {
                    FlashLinkGamepadLayout.ElementConfig cfg = store.profile().element(id);
                    float fx = FlashLinkVirtualKeyboardGeometry.fraction(
                            slot.view.getLeft(), safe.left, safe.width(), slot.view.getWidth(), cfg.x);
                    float fy = FlashLinkVirtualKeyboardGeometry.fraction(
                            slot.view.getTop(), safe.top, safe.height(), slot.view.getHeight(), cfg.y);
                    store.setElementPosition(id, fx, fy, false);
                }
                cancelDrag();
                return true;
            }
            case MotionEvent.ACTION_CANCEL:
                cancelDrag();
                return true;
            default:
                return true;
        }
    }

    private void updateDrag(Slot slot, float x, float y) {
        float left = slot.view.getLeft() + x - dragGrabX;
        float top = slot.view.getTop() + y - dragGrabY;
        if (!dragMoved && Math.hypot(left - dragInitialLeft, top - dragInitialTop) > slop) {
            dragMoved = true;
        }
        if (dragMoved) {
            if (!slot.dragging) {
                slot.dragging = true;
                requestLayout();
            }
            int w = slot.view.getWidth();
            int h = slot.view.getHeight();
            int l = FlashLinkVirtualKeyboardGeometry.clampPosition(Math.round(left), safe.left, safe.right, w);
            int t = FlashLinkVirtualKeyboardGeometry.clampPosition(Math.round(top), safe.top, safe.bottom, h);
            slot.view.layout(l, t, l + w, t + h);
        }
    }

    private void cancelDrag() {
        dragPointer = MotionEvent.INVALID_POINTER_ID;
        dragMoved = false;
        if (dragSlot != null) {
            boolean wasDragging = dragSlot.dragging;
            dragSlot.dragging = false;
            dragSlot = null;
            if (wasDragging) requestLayout();
        }
    }

    @Override public WindowInsets onApplyWindowInsets(WindowInsets insets) {
        requestLayout();
        return super.onApplyWindowInsets(insets);
    }

    @Override public boolean gatherTransparentRegion(Region region) {
        boolean opaque = super.gatherTransparentRegion(region);
        if (editing && region != null && dragSlot != null && dragSlot.dragging) {
            // Keep the dragged control's travel area visible over SurfaceView between layout passes.
            getLocationInWindow(location);
            region.op(location[0] + safe.left, location[1] + safe.top,
                    location[0] + safe.right, location[1] + safe.bottom, Region.Op.DIFFERENCE);
        }
        return opaque;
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
        if (safe.width() > dp(60) && safe.height() > dp(60)) safe.inset(dp(6), dp(6));
    }

    @Override protected void onMeasure(int widthSpec, int heightSpec) {
        int width = MeasureSpec.getSize(widthSpec);
        int height = MeasureSpec.getSize(heightSpec);
        setMeasuredDimension(width, height);
        updateSafeArea(width, height);
        float globalScale = store.globalScale();
        int maxW = Math.max(1, Math.round(safe.width() * 0.48f));
        int maxH = Math.max(1, Math.round(safe.height() * 0.62f));

        for (Slot slot : slots.values()) {
            if (slot.view.getVisibility() != VISIBLE) continue;
            FlashLinkGamepadLayout.ElementConfig cfg = store.profile().element(slot.id);
            float combined = globalScale * cfg.scale;
            int w = Math.max(dp(36), Math.min(maxW, Math.round(dp(slot.baseWidthDp) * combined)));
            int h = Math.max(dp(32), Math.min(maxH, Math.round(dp(slot.baseHeightDp) * combined)));
            slot.view.measure(
                    MeasureSpec.makeMeasureSpec(w, MeasureSpec.EXACTLY),
                    MeasureSpec.makeMeasureSpec(h, MeasureSpec.EXACTLY));
        }

        if (editBar.getVisibility() == VISIBLE) {
            int barWidth = Math.min(Math.max(1, safe.width() - dp(16)), dp(360));
            editBar.measure(
                    MeasureSpec.makeMeasureSpec(barWidth, MeasureSpec.EXACTLY),
                    MeasureSpec.makeMeasureSpec(Math.max(1, safe.height() / 2), MeasureSpec.AT_MOST));
        }
    }

    @Override protected void onLayout(boolean changed, int l, int t, int r, int b) {
        updateSafeArea(r - l, b - t);
        for (Slot slot : slots.values()) {
            if (slot.view.getVisibility() != VISIBLE) continue;
            FlashLinkGamepadLayout.ElementConfig cfg = store.profile().element(slot.id);
            int w = slot.view.getMeasuredWidth();
            int h = slot.view.getMeasuredHeight();
            int x = slot.dragging
                    ? FlashLinkVirtualKeyboardGeometry.clampPosition(slot.view.getLeft(), safe.left, safe.right, w)
                    : FlashLinkVirtualKeyboardGeometry.coordinate(safe.left, safe.width(), w, cfg.x);
            int y = slot.dragging
                    ? FlashLinkVirtualKeyboardGeometry.clampPosition(slot.view.getTop(), safe.top, safe.bottom, h)
                    : FlashLinkVirtualKeyboardGeometry.coordinate(safe.top, safe.height(), h, cfg.y);
            slot.view.layout(x, y, x + w, y + h);
        }
        if (editBar.getVisibility() == VISIBLE) {
            int bw = editBar.getMeasuredWidth();
            int bh = editBar.getMeasuredHeight();
            int bx = safe.left + Math.max(0, (safe.width() - bw) / 2);
            int by = safe.top + dp(6);
            editBar.layout(bx, by, bx + bw, by + bh);
        }
    }

    @Override protected void onDetachedFromWindow() {
        releaseAll();
        cancelDrag();
        super.onDetachedFromWindow();
    }

    private TextView editPill(String text, int color, Runnable action) {
        TextView view = new TextView(getContext());
        view.setText(text);
        view.setTextSize(12);
        view.setTextColor(color);
        view.setGravity(Gravity.CENTER);
        view.setSingleLine(true);
        view.setPadding(dp(10), 0, dp(10), 0);
        view.setFocusable(false);
        view.setBackground(FlashLinkDesign.pressable(
                FlashLinkDesign.alpha(palette.paper, 0.72f), palette.outline,
                FlashLinkDesign.RADIUS_SM, FlashLinkDesign.alpha(palette.accent, 0.24f), getContext()));
        view.setOnClickListener(v -> action.run());
        return view;
    }

    private int dp(int value) {
        return Math.round(getResources().getDisplayMetrics().density * value);
    }
}
