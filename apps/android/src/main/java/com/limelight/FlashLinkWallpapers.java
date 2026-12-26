// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.content.Context;
import android.content.SharedPreferences;
import android.graphics.BitmapFactory;

import com.limelight.computers.ComputerDatabaseManager;
import com.limelight.nvstream.http.ComputerDetails;
import java.io.File;
import java.io.IOException;
import java.net.URI;
import java.security.cert.CertificateException;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Set;
import java.util.function.BooleanSupplier;
import javax.net.ssl.SSLContext;
import javax.net.ssl.SSLException;

final class FlashLinkWallpapers {
    private static final Set<String> updating = new HashSet<>();
    private final Context app;
    private final FlashLinkCoverCache cache;
    private final SharedPreferences labels;
    private final Map<String, String> uuids = new HashMap<>();

    FlashLinkWallpapers(Context context) {
        app = context.getApplicationContext();
        cache = new FlashLinkCoverCache(new File(app.getCacheDir(), "paired-covers"), FlashLinkWallpapers::decodable);
        labels = app.getSharedPreferences("paired-cover-labels", Context.MODE_PRIVATE);
    }

    private static SharedPreferences identities(Context context) {
        return context.getSharedPreferences("paired-device-identities", Context.MODE_PRIVATE);
    }

    static void rememberDevice(Context context, String id, FlashLinkCapabilities device) {
        if (!FlashLinkCoverReply.digest(id)) return;
        SharedPreferences prefs = identities(context);
        String identity = device.identity();
        if (!identity.equals(prefs.getString(id, ""))) prefs.edit().putString(id, identity).apply();
    }

    static void forgetDevice(Context context, String id) {
        if (FlashLinkCoverReply.digest(id)) identities(context).edit().remove(id).apply();
    }

    // The Moonlight database already persists the certificate, device name and
    // address as soon as pairing succeeds, including for previous app versions.
    private Map<String, ComputerDetails> paired() throws Exception {
        ComputerDatabaseManager db = new ComputerDatabaseManager(app);
        try {
            Map<String, ComputerDetails> result = new LinkedHashMap<>();
            for (ComputerDetails pc : db.getAllComputers()) {
                if (pc.serverCert != null && (pc.manualAddress != null || pc.localAddress != null)) {
                    result.put(FlashLinkConsent.fingerprint(pc.serverCert), pc);
                }
            }
            return result;
        } finally {
            db.close();
        }
    }

    private ComputerDetails pairedById(String id) throws Exception {
        String uuid = uuids.get(id);
        if (uuid == null) return paired().get(id);
        ComputerDatabaseManager db = new ComputerDatabaseManager(app);
        try {
            ComputerDetails pc = db.getComputerByUUID(uuid);
            if (pc != null && pc.serverCert != null && FlashLinkConsent.matches(id, pc.serverCert)) return pc;
            return null;
        } finally {
            db.close();
        }
    }

    List<Map<String, Object>> load() throws Exception {
        synchronized (updating) {
            Map<String, ComputerDetails> paired = paired();
            cache.retainPaired(paired.keySet());
            for (String id : labels.getAll().keySet()) {
                if (!paired.containsKey(id)) labels.edit().remove(id).apply();
            }
            for (String id : identities(app).getAll().keySet()) {
                if (!paired.containsKey(id)) forgetDevice(app, id);
            }
            List<Map<String, Object>> result = new ArrayList<>();
            uuids.clear();
            for (Map.Entry<String, ComputerDetails> pc : paired.entrySet()) {
                uuids.put(pc.getKey(), pc.getValue().uuid);
                result.add(row(pc.getKey(), pc.getValue()));
            }
            return result;
        }
    }

    private Map<String, Object> row(String id, ComputerDetails pc) {
        Map<String, Object> result = new HashMap<>();
        result.put("id", id);
        result.put("name", pc.name);
        Map<String, Object> device = FlashLinkCapabilities.deviceInfo(identities(app).getString(id, ""));
        if (device != null) result.put("device", device);
        result.put("host", (pc.manualAddress != null ? pc.manualAddress : pc.localAddress).toString());
        String endpoint = labels.getString(id, "");
        int split = endpoint.indexOf('\n');
        if (split > 0) {
            result.put("host", endpoint.substring(0, split));
            result.put("name", endpoint.substring(split + 1));
        }
        FlashLinkCoverCache.Cover cover = cache.read(id);
        if (!cover.poster.equals("-")) result.put("posterPath", cover.file(cover.poster).getAbsolutePath());
        if (cover.playable) result.put("motionPath", cover.file(cover.motion).getAbsolutePath());
        return result;
    }

    Map<String, Object> refresh(String id, String host, String name, BooleanSupplier foreground) throws Exception {
        if (!FlashLinkCoverReply.digest(id) || host == null) throw new IOException("Invalid cover request");
        URI address = FlashLinkActivity.parseAddress(host);
        final ComputerDetails pc;
        final FlashLinkCoverCache.Cover have;
        synchronized (updating) {
            pc = pairedById(id);
            if (pc == null) {
                forgetDevice(app, id);
                cache.apply(id, FlashLinkCoverReply.empty());
                labels.edit().remove(id).apply();
                return null;
            }
            if (!foreground.getAsBoolean() || !updating.add(id)) return row(id, pc);
            have = cache.read(id);
        }
        try {
            SSLContext tls = FlashLinkPairedConnection.authenticatedTls(app, pc.serverCert.getEncoded());
            int base = address.getPort() < 0 ? 47989 : address.getPort();
            FlashLinkHotspot.LocalRoute route = FlashLinkDiscovery.routeFor(id, address.getHost());
            FlashLinkCoverReply reply = null;
            try {
                reply = request(app, tls, address.getHost(), base, have, route);
                if (reply.pending && have.poster.equals("-") && foreground.getAsBoolean()) {
                    Thread.sleep(1000);
                    if (foreground.getAsBoolean()) reply = request(app, tls, address.getHost(), base, have, route);
                }
            } catch (SSLException e) {
                // Revocation at the host can reject the TLS handshake before
                // a DENIED reply. A local pin mismatch doesn't revoke the old pairing.
                if (clientCertificateRejected(e)) {
                    forgetDevice(app, id);
                    reply = FlashLinkCoverReply.empty();
                } else reply = null;
            } catch (IOException transientFailure) {
                reply = null;
            }
            synchronized (updating) {
                ComputerDetails current = pairedById(id);
                if (current == null || (reply != null && reply.denied)) forgetDevice(app, id);
                if (current == null) {
                    cache.apply(id, FlashLinkCoverReply.empty());
                    labels.edit().remove(id).apply();
                    return null;
                }
                // Older pair records only know Sunshine's generic "FlashLink" name.
                // Keep discovery labels with the pinned identity only after a successful reply.
                if (reply != null && (reply.pending || !reply.poster.equals("-")) && name != null
                        && !name.trim().isEmpty() && name.length() <= 100 && name.indexOf('\n') < 0) {
                    String endpoint = host + "\n" + name;
                    if (!endpoint.equals(labels.getString(id, ""))) labels.edit().putString(id, endpoint).apply();
                }
                if (reply != null) cache.apply(id, reply);
                return row(id, current);
            }
        } finally {
            synchronized (updating) { updating.remove(id); }
        }
    }

    private static FlashLinkCoverReply request(Context app, SSLContext tls, String host, int base,
                                               FlashLinkCoverCache.Cover have,
                                               FlashLinkHotspot.LocalRoute route) throws IOException {
        return FlashLinkPairedConnection.exchange(tls, host, base,
                "FLASHLINK_COVER/1 " + have.poster + " " + have.motion,
                input -> FlashLinkCoverReply.read(input, have.poster, have.motion), 4000,
                FlashLinkDiscovery.resolveBinding(app, route, host));
    }

    private static boolean decodable(byte[] bytes) {
        BitmapFactory.Options bounds = new BitmapFactory.Options();
        bounds.inJustDecodeBounds = true;
        BitmapFactory.decodeByteArray(bytes, 0, bytes.length, bounds);
        return bounds.outWidth > 0 && bounds.outHeight > 0 && bounds.outWidth <= 4096
                && bounds.outHeight <= 4096 && (long) bounds.outWidth * bounds.outHeight <= 4096 * 1024;
    }

    static boolean clientCertificateRejected(SSLException failure) {
        for (Throwable t = failure; t != null; t = t.getCause()) {
            if (t instanceof CertificateException) return false;
        }
        for (Throwable t = failure; t != null; t = t.getCause()) {
            String detail = String.valueOf(t.getMessage()).toLowerCase(Locale.ROOT)
                    .replace('_', ' ').replace("alert: ", "alert ");
            if (detail.contains("alert unknown ca") || detail.contains("alert certificate revoked")
                    || detail.contains("alert certificate unknown") || detail.contains("alert bad certificate")) return true;
        }
        return false;
    }
}
