// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

public final class FlashLinkGamepadLayoutTest {
    public static void main(String[] args) {
        testPresetsAndHostGamepadDetection();
        testEncodeDecodeRoundTrip();
        testMalformedDecodingAndClamping();
    }

    private static void testPresetsAndHostGamepadDetection() {
        FlashLinkGamepadLayout.Profile profile = new FlashLinkGamepadLayout.Profile();
        assert profile.preset == FlashLinkGamepadLayout.Preset.OFF;
        assert !profile.hasVisibleElement();
        assert !profile.usesHostGamepad();

        // Wheel-only in WASD mode does not require host gamepad driver.
        profile.applyPreset(FlashLinkGamepadLayout.Preset.WHEEL_ONLY);
        assert profile.hasVisibleElement();
        assert profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).visible;
        assert !profile.element(FlashLinkGamepadLayout.ElementId.FACE_BUTTONS).visible;
        assert !profile.usesHostGamepad();

        // Switching wheel to LEFT_STICK activates host gamepad requirement.
        profile.wheelMode = FlashLinkVirtualWheelLogic.MappingMode.LEFT_STICK;
        assert profile.usesHostGamepad();

        // Compact preset enables wheel + ABXY + shoulders/triggers + menu buttons, hides right stick & dpad.
        profile.wheelMode = FlashLinkVirtualWheelLogic.MappingMode.WASD;
        profile.applyPreset(FlashLinkGamepadLayout.Preset.COMPACT);
        assert profile.usesHostGamepad();
        assert profile.element(FlashLinkGamepadLayout.ElementId.FACE_BUTTONS).visible;
        assert profile.element(FlashLinkGamepadLayout.ElementId.LB).visible;
        assert profile.element(FlashLinkGamepadLayout.ElementId.RT).visible;
        assert !profile.element(FlashLinkGamepadLayout.ElementId.RIGHT_STICK).visible;
        assert !profile.element(FlashLinkGamepadLayout.ElementId.DPAD).visible;

        // Custom positions survive preset switches.
        profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).x = 0.15f;
        profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).scale = 1.30f;
        profile.applyPreset(FlashLinkGamepadLayout.Preset.FULL);
        assert Math.abs(profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).x - 0.15f) < 1e-4f;
        assert Math.abs(profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).scale - 1.30f) < 1e-4f;
        assert profile.element(FlashLinkGamepadLayout.ElementId.RIGHT_STICK).visible;
        assert profile.element(FlashLinkGamepadLayout.ElementId.DPAD).visible;
        assert profile.element(FlashLinkGamepadLayout.ElementId.L3).visible;

        // Per-element hiding and restoration.
        profile.element(FlashLinkGamepadLayout.ElementId.L3).visible = false;
        profile.element(FlashLinkGamepadLayout.ElementId.R3).visible = false;
        assert profile.hiddenCountForCurrentPreset() == 2;
        profile.showAllForCurrentPreset();
        assert profile.hiddenCountForCurrentPreset() == 0;

        // Reset restores defaults for active preset.
        profile.opacity = 0.35f;
        profile.resetLayout();
        assert Math.abs(profile.opacity - FlashLinkGamepadLayout.DEFAULT_OPACITY) < 1e-4f;
        assert Math.abs(profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).x
                - FlashLinkGamepadLayout.ElementId.WHEEL.defaultX) < 1e-4f;
    }

    private static void testEncodeDecodeRoundTrip() {
        FlashLinkGamepadLayout.Profile profile = new FlashLinkGamepadLayout.Profile();
        profile.applyPreset(FlashLinkGamepadLayout.Preset.COMPACT);
        profile.wheelMode = FlashLinkVirtualWheelLogic.MappingMode.ARROWS;
        profile.opacity = 0.55f;
        profile.globalScale = 1.15f;
        profile.hapticEnabled = false;
        profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).x = 0.12f;
        profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).y = 0.77f;
        profile.element(FlashLinkGamepadLayout.ElementId.WHEEL).scale = 1.25f;
        profile.element(FlashLinkGamepadLayout.ElementId.LB).visible = false;

        String encoded = FlashLinkGamepadLayout.encode(profile);
        FlashLinkGamepadLayout.Profile decoded = FlashLinkGamepadLayout.decode(encoded);
        assert decoded.preset == FlashLinkGamepadLayout.Preset.COMPACT;
        assert decoded.wheelMode == FlashLinkVirtualWheelLogic.MappingMode.ARROWS;
        assert Math.abs(decoded.opacity - 0.55f) < 1e-3f;
        assert Math.abs(decoded.globalScale - 1.15f) < 1e-3f;
        assert !decoded.hapticEnabled;
        assert Math.abs(decoded.element(FlashLinkGamepadLayout.ElementId.WHEEL).x - 0.12f) < 1e-3f;
        assert Math.abs(decoded.element(FlashLinkGamepadLayout.ElementId.WHEEL).y - 0.77f) < 1e-3f;
        assert Math.abs(decoded.element(FlashLinkGamepadLayout.ElementId.WHEEL).scale - 1.25f) < 1e-3f;
        assert !decoded.element(FlashLinkGamepadLayout.ElementId.LB).visible;
        assert decoded.element(FlashLinkGamepadLayout.ElementId.FACE_BUTTONS).visible;
    }

    private static void testMalformedDecodingAndClamping() {
        FlashLinkGamepadLayout.Profile empty = FlashLinkGamepadLayout.decode("");
        assert empty.preset == FlashLinkGamepadLayout.Preset.OFF;

        FlashLinkGamepadLayout.Profile badVersion = FlashLinkGamepadLayout.decode("v99|FULL|WASD|0.5|1|1|");
        assert badVersion.preset == FlashLinkGamepadLayout.Preset.OFF;

        FlashLinkGamepadLayout.Profile clamped = FlashLinkGamepadLayout.decode(
                "v1|FULL|LEFT_STICK|9.9|-3.0|1|WHEEL,5.0,-1.0,9.0,1;UNKNOWN,0,0,1,1;BAD_REC");
        assert clamped.preset == FlashLinkGamepadLayout.Preset.FULL;
        assert clamped.wheelMode == FlashLinkVirtualWheelLogic.MappingMode.LEFT_STICK;
        assert clamped.opacity == FlashLinkGamepadLayout.MAX_OPACITY;
        assert clamped.globalScale == FlashLinkGamepadLayout.MIN_GLOBAL_SCALE;
        assert clamped.element(FlashLinkGamepadLayout.ElementId.WHEEL).x == 1.0f;
        assert clamped.element(FlashLinkGamepadLayout.ElementId.WHEEL).y == 0.0f;
        assert clamped.element(FlashLinkGamepadLayout.ElementId.WHEEL).scale
                == FlashLinkGamepadLayout.MAX_ELEMENT_SCALE;
    }
}
