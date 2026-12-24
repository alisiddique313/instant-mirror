package com.cloudwebrtc.webrtc;

import android.media.AudioAttributes;
import android.media.AudioFormat;
import android.media.AudioPlaybackCaptureConfiguration;
import android.media.AudioRecord;
import android.media.projection.MediaProjection;
import android.os.Build;
import android.util.Log;

import org.webrtc.audio.JavaAudioDeviceModule;

import java.nio.ByteBuffer;
import java.util.concurrent.atomic.AtomicBoolean;

/**
 * Replaces WebRTC microphone samples with Android playback/media audio captured
 * from the active MediaProjection session. Video capture is left unchanged.
 */
public final class InstantMirrorPlaybackAudio {
    private static final String TAG = "InstantMirror.Audio";
    private static final AtomicBoolean ENABLED = new AtomicBoolean(false);
    private static final Object LOCK = new Object();

    private static AudioRecord recorder;
    private static Thread captureThread;
    private static volatile boolean capturing;
    private static byte[] ring = new byte[0];
    private static int writePos;
    private static int readPos;
    private static int available;
    private static int captureSampleRate;
    private static int captureChannelCount;
    private static byte[] captureScratch = new byte[0];
    private static boolean loggedStartFailure;
    private static volatile String lastStatus = "idle";
    private static volatile int lastPeak;
    private static volatile long capturedBytes;

    private InstantMirrorPlaybackAudio() {}

    public static boolean isSupported() {
        return Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q;
    }

    public static void setEnabled(boolean enabled) {
        ENABLED.set(enabled);
        if (!enabled) {
            stopCapture();
            lastStatus = "stopped";
            return;
        }
        lastStatus = "enabled";
        ensureCapture(48000, 2);
    }

    public static String lastStatus() {
        return lastStatus + "; peak=" + lastPeak + "; capturedBytes=" + capturedBytes;
    }

    public static JavaAudioDeviceModule.AudioBufferCallback audioBufferCallback() {
        return new JavaAudioDeviceModule.AudioBufferCallback() {
            @Override
            public long onBuffer(
                    ByteBuffer buffer,
                    int audioFormat,
                    int channelCount,
                    int sampleRate,
                    int bytesRead,
                    long captureTimeNs) {
                if (!ENABLED.get() || buffer == null || bytesRead <= 0) {
                    return captureTimeNs;
                }
                replaceWithPlaybackAudio(buffer, audioFormat, channelCount, sampleRate);
                return captureTimeNs;
            }
        };
    }

    private static void replaceWithPlaybackAudio(
            ByteBuffer buffer, int audioFormat, int channelCount, int sampleRate) {
        final int capacity = buffer.capacity();
        final byte[] output = new byte[capacity];
        if (audioFormat != AudioFormat.ENCODING_PCM_16BIT
                || sampleRate <= 0
                || channelCount <= 0) {
            writeBuffer(buffer, output);
            return;
        }
        ensureCapture(sampleRate, channelCount);
        readRing(output);
        writeBuffer(buffer, output);
    }

    private static void writeBuffer(ByteBuffer buffer, byte[] output) {
        final int position = buffer.position();
        buffer.position(0);
        buffer.put(output, 0, Math.min(output.length, buffer.capacity()));
        buffer.position(position);
    }

    private static void ensureCapture(int sampleRate, int channelCount) {
        if (!isSupported()) {
            return;
        }
        synchronized (LOCK) {
            if (capturing
                    && recorder != null
                    && captureSampleRate == sampleRate
                    && captureChannelCount == channelCount) {
                return;
            }
        }
        stopCapture();
        startCapture(sampleRate, channelCount);
    }

    private static void startCapture(int sampleRate, int channelCount) {
        final MediaProjection projection =
                OrientationAwareScreenCapturer.instantMirrorMediaProjection();
        if (projection == null) {
            logStartFailure("Playback audio capture is waiting for MediaProjection");
            return;
        }
        try {
            final int channelMask = channelCount > 1
                    ? AudioFormat.CHANNEL_IN_STEREO
                    : AudioFormat.CHANNEL_IN_MONO;
            final int minBuffer = AudioRecord.getMinBufferSize(
                    sampleRate, channelMask, AudioFormat.ENCODING_PCM_16BIT);
            if (minBuffer <= 0) {
                logStartFailure("Playback audio capture buffer size was invalid");
                return;
            }
            final AudioPlaybackCaptureConfiguration playbackConfig =
                    new AudioPlaybackCaptureConfiguration.Builder(projection)
                            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                            .addMatchingUsage(AudioAttributes.USAGE_GAME)
                            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                            .build();
            final AudioRecord nextRecorder = new AudioRecord.Builder()
                    .setAudioFormat(
                            new AudioFormat.Builder()
                                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                    .setSampleRate(sampleRate)
                                    .setChannelMask(channelMask)
                                    .build())
                    .setBufferSizeInBytes(Math.max(minBuffer * 2, sampleRate * channelCount))
                    .setAudioPlaybackCaptureConfig(playbackConfig)
                    .build();
            if (nextRecorder.getState() != AudioRecord.STATE_INITIALIZED) {
                nextRecorder.release();
                logStartFailure("Playback audio recorder failed to initialize");
                return;
            }
            nextRecorder.startRecording();
            synchronized (LOCK) {
                recorder = nextRecorder;
                captureSampleRate = sampleRate;
                captureChannelCount = channelCount;
                ring = new byte[Math.max(sampleRate * channelCount * 2 / 2, 4096)];
                writePos = 0;
                readPos = 0;
                available = 0;
                captureScratch = new byte[Math.max(minBuffer, sampleRate * channelCount / 10)];
                capturing = true;
                loggedStartFailure = false;
                captureThread = new Thread(InstantMirrorPlaybackAudio::captureLoop, "InstantMirrorPlaybackAudio");
                captureThread.start();
            }
            lastStatus = "capturing " + sampleRate + " Hz, channels=" + channelCount;
            Log.i(TAG, "Playback audio capture started at " + sampleRate + " Hz, channels=" + channelCount);
        } catch (Exception error) {
            logStartFailure("Playback audio capture could not start: " + error);
            stopCapture();
        }
    }

    private static void captureLoop() {
        while (capturing) {
            final AudioRecord activeRecorder;
            final byte[] scratch;
            synchronized (LOCK) {
                activeRecorder = recorder;
                scratch = captureScratch;
            }
            if (activeRecorder == null || scratch.length == 0) {
                break;
            }
            final int bytesRead;
            try {
                bytesRead = activeRecorder.read(scratch, 0, scratch.length);
            } catch (Exception error) {
                Log.w(TAG, "Playback audio read failed: " + error);
                break;
            }
            if (bytesRead <= 0) {
                continue;
            }
            capturedBytes += bytesRead;
            updatePeak(scratch, bytesRead);
            writeRing(scratch, bytesRead);
        }
    }

    private static void updatePeak(byte[] data, int length) {
        int peak = lastPeak;
        for (int i = 0; i + 1 < length; i += 2) {
            int sample = (data[i] & 0xff) | (data[i + 1] << 8);
            if (sample > 32767) {
                sample -= 65536;
            }
            int abs = Math.abs(sample);
            if (abs > peak) {
                peak = abs;
            }
        }
        lastPeak = peak;
    }

    private static void writeRing(byte[] data, int length) {
        synchronized (LOCK) {
            if (ring.length == 0) {
                return;
            }
            for (int i = 0; i < length; i++) {
                if (available == ring.length) {
                    readPos = (readPos + 1) % ring.length;
                    available--;
                }
                ring[writePos] = data[i];
                writePos = (writePos + 1) % ring.length;
                available++;
            }
        }
    }

    private static void readRing(byte[] output) {
        synchronized (LOCK) {
            for (int i = 0; i < output.length; i++) {
                if (available == 0) {
                    output[i] = 0;
                    continue;
                }
                output[i] = ring[readPos];
                readPos = (readPos + 1) % ring.length;
                available--;
            }
        }
    }

    private static void stopCapture() {
        final Thread thread;
        final AudioRecord activeRecorder;
        synchronized (LOCK) {
            capturing = false;
            lastPeak = 0;
            capturedBytes = 0;
            thread = captureThread;
            captureThread = null;
            activeRecorder = recorder;
            recorder = null;
            available = 0;
            writePos = 0;
            readPos = 0;
        }
        if (activeRecorder != null) {
            try {
                activeRecorder.stop();
            } catch (Exception ignored) {
            }
            activeRecorder.release();
        }
        if (thread != null && thread != Thread.currentThread()) {
            try {
                thread.join(400);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
    }

    private static void logStartFailure(String message) {
        lastStatus = message;
        if (!loggedStartFailure) {
            loggedStartFailure = true;
            Log.w(TAG, message);
        }
    }
}
