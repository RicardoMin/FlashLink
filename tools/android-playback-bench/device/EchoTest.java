// SPDX-License-Identifier: GPL-3.0-only
package com.limelight;

import android.graphics.Bitmap;
import android.graphics.Color;
import android.graphics.Rect;
import android.media.MediaCodec;
import android.media.MediaFormat;
import android.net.LocalSocket;
import android.net.LocalSocketAddress;
import android.os.Handler;
import android.os.Looper;
import android.os.SystemClock;
import android.view.PixelCopy;
import android.view.SurfaceView;
import android.view.ViewGroup;

import java.io.DataInputStream;
import java.io.IOException;
import java.nio.ByteBuffer;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;

/** Test-only ADB loopback. One synthetic IDR per mouse-up, no desktop access. */
final class EchoTest implements AutoCloseable {
    private final LocalSocket socket = new LocalSocket();
    private final DataInputStream input;
    private final MediaCodec decoder;
    private final Handler handler = new Handler(Looper.getMainLooper());
    private final CountDownLatch ready = new CountDownLatch(1);
    private final Bitmap pixel = Bitmap.createBitmap(1, 1, Bitmap.Config.ARGB_8888);
    private SurfaceView view;
    private int sequence;

    EchoTest(String name) throws IOException {
        socket.connect(new LocalSocketAddress(name));
        socket.setSoTimeout(4000);
        input = new DataInputStream(socket.getInputStream());
        decoder = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC);
    }

    void attach(TrackpadTest.Screen screen) {
        view = new SurfaceView(screen);
        screen.addContentView(view, new ViewGroup.LayoutParams(320, 192));
        view.postOnAnimation(() -> view.postOnAnimation(ready::countDown));
    }

    private byte[] nextFrame() throws IOException {
        socket.getOutputStream().write(1);
        int n = input.readInt();
        if (n < 1 || n > 65536) throw new IOException("invalid frame size");
        byte[] frame = new byte[n];
        input.readFully(frame);
        return frame;
    }

    void start() throws Exception {
        if (!ready.await(2, TimeUnit.SECONDS)) throw new AssertionError("missing surface");
        // Extract the first two Annex B units (SPS, PPS) for configuration.
        byte[] first = nextFrame();
        int units = 0;
        MediaFormat format = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, 320, 192);
        for (int i = 0, at = 0; i + 3 < first.length && units < 2; i++) {
            if (first[i] != 0 || first[i+1] != 0 || first[i+2] != 1) continue;
            int start = i > 0 && first[i-1] == 0 ? i-1 : i;
            if (start > at) format.setByteBuffer("csd-" + units++, ByteBuffer.wrap(first, at, start-at).slice());
            at = start;
        }
        if (units != 2) throw new AssertionError("missing codec config");
        decoder.configure(format, view.getHolder().getSurface(), null, 0);
        decoder.start();
    }

    long exchange() throws Exception {
        byte[] bytes = nextFrame();
        int index = decoder.dequeueInputBuffer(1_000_000);
        if (index < 0) throw new AssertionError("no input");
        decoder.getInputBuffer(index).put(bytes);
        decoder.queueInputBuffer(index, 0, bytes.length, ++sequence * 16667L, 0);
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        do {
            index = decoder.dequeueOutputBuffer(info, 1_000_000);
            if (index == MediaCodec.INFO_TRY_AGAIN_LATER) throw new AssertionError("no output");
        } while (index < 0);
        decoder.releaseOutputBuffer(index, true);
        long deadline = SystemClock.uptimeMillis() + 1500;
        do {
            CountDownLatch copied = new CountDownLatch(1);
            int[] status = {-1};
            PixelCopy.request(view, new Rect(140, 140, 141, 141), pixel, result -> {
                status[0] = result;
                copied.countDown();
            }, handler);
            if (!copied.await(2, TimeUnit.SECONDS)) throw new AssertionError("readback timeout");
            int luma = Color.red(pixel.getPixel(0, 0));
            if (status[0] == PixelCopy.SUCCESS && (sequence % 2 == 1 ? luma > 180 : luma < 75))
                return SystemClock.uptimeMillis();
            SystemClock.sleep(1);
        } while (SystemClock.uptimeMillis() < deadline);
        throw new AssertionError("unexpected frame");
    }

    @Override public void close() throws IOException {
        decoder.release();
        socket.close();
    }
}
