package com.drawingtablet.client;

import android.media.MediaCodec;
import android.media.MediaFormat;
import android.os.Process;
import android.util.Log;
import android.view.Surface;

import java.nio.ByteBuffer;
import java.util.Arrays;
import java.util.Locale;

/**
 * Hardware AVC decoder targeting Qualcomm OMX low-latency direct-to-Surface rendering.
 * Zero per-frame heap allocations on steady state.
 */
final class VideoDecoder {
    private static final String TAG = "DrawingTablet";
    private static final int PTS_RING = 64;

    interface Callback {
        void onFirstFrameDecoded();
        void onFramePresented(float vpX, float vpY);
        void onRequestKeyframe();
        void onDecoderError(String message);
    }

    private final Callback callback;
    private final Object lock = new Object();

    private Surface surface;
    private int width;
    private int height;
    private int streamWidth;
    private int streamHeight;

    private MediaCodec codec;
    private Thread outputThread;
    private volatile boolean running;
    private volatile boolean firstFrameSeen;

    /* Parallel ring mapping synthetic PTS (us) -> enqueue wall time (ns) and frame viewport */
    private final long[] ptsRing = new long[PTS_RING];
    private final long[] enqNsRing = new long[PTS_RING];
    private final float[] vpXRing = new float[PTS_RING];
    private final float[] vpYRing = new float[PTS_RING];
    private int ringIdx;

    private volatile int decodedCount;
    private volatile int droppedCount;
    private volatile float avgDecodeMs;
    private volatile float currentFps;
    private long fpsWindowStartNs;
    private int fpsWindowFrames;
    private long lastStatsLogNs;

    private long syntheticPtsUs = 1;
    private byte[] patchedKeyframeBuf = new byte[256 * 1024];

    VideoDecoder(Callback callback) {
        this.callback = callback;
    }

    void setVideoSize(int w, int h) {
        synchronized (lock) {
            if (w > 0 && h > 0 && (w != streamWidth || h != streamHeight)) {
                releaseLocked();
                this.streamWidth = w;
                this.streamHeight = h;
                this.firstFrameSeen = false;
            }
        }
    }

    void setSurface(Surface s, int w, int h) {
        synchronized (lock) {
            if (s != surface) {
                releaseLocked();
                this.surface = s;
                this.width = w;
                this.height = h;
                this.firstFrameSeen = false;
            } else {
                this.width = w;
                this.height = h;
            }
        }
    }

    void reset() {
        synchronized (lock) {
            releaseLocked();
            firstFrameSeen = false;
            decodedCount = 0;
            droppedCount = 0;
            avgDecodeMs = 0f;
            currentFps = 0f;
            fpsWindowFrames = 0;
            fpsWindowStartNs = 0;
        }
    }

    void release() {
        synchronized (lock) {
            releaseLocked();
        }
    }

    private void releaseLocked() {
        running = false;
        Thread t = outputThread;
        outputThread = null;
        if (t != null) {
            t.interrupt();
            try {
                t.join(250);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }
        if (codec != null) {
            try {
                codec.stop();
            } catch (Exception ignored) {
            }
            try {
                codec.release();
            } catch (Exception ignored) {
            }
            codec = null;
        }
    }

    int getDecodedCount() { return decodedCount; }
    int getDroppedCount() { return droppedCount; }
    float getAvgDecodeMs() { return avgDecodeMs; }
    float getCurrentFps() { return currentFps; }

    void decodeFrame(byte[] data, int length, boolean isKeyframe, float vpX, float vpY) {
        synchronized (lock) {
            if (surface == null || !surface.isValid()) {
                return;
            }
            if (codec == null) {
                if (!isKeyframe) {
                    return;
                }
                if (!initCodecLocked(data, length)) {
                    return;
                }
            }
            MediaCodec c = codec;
            if (c == null) return;

            try {
                byte[] sendData = data;
                int sendLen = length;
                if (isKeyframe) {
                    int needed = length + 64;
                    if (patchedKeyframeBuf.length < needed) {
                        patchedKeyframeBuf = new byte[Math.max(needed, patchedKeyframeBuf.length * 2)];
                    }
                    int patchedLen = H264SpsPatcher.patchAnnexBKeyframe(data, length, patchedKeyframeBuf);
                    if (patchedLen > 0) {
                        sendData = patchedKeyframeBuf;
                        sendLen = patchedLen;
                    }
                }

                int inIdx = c.dequeueInputBuffer(10000);
                if (inIdx < 0) {
                    droppedCount++;
                    if (!isKeyframe) {
                        callback.onRequestKeyframe();
                    }
                    return;
                }
                ByteBuffer inBuf = c.getInputBuffer(inIdx);
                if (inBuf == null) {
                    c.queueInputBuffer(inIdx, 0, 0, 0, 0);
                    return;
                }
                inBuf.clear();
                if (sendLen > inBuf.remaining()) {
                    Log.w(TAG, "Frame too large for input buffer: " + sendLen + " > " + inBuf.remaining());
                    droppedCount++;
                    c.queueInputBuffer(inIdx, 0, 0, 0, 0);
                    callback.onRequestKeyframe();
                    return;
                }
                inBuf.put(sendData, 0, sendLen);

                long pts = syntheticPtsUs++;
                int slot = (ringIdx++) & (PTS_RING - 1);
                ptsRing[slot] = pts;
                enqNsRing[slot] = System.nanoTime();
                vpXRing[slot] = vpX;
                vpYRing[slot] = vpY;

                int flags = isKeyframe ? MediaCodec.BUFFER_FLAG_KEY_FRAME : 0;
                c.queueInputBuffer(inIdx, 0, sendLen, pts, flags);
            } catch (Exception e) {
                Log.e(TAG, "decodeFrame error", e);
                releaseLocked();
                callback.onRequestKeyframe();
            }
        }
    }

    private boolean initCodecLocked(byte[] annexB, int length) {
        int[] spsRange = findNal(annexB, length, 7);
        int[] ppsRange = findNal(annexB, length, 8);
        if (spsRange == null || ppsRange == null) {
            Log.w(TAG, "Keyframe missing SPS/PPS (sps=" + (spsRange != null) + ", pps=" + (ppsRange != null) + ")");
            return false;
        }

        byte[] spsBytes = H264SpsPatcher.patchSpsWithStartCode(Arrays.copyOfRange(annexB, spsRange[0], spsRange[1]));
        ByteBuffer csd0 = ByteBuffer.wrap(spsBytes);
        ByteBuffer csd1 = ByteBuffer.wrap(Arrays.copyOfRange(annexB, ppsRange[0], ppsRange[1]));

        int w = streamWidth > 0 ? streamWidth : (width > 0 ? width : 2000);
        int h = streamHeight > 0 ? streamHeight : (height > 0 ? height : 1200);

        /* Try low-latency Qualcomm config at max supported 1200p operating rate (120), then 60, then base */
        int[] attempts = {0, 1, 2};
        for (int attempt : attempts) {
            MediaCodec c = null;
            try {
                c = MediaCodec.createDecoderByType("video/avc");
                MediaFormat fmt = MediaFormat.createVideoFormat("video/avc", w, h);
                fmt.setByteBuffer("csd-0", csd0.duplicate());
                fmt.setByteBuffer("csd-1", csd1.duplicate());
                fmt.setInteger(MediaFormat.KEY_PRIORITY, 0);
                fmt.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, Math.max(w * h, 1024 * 1024));
                if (attempt == 0) {
                    fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, 120);
                    fmt.setInteger("low-latency", 1);
                    fmt.setInteger("vendor.qti-ext-dec-low-latency.enable", 1);
                    fmt.setInteger("vendor.qti-ext-dec-picture-order.enable", 1);
                } else if (attempt == 1) {
                    fmt.setInteger(MediaFormat.KEY_OPERATING_RATE, 60);
                    fmt.setInteger("low-latency", 1);
                }
                c.configure(fmt, surface, null, 0);
                c.start();

                codec = c;
                running = true;
                fpsWindowStartNs = System.nanoTime();
                lastStatsLogNs = fpsWindowStartNs;
                fpsWindowFrames = 0;
                final MediaCodec activeCodec = c;
                outputThread = new Thread(() -> drainOutputLoop(activeCodec), "DT-DecOut");
                outputThread.start();
                Log.i(TAG, "MediaCodec started: " + c.getName() + " " + w + "x" + h + " mode=" + attempt + " spsLen=" + spsBytes.length);
                return true;
            } catch (Exception e) {
                Log.w(TAG, "MediaCodec configure attempt " + attempt + " failed: " + e.getMessage());
                if (c != null) {
                    try {
                        c.release();
                    } catch (Exception ignored) {
                    }
                }
            }
        }
        callback.onDecoderError("Failed to initialize H.264 decoder");
        return false;
    }

    private void drainOutputLoop(MediaCodec c) {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
        MediaCodec.BufferInfo nextInfo = new MediaCodec.BufferInfo();
        while (running) {
            int outIdx;
            try {
                outIdx = c.dequeueOutputBuffer(info, 10000);
            } catch (IllegalStateException e) {
                if (running) {
                    Log.w(TAG, "dequeueOutputBuffer stopped: " + e.getMessage());
                }
                break;
            }
            if (outIdx >= 0) {
                /* Drain any additional ready frames and render only the newest one to cut display lag. */
                while (running) {
                    int nextIdx;
                    try {
                        nextIdx = c.dequeueOutputBuffer(nextInfo, 0);
                    } catch (IllegalStateException e) {
                        nextIdx = -1;
                    }
                    if (nextIdx >= 0) {
                        try {
                            c.releaseOutputBuffer(outIdx, false);
                        } catch (Exception ignored) {
                        }
                        outIdx = nextIdx;
                        info.set(nextInfo.offset, nextInfo.size, nextInfo.presentationTimeUs, nextInfo.flags);
                        droppedCount++;
                    } else {
                        break;
                    }
                }

                long outPts = info.presentationTimeUs;
                long nowNs = System.nanoTime();
                float vpX = -1f;
                float vpY = -1f;
                long enqNs = 0;
                for (int i = 0; i < PTS_RING; i++) {
                    if (ptsRing[i] == outPts) {
                        enqNs = enqNsRing[i];
                        vpX = vpXRing[i];
                        vpY = vpYRing[i];
                        break;
                    }
                }
                try {
                    c.releaseOutputBuffer(outIdx, true);
                } catch (Exception e) {
                    if (running) Log.w(TAG, "releaseOutputBuffer failed: " + e.getMessage());
                    break;
                }

                if (enqNs > 0) {
                    float decMs = (nowNs - enqNs) / 1_000_000f;
                    int dc = ++decodedCount;
                    avgDecodeMs = (dc == 1) ? decMs : (avgDecodeMs * 0.85f + decMs * 0.15f);
                } else {
                    decodedCount++;
                }

                fpsWindowFrames++;
                long elapsed = nowNs - fpsWindowStartNs;
                if (elapsed >= 500_000_000L) {
                    currentFps = fpsWindowFrames * 1_000_000_000f / elapsed;
                    fpsWindowFrames = 0;
                    fpsWindowStartNs = nowNs;
                }
                if (nowNs - lastStatsLogNs >= 2_000_000_000L) {
                    lastStatsLogNs = nowNs;
                    Log.i(TAG, String.format(Locale.US, "Decode stats: fps=%.1f decMs=%.2f decoded=%d dropped=%d",
                            currentFps, avgDecodeMs, decodedCount, droppedCount));
                }

                if (!firstFrameSeen) {
                    firstFrameSeen = true;
                    callback.onFirstFrameDecoded();
                }
                if (vpX >= 0f && vpY >= 0f) {
                    callback.onFramePresented(vpX, vpY);
                }
            }
        }
    }

    /** Returns [startIncludingStartCode, endExclusive] for first matching H.264 NAL type, or null. */
    private static int[] findNal(byte[] buf, int len, int targetType) {
        int i = 0;
        while (i + 3 < len) {
            int scLen = 0;
            if (buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 1) {
                scLen = 3;
            } else if (i + 4 < len && buf[i] == 0 && buf[i + 1] == 0 && buf[i + 2] == 0 && buf[i + 3] == 1) {
                scLen = 4;
            }
            if (scLen > 0) {
                int nalStart = i;
                int nalType = buf[i + scLen] & 0x1F;
                int j = i + scLen + 1;
                while (j + 3 < len) {
                    if ((buf[j] == 0 && buf[j + 1] == 0 && buf[j + 2] == 1) ||
                        (j + 4 <= len && buf[j] == 0 && buf[j + 1] == 0 && buf[j + 2] == 0 && buf[j + 3] == 1)) {
                        break;
                    }
                    j++;
                }
                int nalEnd = (j + 3 < len) ? j : len;
                if (nalType == targetType) {
                    return new int[]{nalStart, nalEnd};
                }
                i = nalEnd;
            } else {
                i++;
            }
        }
        return null;
    }
}
