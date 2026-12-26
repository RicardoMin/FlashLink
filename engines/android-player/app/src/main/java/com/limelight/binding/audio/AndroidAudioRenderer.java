package com.limelight.binding.audio;

import android.content.Context;
import android.content.Intent;
import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioTrack;
import android.media.audiofx.AudioEffect;
import android.os.Build;

import com.limelight.FlashLinkAudioOutput;
import com.limelight.FlashLinkPlaybackSync;
import com.limelight.LimeLog;
import com.limelight.nvstream.av.audio.AudioRenderer;
import com.limelight.nvstream.jni.MoonBridge;

public class AndroidAudioRenderer implements AudioRenderer {

    private final Context context;
    private final boolean enableAudioFx;
    private final FlashLinkPlaybackSync playbackSync;

    private volatile AudioTrack track;
    private volatile FlashLinkAudioOutput output;
    private volatile boolean started;
    private boolean muted;
    private int effectSession, priorUnderruns, trackUnderruns;

    public AndroidAudioRenderer(Context context, boolean enableAudioFx) {
        this(context, enableAudioFx, null);
    }

    public AndroidAudioRenderer(Context context, boolean enableAudioFx, FlashLinkPlaybackSync playbackSync) {
        this.context = context;
        this.enableAudioFx = enableAudioFx;
        this.playbackSync = playbackSync;
    }

    public FlashLinkAudioOutput output() { return output; }

    public synchronized int underruns() {
        if (track == null) return -1;
        try {
            trackUnderruns = Math.max(trackUnderruns, track.getUnderrunCount());
        } catch (IllegalStateException ignored) {
            // The device may already have lost this track.
        }
        return priorUnderruns + trackUnderruns;
    }

    public synchronized void setMuted(boolean muted) {
        this.muted = muted;
        if (output != null) output.setMuted(muted);
        if (track != null) {
            track.setVolume(muted ? 0f : 1f);
        }
    }

    private AudioTrack createAudioTrack(int channelConfig, int sampleRate, int bufferSize, boolean lowLatency) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.LOLLIPOP) {
            return new AudioTrack(AudioManager.STREAM_MUSIC,
                    sampleRate,
                    channelConfig,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufferSize,
                    AudioTrack.MODE_STREAM);
        }
        else {
            AudioAttributes.Builder attributesBuilder = new AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_GAME);
            AudioFormat format = new AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(sampleRate)
                    .setChannelMask(channelConfig)
                    .build();

            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) {
                // Use FLAG_LOW_LATENCY on L through N
                if (lowLatency) {
                    attributesBuilder.setFlags(AudioAttributes.FLAG_LOW_LATENCY);
                }
            }

            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                AudioTrack.Builder trackBuilder = new AudioTrack.Builder()
                        .setAudioFormat(format)
                        .setAudioAttributes(attributesBuilder.build())
                        .setTransferMode(AudioTrack.MODE_STREAM)
                        .setBufferSizeInBytes(bufferSize);

                // Use PERFORMANCE_MODE_LOW_LATENCY on O and later
                if (lowLatency) {
                    trackBuilder.setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY);
                }

                return trackBuilder.build();
            }
            else {
                return new AudioTrack(attributesBuilder.build(),
                        format,
                        bufferSize,
                        AudioTrack.MODE_STREAM,
                        AudioManager.AUDIO_SESSION_ID_GENERATE);
            }
        }
    }

    @Override
    public synchronized int setup(MoonBridge.AudioConfiguration audioConfiguration, int sampleRate, int samplesPerFrame) {
        int channelConfig;
        int bytesPerFrame;

        switch (audioConfiguration.channelCount)
        {
            case 2:
                channelConfig = AudioFormat.CHANNEL_OUT_STEREO;
                break;
            case 4:
                channelConfig = AudioFormat.CHANNEL_OUT_QUAD;
                break;
            case 6:
                channelConfig = AudioFormat.CHANNEL_OUT_5POINT1;
                break;
            case 8:
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.LOLLIPOP) {
                    // AudioFormat.CHANNEL_OUT_7POINT1_SURROUND isn't available until Android 6.0,
                    // yet the CHANNEL_OUT_SIDE_LEFT and CHANNEL_OUT_SIDE_RIGHT constants were added
                    // in 5.0, so just hardcode the constant so we can work on Lollipop.
                    channelConfig = 0x000018fc; // AudioFormat.CHANNEL_OUT_7POINT1_SURROUND
                }
                else {
                    // On KitKat and lower, creation of the AudioTrack will fail if we specify
                    // CHANNEL_OUT_SIDE_LEFT or CHANNEL_OUT_SIDE_RIGHT. That leaves us with
                    // the old CHANNEL_OUT_7POINT1 which uses left-of-center and right-of-center
                    // speakers instead of side-left and side-right. This non-standard layout
                    // is probably not what the user wants, but we don't really have a choice.
                    channelConfig = AudioFormat.CHANNEL_OUT_7POINT1;
                }
                break;
            default:
                LimeLog.severe("Decoder returned unhandled channel count");
                return -1;
        }

        LimeLog.info("Audio channel config: "+String.format("0x%X", channelConfig));

        bytesPerFrame = audioConfiguration.channelCount * samplesPerFrame * 2;

        priorUnderruns = trackUnderruns = 0;
        if (!openTrack(channelConfig, sampleRate, bytesPerFrame, false)) return -2;

        output = new FlashLinkAudioOutput(audioConfiguration.channelCount,
                (pcm, offset, length, blocking) -> track.write(pcm, offset, length,
                        blocking ? AudioTrack.WRITE_BLOCKING : AudioTrack.WRITE_NON_BLOCKING),
                () -> replaceTrack(channelConfig, sampleRate, bytesPerFrame),
                System::nanoTime, () -> track.getPlaybackHeadPosition(),
                sampleRate == 48_000 ? playbackSync : null);
        output.setMuted(muted);
        return 0;
    }

    // Only the decoder thread replaces a track. Neither opening a device
    // nor a blocking write holds the monitor needed by stop() and setMuted().
    private boolean replaceTrack(int channelConfig, int sampleRate, int bytesPerFrame) {
        AudioTrack old;
        synchronized (this) {
            if (!started) return false;
            old = track;
            if (old != null) {
                priorUnderruns = underruns();
                trackUnderruns = 0;
                effects(false);
                track = null;
            }
        }
        release(old);
        return openTrack(channelConfig, sampleRate, bytesPerFrame, true);
    }

    private boolean openTrack(int channelConfig, int sampleRate, int bytesPerFrame, boolean replacing) {
        // Preserve the original fallback order. Try two blocks, then the
        // device minimum rounded to whole blocks, first low latency then standard.
        for (int i = 0; i < 4; i++) {
            if (replacing && !started) return false;
            boolean lowLatency = i < 2;
            AudioTrack candidate = null;
            try {
                if (lowLatency && (enableAudioFx ||
                        AudioTrack.getNativeOutputSampleRate(AudioManager.STREAM_MUSIC) != sampleRate)) continue;
                int bufferSize = bytesPerFrame * 2;
                if (i % 2 != 0) {
                    int minimum = AudioTrack.getMinBufferSize(sampleRate, channelConfig, AudioFormat.ENCODING_PCM_16BIT);
                    bufferSize = Math.max(bufferSize, (minimum + bytesPerFrame - 1) / bytesPerFrame * bytesPerFrame);
                }
                candidate = createAudioTrack(channelConfig, sampleRate, bufferSize, lowLatency);
                synchronized (this) {
                    // During creation the user may have stopped or changed the audio destination.
                    if (replacing && !started) return false;
                    if (muted && candidate.setVolume(0f) != AudioTrack.SUCCESS) continue;
                    candidate.play();
                    track = candidate;
                    candidate = null;
                    if (replacing) effects(true);
                }
                LimeLog.info("Audio track configuration: "+bufferSize+" "+lowLatency);
                return true;
            } catch (RuntimeException e) {
                LimeLog.warning("Audio track unavailable: " + e.getClass().getSimpleName());
            } finally {
                release(candidate);
            }
        }
        return false;
    }

    @Override
    public void playDecodedAudio(short[] audioData) {
        output.play(audioData, MoonBridge.getPendingAudioDuration());
    }

    // Pair the effect broadcasts using the saved session ID, even when
    // the old device is gone or creating its replacement fails.
    private void effects(boolean open) {
        if (!enableAudioFx || (!open && effectSession == 0)) return;
        try {
            int id = open ? track.getAudioSessionId() : effectSession;
            Intent intent = new Intent(open ? AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION
                    : AudioEffect.ACTION_CLOSE_AUDIO_EFFECT_CONTROL_SESSION);
            intent.putExtra(AudioEffect.EXTRA_AUDIO_SESSION, id);
            intent.putExtra(AudioEffect.EXTRA_PACKAGE_NAME, context.getPackageName());
            if (open) intent.putExtra(AudioEffect.EXTRA_CONTENT_TYPE, AudioEffect.CONTENT_TYPE_GAME);
            context.sendBroadcast(intent);
            effectSession = open ? id : 0;
        } catch (RuntimeException e) {
            effectSession = 0;
            LimeLog.warning("Audio effect control unavailable");
        }
    }

    @Override
    public synchronized void start() {
        started = true;
        effects(true);
    }

    @Override
    public synchronized void stop() {
        // The core joins the decoder thread before cleanup(). A replacement
        // may be in progress, with no published track to interrupt.
        started = false;
        if (output != null) output.stop();
        if (track != null) {
            try {
                track.pause();
            } catch (IllegalStateException ignored) {}
        }
        effects(false);
    }

    private static void release(AudioTrack device) {
        if (device == null) return;
        try {
            device.release();
        } catch (RuntimeException e) {
            LimeLog.warning("Audio track release failed");
        }
    }

    @Override
    public synchronized void cleanup() {
        // Decoder initialization can fail after setup(), without a stop().
        stop();
        if (track != null) {
            try {
                track.flush();
            } catch (IllegalStateException ignored) {}
            release(track);
            track = null;
        }
    }
}
