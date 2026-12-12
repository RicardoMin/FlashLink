// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.app.Activity;
import android.content.SharedPreferences;
import android.preference.PreferenceManager;
import android.view.Display;

import java.util.function.Predicate;

/** Moonlight still consumes pixels. Keep the user's adaptive choice separate from those pixels. */
final class FlashLinkDisplaySettings {
    private static final String TIER = "flashlink_resolution_tier";
    private static final String SIZE = "list_resolution";

    private FlashLinkDisplaySettings() {}

    static FlashLinkVideoMode panel(Activity activity) {
        Display.Mode mode = activity.getWindowManager().getDefaultDisplay().getMode();
        return FlashLinkVideoMode.landscape(mode.getPhysicalWidth(), mode.getPhysicalHeight());
    }

    static FlashLinkVideoMode.Tier tier(Activity activity) {
        return FlashLinkVideoMode.Tier.saved(PreferenceManager.getDefaultSharedPreferences(activity)
                .getString(TIER, null));
    }

    static void remember(Activity activity, FlashLinkVideoMode.Tier tier) {
        PreferenceManager.getDefaultSharedPreferences(activity).edit().putString(TIER, tier.name()).apply();
    }

    // A decoder can reject a size only after frames arrive. Preserve the confirmed rollback
    // even when it happens to equal an older build's default.
    static void keepRestoredSize(Activity activity) {
        PreferenceManager.getDefaultSharedPreferences(activity).edit().putString(TIER, "FIXED").apply();
    }

    static Predicate<FlashLinkVideoMode> supported(Activity activity) {
        String format = PreferenceManager.getDefaultSharedPreferences(activity).getString("video_format", "auto");
        FlashLinkVideoCapabilities codecs = FlashLinkVideoCapabilities.read();
        return mode -> codecs.supportsSize(mode, format);
    }

    // Before Moonlight reads its preferences, including after folding or changing displays.
    static void refresh(Activity activity) {
        SharedPreferences prefs = PreferenceManager.getDefaultSharedPreferences(activity);
        FlashLinkVideoMode panel = panel(activity);
        Predicate<FlashLinkVideoMode> supported = supported(activity);
        FlashLinkVideoMode.Tier tier = tier(activity);
        if (tier == null) {
            FlashLinkVideoMode legacy = FlashLinkVideoMode.legacySize(prefs.getString(SIZE, null), supported);
            if (legacy != null && (prefs.contains(TIER) || !panel.wasDefault(legacy))) return;
            tier = FlashLinkVideoMode.Tier.AUTO;
        }
        FlashLinkVideoMode size = panel.resolve(tier, null, supported);
        // Some drivers expose no size ranges at all. Use Moonlight's baseline in that case.
        prefs.edit().putString(TIER, tier.name()).putString(SIZE, size == null ? "1280x720" : size.value()).apply();
    }
}
