// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.content.Context;
import android.content.SharedPreferences;
import android.os.SystemClock;

import java.util.HashSet;
import java.util.Set;

/** One local, copyable report. Only bounded status and protocol metrics are recorded. */
final class FlashLinkWanDiagnostics {
    private final SharedPreferences prefs;
    private final String key, header;
    private final long started = SystemClock.elapsedRealtime();
    private final StringBuilder report;
    private String live = "";
    private final Set<String> seen = new HashSet<>();

    FlashLinkWanDiagnostics(Context context, String host, String session) {
        prefs = preferences(context);
        key = "report-" + host;
        header = "FlashLink WAN/2 android session=" + session.substring(0, 12) + "\n";
        report = new StringBuilder(header);
        synchronized (FlashLinkWanDiagnostics.class) {
            prefs.edit().putString(key, header).apply();
        }
        mark("locating");
    }

    private static SharedPreferences preferences(Context context) {
        return context.getSharedPreferences("flashlink-wan-diagnostics", Context.MODE_PRIVATE);
    }

    static String latest(Context context, String host) {
        return preferences(context).getString("report-" + host, "");
    }

    // The player is exclusive. Keep the interrupted attempt across a change
    // of room, without retaining the Activity, peer or any network credentials.
    private static FlashLinkPlaybackReport playback;

    static FlashLinkPlaybackReport beginPlayback(long request, boolean recovering, long now,
                                                String path, String transport) {
        playback = new FlashLinkPlaybackReport(playback, request, recovering, now, path, transport);
        return playback;
    }

    static void finishPlayback(Context context, String id, FlashLinkPlaybackReport player, long now) {
        if (player != playback || id == null) return;
        preferences(context).edit().putString("playback-" + id, player.finish(now)).apply();
    }

    static String lastPlayback(Context context, String id) {
        return preferences(context).getString("playback-" + id, "");
    }

    // A native authenticated connection has no coordinator nonce or ICE candidates.
    static synchronized void direct(Context context, String host, boolean local) {
        String path = local ? "lan" : "known_public";
        preferences(context).edit().putString("report-" + host,
                "FlashLink android\npath=" + path + " transport=native fallback=none\n").apply();
    }

    // Java callers pass fixed stage names or bounded protocol status codes.
    synchronized void mark(String event) {
        if (seen.size() >= 80 || !seen.add(event)) return;
        report.append('+').append(SystemClock.elapsedRealtime() - started).append("ms ").append(event).append('\n');
        save();
    }

    // Replace one rolling summary separately from the bounded event list.
    synchronized void live(String timing, String metrics) {
        live = "+" + (SystemClock.elapsedRealtime() - started) + "ms " + timing
                + (metrics.isEmpty() ? "" : " " + metrics) + "\n";
        save();
    }

    private void save() {
        synchronized (FlashLinkWanDiagnostics.class) {
            // A stopped reader from an older attempt can finish after the user taps Retry.
            if (prefs.getString(key, "").startsWith(header)) prefs.edit().putString(key, report + live).apply();
        }
    }
}
