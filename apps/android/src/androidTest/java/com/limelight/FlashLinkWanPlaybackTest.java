// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.app.Activity;
import android.app.Instrumentation;
import android.content.Intent;
import android.graphics.Bitmap;
import android.graphics.Color;
import android.media.MediaCodec;
import android.media.MediaFormat;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.util.Base64;
import android.view.PixelCopy;
import android.view.SurfaceView;
import android.view.ViewGroup;
import com.limelight.binding.PlatformBinding;
import com.limelight.nvstream.http.LimelightCryptoProvider;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.net.DatagramPacket;
import java.net.DatagramSocket;
import java.net.InetSocketAddress;
import java.nio.ByteBuffer;
import java.security.cert.CertificateFactory;
import java.security.cert.X509Certificate;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/**
 * A visible Android decoder surface, a production WAN route and a synthetic
 * remote desktop. One outstanding input at a time. Both clocks are local to
 * this process. A decoder callback alone cannot count as a displayed frame.
 */
public final class FlashLinkWanPlaybackTest extends Instrumentation {
    private Bundle args;
    private SurfaceView view;
    private String stage = "identity";

    @Override public void onCreate(Bundle extras) {
        super.onCreate(extras);
        args = extras;
        start();
    }

    @Override public void onStart() {
        Bundle out = new Bundle();
        try {
            LimelightCryptoProvider identity = PlatformBinding.getCryptoProvider(getTargetContext());
            if (!args.containsKey("host")) {
                out.putString("temporary_der", Base64.encodeToString(
                        identity.getClientCertificate().getEncoded(), Base64.NO_WRAP));
            } else {
                stage = "surface";
                Intent launch = new Intent(getTargetContext(), FlashLinkActivity.class);
                Activity activity = startActivitySync(launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK));
                try {
                    runOnMainSync(() -> {
                        view = new SurfaceView(activity);
                        view.setZOrderOnTop(true);
                        view.getHolder().setFixedSize(1280, 720);
                        activity.addContentView(view, new ViewGroup.LayoutParams(640, 360));
                    });
                    long until = SystemClock.elapsedRealtime() + 5000;
                    while (!view.getHolder().getSurface().isValid()) {
                        if (SystemClock.elapsedRealtime() > until) throw new IOException("No Surface");
                        SystemClock.sleep(10);
                    }
                    exercise(identity, out);
                } finally {
                    runOnMainSync(activity::finish);
                }
            }
            finish(-1, out);
        } catch (Throwable failure) {
            out.putString("failure", stage + "/" + failure.getClass().getSimpleName());
            finish(0, out);
        }
    }

    private X509Certificate certificate(String name) throws Exception {
        return (X509Certificate) CertificateFactory.getInstance("X.509").generateCertificate(
                new ByteArrayInputStream(Base64.decode(args.getString(name), Base64.DEFAULT)));
    }

    private void exercise(LimelightCryptoProvider identity, Bundle out) throws Exception {
        X509Certificate host = certificate("host");
        String pin = FlashLinkConsent.fingerprint(host);
        FlashLinkSignalProfile profile = new FlashLinkSignalProfile(
                "https://127.0.0.1:" + args.getString("port"), "stun:10.0.2.2:" + args.getString("stun"), "",
                FlashLinkConsent.fingerprint(certificate("server")),
                "-----BEGIN CERTIFICATE-----\n" + args.getString("server") + "\n-----END CERTIFICATE-----");
        boolean baseline = args.containsKey("reference");
        FlashLinkQuicExperiment policy = FlashLinkQuicExperiment.choose(getTargetContext().getFilesDir(),
                true, pin, null, baseline ? "" : FlashLinkQuicExperiment.DISCOVER);
        int frames = Integer.parseInt(args.getString("frames"));
        // Include route teardown after stream cleanup. This is not
        // detection of an unannounced outage by the production player.
        long start = System.nanoTime();
        for (int pass = 0; pass < 2; pass++) {
            stage = "open" + pass;
            try (FlashLinkWanRoute route = new FlashLinkWanRoute(getTargetContext(), host, identity,
                    new FlashLinkReconnect())) {
                FlashLinkWanRoute.Opened opened = route.openPreferred(policy, null, profile,
                        ignored -> {}, () -> { throw new AssertionError("Unexpected route change"); });
                if (opened.route != route || route.usingQuic() == baseline)
                    throw new AssertionError("Wrong transport");
                out.putLong("ready" + pass, micros(start));
                stream(opened.address.port, pass, frames, start, out);
                start = System.nanoTime();
            }
        }
    }

    private static long micros(long since) {
        return (System.nanoTime() - since) / 1000;
    }

    private void stream(int base, int pass, int frames, long started, Bundle out) throws Exception {
        stage = "decoder";
        MediaCodec codec = MediaCodec.createDecoderByType("video/avc");
        try (DatagramSocket video = new DatagramSocket(); DatagramSocket control = new DatagramSocket()) {
            codec.configure(MediaFormat.createVideoFormat("video/avc", 1280, 720),
                    view.getHolder().getSurface(), null, 0);
            if (pass > 0 && !codec.getName().equals(out.getString("decoder")))
                throw new AssertionError("Decoder changed");
            out.putString("decoder", codec.getName());
            codec.start();
            video.connect(new InetSocketAddress("127.0.0.1", base + 9));
            control.connect(new InetSocketAddress("127.0.0.1", base + 10));
            video.setSoTimeout(3000);
            stage = "video-register";
            byte[] hello = {(byte) pass};
            video.send(new DatagramPacket(hello, hello.length));
            DatagramPacket ack = new DatagramPacket(new byte[16], 16);
            video.receive(ack);
            if (ack.getLength() != 1 || ack.getData()[0] != pass) throw new IOException();
            StringBuilder samples = new StringBuilder();
            for (int seq = 0; seq <= frames; seq++) {
                // Alternate light and dark grey. A stale buffer must never satisfy
                // the next request, including the first frame after reopening.
                int token = pass * (frames + 1) + seq + 1;
                byte[] command = ByteBuffer.allocate(4).putInt(token).array();
                stage = "control" + token;
                long input = System.nanoTime();
                control.send(new DatagramPacket(command, command.length));
                byte[] frame = receive(video, token);
                stage = "decode" + token;
                int index = codec.dequeueInputBuffer(2_000_000);
                if (index < 0) throw new IOException();
                codec.getInputBuffer(index).put(frame);
                codec.queueInputBuffer(index, 0, frame.length, token * 33333L, 0);
                MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
                do {
                    index = codec.dequeueOutputBuffer(info, 2_000_000);
                    if (index == MediaCodec.INFO_TRY_AGAIN_LATER) throw new IOException();
                } while (index < 0);
                if (info.presentationTimeUs != token * 33333L) throw new IOException();
                codec.releaseOutputBuffer(index, true);
                stage = "pixel" + token;
                checkPixels((token & 1) != 0);
                long elapsed = micros(input);
                if (seq == 0) out.putLong("first" + pass, micros(started));
                else {
                    if (seq > 1) samples.append(',');
                    samples.append(elapsed);
                }
                SystemClock.sleep(20);
            }
            out.putString("inputs" + pass, samples.toString());
        } finally {
            codec.release();
        }
    }

    private static byte[] receive(DatagramSocket video, int token) throws IOException {
        byte[] buf = new byte[1200];
        byte[] frame = null;
        boolean[] seen = null;
        int remaining = 0;
        do {
            DatagramPacket packet = new DatagramPacket(buf, buf.length);
            video.receive(packet);
            ByteBuffer bytes = ByteBuffer.wrap(buf, 0, packet.getLength());
            if (bytes.getInt() != token) throw new IOException();
            int size = bytes.getInt(), part = bytes.getInt();
            if (size <= 0 || size > 256 * 1024) throw new IOException();
            if (frame == null) {
                frame = new byte[size];
                seen = new boolean[(size + 999) / 1000];
                remaining = seen.length;
            }
            if (frame.length != size || part < 0 || part >= seen.length
                    || bytes.remaining() != Math.min(1000, size - part * 1000)) throw new IOException();
            if (!seen[part]) {
                bytes.get(frame, part * 1000, bytes.remaining());
                seen[part] = true;
                remaining--;
            }
        } while (remaining != 0);
        return frame;
    }

    private void checkPixels(boolean light) throws Exception {
        Handler main = new Handler(Looper.getMainLooper());
        long deadline = SystemClock.elapsedRealtime() + 2000;
        Bitmap pixel = Bitmap.createBitmap(4, 4, Bitmap.Config.ARGB_8888);
        do {
            CountDownLatch copied = new CountDownLatch(1);
            int[] status = {-1};
            PixelCopy.request(view, pixel, result -> {
                status[0] = result;
                copied.countDown();
            }, main);
            if (!copied.await(2, TimeUnit.SECONDS)) throw new IOException();
            if (status[0] == PixelCopy.SUCCESS) {
                int luma = Color.green(pixel.getPixel(2, 2));
                // Y=192/64 maps to ~205/56 in limited-range BT.601.
                // Reject the empty black surface even on a fresh decoder.
                if (Math.abs(luma - (light ? 205 : 56)) <= 25) return;
            }
            SystemClock.sleep(2);
        } while (SystemClock.elapsedRealtime() < deadline);
        throw new IOException("Frame did not match input");
    }
}
