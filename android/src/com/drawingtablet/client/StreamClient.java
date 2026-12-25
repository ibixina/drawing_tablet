package com.drawingtablet.client;

import android.os.Process;
import android.util.Log;

import java.io.EOFException;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.charset.StandardCharsets;

/**
 * Dual-socket USB (adb reverse) client:
 *  - Port 27183: Handshake + Config + H.264 Annex-B frames + status messages
 *  - Port 27184: Zero-allocation fixed 32-byte pen/pan/control ring queue
 */
final class StreamClient {
    private static final String TAG = "DrawingTablet";
    private static final int VIDEO_PORT = 27183;
    private static final int INPUT_PORT = 27184;
    private static final int PROTOCOL_VERSION = 1;

    private static final int HANDSHAKE_SIZE = 24;
    private static final int CONFIG_SIZE = 32;
    private static final int FRAME_HEADER_SIZE = 28;
    private static final int INPUT_PACKET_SIZE = 32;

    private static final int FRAME_TYPE_VIDEO = 0x01;
    private static final int FRAME_TYPE_STATUS = 0x02;
    private static final int FRAME_FLAG_KEYFRAME = 0x01;

    static final int INPUT_PEN_HOVER = 0x10;
    static final int INPUT_PEN_DOWN = 0x11;
    static final int INPUT_PEN_MOVE = 0x12;
    static final int INPUT_PEN_UP = 0x13;
    static final int INPUT_PEN_HOVER_EXIT = 0x14;
    static final int INPUT_PAN_DELTA = 0x20;
    static final int INPUT_REQ_KEYFRAME = 0x21;
    static final int INPUT_METRICS_REPORT = 0x22;
    static final int INPUT_SNAP_VIEWPORT = 0x23;

    static final int QUADRANT_TOP_LEFT = 0;
    static final int QUADRANT_TOP_RIGHT = 1;
    static final int QUADRANT_BOTTOM_LEFT = 2;
    static final int QUADRANT_BOTTOM_RIGHT = 3;

    static final int TOOL_STYLUS = 1;
    static final int TOOL_ERASER = 2;

    private static final int QUEUE_CAP = 512; /* power of 2 */
    private static final int QUEUE_MASK = QUEUE_CAP - 1;

    interface Listener {
        void onConnected(int videoW, int videoH, float macW, float macH, float vpW, float vpH, int flags);
        void onDisconnected();
        void onStatusText(String text);
        void onFrameReceived(byte[] data, int length, boolean isKeyframe, float vpX, float vpY);
    }

    private final Listener listener;
    private final VideoDecoder decoder;

    private volatile boolean running;
    private volatile int surfaceW = 2000;
    private volatile int surfaceH = 1200;
    private volatile float dpiX = 224.778f;
    private volatile float dpiY = 225.777f;

    private Thread videoThread;
    private Thread inputThread;
    private volatile Socket videoSocket;
    private volatile Socket inputSocket;

    /* Zero-allocation fixed ring buffer for input packets */
    private final byte[][] queue = new byte[QUEUE_CAP][INPUT_PACKET_SIZE];
    private final byte[] sendScratch = new byte[QUEUE_CAP * INPUT_PACKET_SIZE];
    private final Object qLock = new Object();
    private int qHead;
    private int qTail;
    private int qCount;

    StreamClient(Listener listener, VideoDecoder decoder) {
        this.listener = listener;
        this.decoder = decoder;
    }

    void updateDisplayMetrics(int w, int h, float xdpi, float ydpi) {
        this.surfaceW = w;
        this.surfaceH = h;
        this.dpiX = xdpi > 50f ? xdpi : 224.778f;
        this.dpiY = ydpi > 50f ? ydpi : 225.777f;
    }

    void start() {
        if (running) return;
        running = true;
        inputThread = new Thread(this::inputLoop, "DT-InputTx");
        inputThread.start();
        videoThread = new Thread(this::videoLoop, "DT-VideoRx");
        videoThread.start();
    }

    void stop() {
        running = false;
        closeQuietly(videoSocket);
        closeQuietly(inputSocket);
        synchronized (qLock) {
            qLock.notifyAll();
        }
        if (videoThread != null) {
            videoThread.interrupt();
            videoThread = null;
        }
        if (inputThread != null) {
            inputThread.interrupt();
            inputThread = null;
        }
    }

    void sendPen(int type, int toolType, float u, float v, float pressure, float tiltX, float tiltY, float frameVpX, float frameVpY) {
        synchronized (qLock) {
            if (qCount >= QUEUE_CAP) {
                /* Drop oldest sample to keep latest tip position responsive */
                qHead = (qHead + 1) & QUEUE_MASK;
                qCount--;
            }
            byte[] p = queue[qTail];
            p[0] = (byte) type;
            p[1] = 0;
            p[2] = (byte) toolType;
            p[3] = 0;
            writeBeFloat(p, 4, u);
            writeBeFloat(p, 8, v);
            writeBeFloat(p, 12, pressure);
            writeBeFloat(p, 16, tiltX);
            writeBeFloat(p, 20, tiltY);
            writeBeFloat(p, 24, frameVpX);
            writeBeFloat(p, 28, frameVpY);
            qTail = (qTail + 1) & QUEUE_MASK;
            qCount++;
            qLock.notify();
        }
    }

    void sendPanDelta(float dxNorm, float dyNorm) {
        synchronized (qLock) {
            /* Coalesce consecutive PAN_DELTA packets at tail to avoid backlog */
            if (qCount > 0) {
                int lastIdx = (qTail - 1) & QUEUE_MASK;
                byte[] last = queue[lastIdx];
                if ((last[0] & 0xFF) == INPUT_PAN_DELTA) {
                    float prevDx = readBeFloat(last, 4);
                    float prevDy = readBeFloat(last, 8);
                    writeBeFloat(last, 4, prevDx + dxNorm);
                    writeBeFloat(last, 8, prevDy + dyNorm);
                    qLock.notify();
                    return;
                }
            }
            if (qCount >= QUEUE_CAP) return;
            byte[] p = queue[qTail];
            p[0] = (byte) INPUT_PAN_DELTA;
            p[1] = 0; p[2] = 0; p[3] = 0;
            writeBeFloat(p, 4, dxNorm);
            writeBeFloat(p, 8, dyNorm);
            for (int i = 12; i < INPUT_PACKET_SIZE; i++) p[i] = 0;
            qTail = (qTail + 1) & QUEUE_MASK;
            qCount++;
            qLock.notify();
        }
    }

    void sendSnapQuadrant(int quadrant) {
        synchronized (qLock) {
            if (qCount >= QUEUE_CAP) return;
            byte[] p = queue[qTail];
            p[0] = (byte) INPUT_SNAP_VIEWPORT;
            p[1] = (byte) quadrant;
            for (int i = 2; i < INPUT_PACKET_SIZE; i++) p[i] = 0;
            qTail = (qTail + 1) & QUEUE_MASK;
            qCount++;
            qLock.notify();
        }
    }

    void sendRequestKeyframe() {
        synchronized (qLock) {
            if (qCount >= QUEUE_CAP) return;
            byte[] p = queue[qTail];
            p[0] = (byte) INPUT_REQ_KEYFRAME;
            for (int i = 1; i < INPUT_PACKET_SIZE; i++) p[i] = 0;
            qTail = (qTail + 1) & QUEUE_MASK;
            qCount++;
            qLock.notify();
        }
    }

    void sendMetrics(float fps, float avgDecodeMs, int decoded, int dropped) {
        synchronized (qLock) {
            if (qCount >= QUEUE_CAP) return;
            byte[] p = queue[qTail];
            p[0] = (byte) INPUT_METRICS_REPORT;
            p[1] = 0; p[2] = 0; p[3] = 0;
            writeBeFloat(p, 4, fps);
            writeBeFloat(p, 8, avgDecodeMs);
            writeBeInt(p, 12, decoded);
            writeBeInt(p, 16, dropped);
            for (int i = 20; i < INPUT_PACKET_SIZE; i++) p[i] = 0;
            qTail = (qTail + 1) & QUEUE_MASK;
            qCount++;
            qLock.notify();
        }
    }

    private void inputLoop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        while (running) {
            Socket sock = null;
            try {
                sock = new Socket();
                sock.setTcpNoDelay(true);
                sock.connect(new InetSocketAddress("127.0.0.1", INPUT_PORT), 1000);
                inputSocket = sock;
                OutputStream out = sock.getOutputStream();
                Log.i(TAG, "Input socket connected");

                while (running) {
                    int nBytes = 0;
                    synchronized (qLock) {
                        while (qCount == 0 && running) {
                            qLock.wait(250);
                        }
                        if (!running) break;
                        while (qCount > 0 && nBytes + INPUT_PACKET_SIZE <= sendScratch.length) {
                            System.arraycopy(queue[qHead], 0, sendScratch, nBytes, INPUT_PACKET_SIZE);
                            qHead = (qHead + 1) & QUEUE_MASK;
                            qCount--;
                            nBytes += INPUT_PACKET_SIZE;
                        }
                    }
                    if (nBytes > 0) {
                        out.write(sendScratch, 0, nBytes);
                        out.flush();
                    }
                }
            } catch (InterruptedException ignored) {
                break;
            } catch (IOException e) {
                if (running) {
                    sleepQuietly(500);
                }
            } finally {
                closeQuietly(sock);
                if (inputSocket == sock) inputSocket = null;
            }
        }
    }

    private void videoLoop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_DISPLAY);
        byte[] hs = new byte[HANDSHAKE_SIZE];
        byte[] cfg = new byte[CONFIG_SIZE];
        byte[] hdr = new byte[FRAME_HEADER_SIZE];
        byte[] payload = new byte[512 * 1024];

        while (running) {
            Socket sock = null;
            try {
                sock = new Socket();
                sock.setTcpNoDelay(true);
                sock.setReceiveBufferSize(131072);
                sock.connect(new InetSocketAddress("127.0.0.1", VIDEO_PORT), 1000);
                videoSocket = sock;
                OutputStream out = sock.getOutputStream();
                InputStream in = sock.getInputStream();

                int w = surfaceW;
                int h = surfaceH;
                int dpiXm = Math.round(dpiX * 1000f);
                int dpiYm = Math.round(dpiY * 1000f);

                hs[0] = 'D'; hs[1] = 'T'; hs[2] = 'A'; hs[3] = 'B';
                writeBeShort(hs, 4, PROTOCOL_VERSION);
                writeBeShort(hs, 6, 0);
                writeBeInt(hs, 8, w);
                writeBeInt(hs, 12, h);
                writeBeInt(hs, 16, dpiXm);
                writeBeInt(hs, 20, dpiYm);
                out.write(hs);
                out.flush();

                readExact(in, cfg, CONFIG_SIZE);
                if (cfg[0] != 'D' || cfg[1] != 'T' || cfg[2] != 'M' || cfg[3] != 'C') {
                    throw new IOException("Bad DTMC magic");
                }
                int videoW = readBeInt(cfg, 4);
                int videoH = readBeInt(cfg, 8);
                float macW = readBeInt(cfg, 12) / 100f;
                float macH = readBeInt(cfg, 16) / 100f;
                float vpW = readBeInt(cfg, 20) / 100f;
                float vpH = readBeInt(cfg, 24) / 100f;
                int flags = readBeInt(cfg, 28);

                Log.i(TAG, "Connected DTMC video=" + videoW + "x" + videoH + " mac=" + macW + "x" + macH + " vp=" + vpW + "x" + vpH + " flags=" + flags);
                decoder.reset();
                listener.onConnected(videoW, videoH, macW, macH, vpW, vpH, flags);

                long lastMetricsMs = System.currentTimeMillis();
                while (running) {
                    readExact(in, hdr, FRAME_HEADER_SIZE);
                    int type = hdr[0] & 0xFF;
                    int fFlags = hdr[1] & 0xFF;
                    float vpX = readBeInt(hdr, 16) / 100f;
                    float vpY = readBeInt(hdr, 20) / 100f;
                    int payloadLen = readBeInt(hdr, 24);

                    if (payloadLen < 0 || payloadLen > 8 * 1024 * 1024) {
                        throw new IOException("Invalid payload length: " + payloadLen);
                    }
                    if (payloadLen > payload.length) {
                        payload = new byte[Math.max(payloadLen, payload.length * 2)];
                    }
                    if (payloadLen > 0) {
                        readExact(in, payload, payloadLen);
                    }

                    if (type == FRAME_TYPE_VIDEO && payloadLen > 0) {
                        boolean isKey = (fFlags & FRAME_FLAG_KEYFRAME) != 0;
                        listener.onFrameReceived(payload, payloadLen, isKey, vpX, vpY);
                    } else if (type == FRAME_TYPE_STATUS) {
                        String text = payloadLen > 0
                                ? new String(payload, 0, payloadLen, StandardCharsets.UTF_8)
                                : "";
                        listener.onStatusText(text);
                    }

                    long now = System.currentTimeMillis();
                    if (now - lastMetricsMs >= 1000L) {
                        lastMetricsMs = now;
                        sendMetrics(decoder.getCurrentFps(), decoder.getAvgDecodeMs(),
                                decoder.getDecodedCount(), decoder.getDroppedCount());
                    }
                }
            } catch (IOException e) {
                if (running) {
                    Log.d(TAG, "Video socket closed/retrying: " + e.getMessage());
                    decoder.reset();
                    listener.onDisconnected();
                    sleepQuietly(500);
                }
            } finally {
                closeQuietly(sock);
                if (videoSocket == sock) videoSocket = null;
            }
        }
    }

    private static void readExact(InputStream in, byte[] buf, int len) throws IOException {
        int got = 0;
        while (got < len) {
            int n = in.read(buf, got, len - got);
            if (n < 0) throw new EOFException("Stream ended");
            got += n;
        }
    }

    private static void closeQuietly(Socket s) {
        if (s != null) {
            try { s.close(); } catch (IOException ignored) {}
        }
    }

    private static void sleepQuietly(long ms) {
        try { Thread.sleep(ms); } catch (InterruptedException ignored) {}
    }

    private static void writeBeShort(byte[] p, int off, int v) {
        p[off] = (byte) ((v >>> 8) & 0xFF);
        p[off + 1] = (byte) (v & 0xFF);
    }

    private static void writeBeInt(byte[] p, int off, int v) {
        p[off] = (byte) ((v >>> 24) & 0xFF);
        p[off + 1] = (byte) ((v >>> 16) & 0xFF);
        p[off + 2] = (byte) ((v >>> 8) & 0xFF);
        p[off + 3] = (byte) (v & 0xFF);
    }

    private static void writeBeFloat(byte[] p, int off, float f) {
        writeBeInt(p, off, Float.floatToRawIntBits(f));
    }

    private static int readBeInt(byte[] p, int off) {
        return ((p[off] & 0xFF) << 24) |
               ((p[off + 1] & 0xFF) << 16) |
               ((p[off + 2] & 0xFF) << 8) |
               (p[off + 3] & 0xFF);
    }

    private static float readBeFloat(byte[] p, int off) {
        return Float.intBitsToFloat(readBeInt(p, off));
    }
}
