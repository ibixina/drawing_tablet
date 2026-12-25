package com.drawingtablet.client;

import android.content.Context;
import android.os.SystemClock;
import android.util.Log;
import android.view.MotionEvent;
import android.view.SurfaceHolder;
import android.view.SurfaceView;

/**
 * Fullscreen SurfaceView with zero-overhead direct hardware video rendering,
 * unbuffered S Pen input routing, and strict palm-rejected finger viewport panning.
 */
final class TabletSurfaceView extends SurfaceView implements SurfaceHolder.Callback {
    private static final String TAG = "DrawingTablet";
    private static final long PALM_REJECT_MS = 350L;
    private static final float PAN_DEADZONE_PX = 10f;
    private static final float MAX_FINGER_MAJOR_PX = 120f;
    private static final long TAP_MAX_DURATION_MS = 250L;
    private static final long DOUBLE_TAP_TIMEOUT_MS = 380L;
    private static final float TAP_SLOP_PX = 28f;
    private static final float DOUBLE_TAP_SLOP_PX = 140f;

    interface PanListener {
        void onPanStateChanged(boolean panning, float dxNorm, float dyNorm);
        void onStylusActive();
        void onQuadrantSnap(int quadrant);
    }

    private StreamClient client;
    private VideoDecoder decoder;
    private PanListener panListener;

    private volatile float frameVpX = -1f;
    private volatile float frameVpY = -1f;

    private boolean stylusActive;
    private long lastStylusTimeMs;

    private boolean fingerTracking;
    private boolean panEngaged;
    private float lastFingerX;
    private float lastFingerY;
    private float downFingerX;
    private float downFingerY;
    private int lastFingerCount;
    private long fingerDownTimeMs;
    private boolean fingerWasSingleOnly;
    private boolean fingerMovedBeyondTapSlop;
    private boolean hasPrevTap;
    private long prevTapUpTimeMs;
    private float prevTapX;
    private float prevTapY;
    private int prevTapQuadrant;

    TabletSurfaceView(Context context) {
        super(context);
        getHolder().addCallback(this);
        setFocusable(true);
        setFocusableInTouchMode(true);
        setKeepScreenOn(true);
    }

    void bind(StreamClient client, VideoDecoder decoder, PanListener panListener) {
        this.client = client;
        this.decoder = decoder;
        this.panListener = panListener;
    }

    void setPresentedViewport(float vpX, float vpY) {
        this.frameVpX = vpX;
        this.frameVpY = vpY;
    }

    @Override
    public void surfaceCreated(SurfaceHolder holder) {
        if (decoder != null) {
            decoder.setSurface(holder.getSurface(), getWidth(), getHeight());
        }
    }

    @Override
    public void surfaceChanged(SurfaceHolder holder, int format, int width, int height) {
        if (decoder != null) {
            decoder.setSurface(holder.getSurface(), width, height);
        }
    }

    @Override
    public void surfaceDestroyed(SurfaceHolder holder) {
        if (decoder != null) {
            decoder.setSurface(null, 0, 0);
        }
    }

    @Override
    public boolean onGenericMotionEvent(MotionEvent event) {
        if (client == null) return true;
        int action = event.getActionMasked();
        if (action == MotionEvent.ACTION_HOVER_ENTER ||
            action == MotionEvent.ACTION_HOVER_MOVE ||
            action == MotionEvent.ACTION_HOVER_EXIT) {
            int stylusIdx = findStylusPointer(event);
            if (stylusIdx >= 0) {
                if (action == MotionEvent.ACTION_HOVER_ENTER) {
                    requestUnbufferedDispatch(event);
                    hasPrevTap = false;
                    cancelFingerPan();
                    if (panListener != null) panListener.onStylusActive();
                }
                int tool = toProtocolTool(event.getToolType(stylusIdx));
                if (action == MotionEvent.ACTION_HOVER_EXIT) {
                    stylusActive = false;
                    lastStylusTimeMs = SystemClock.uptimeMillis();
                    emitStylus(StreamClient.INPUT_PEN_HOVER_EXIT, tool,
                            event.getX(stylusIdx), event.getY(stylusIdx), 0f, 0f, 0f);
                } else {
                    stylusActive = true;
                    lastStylusTimeMs = SystemClock.uptimeMillis();
                    int hist = event.getHistorySize();
                    for (int h = 0; h < hist; h++) {
                        float tilt = event.getHistoricalAxisValue(MotionEvent.AXIS_TILT, stylusIdx, h);
                        float orient = event.getHistoricalAxisValue(MotionEvent.AXIS_ORIENTATION, stylusIdx, h);
                        emitStylus(StreamClient.INPUT_PEN_HOVER, tool,
                                event.getHistoricalX(stylusIdx, h),
                                event.getHistoricalY(stylusIdx, h),
                                0f, calcTiltX(tilt, orient), calcTiltY(tilt, orient));
                    }
                    float tilt = event.getAxisValue(MotionEvent.AXIS_TILT, stylusIdx);
                    float orient = event.getAxisValue(MotionEvent.AXIS_ORIENTATION, stylusIdx);
                    emitStylus(StreamClient.INPUT_PEN_HOVER, tool,
                            event.getX(stylusIdx), event.getY(stylusIdx),
                            0f, calcTiltX(tilt, orient), calcTiltY(tilt, orient));
                }
            }
        }
        return true;
    }

    @Override
    public boolean onTouchEvent(MotionEvent event) {
        if (client == null) return true;
        int action = event.getActionMasked();
        int actionIdx = event.getActionIndex();
        boolean canceled = (event.getFlags() & MotionEvent.FLAG_CANCELED) != 0;

        int stylusIdx = findStylusPointer(event);
        if (stylusIdx >= 0) {
            int tool = toProtocolTool(event.getToolType(stylusIdx));
            stylusActive = true;
            lastStylusTimeMs = SystemClock.uptimeMillis();
            hasPrevTap = false;
            cancelFingerPan();
            if (panListener != null) panListener.onStylusActive();

            if (action == MotionEvent.ACTION_DOWN || action == MotionEvent.ACTION_POINTER_DOWN) {
                if (actionIdx == stylusIdx) {
                    requestUnbufferedDispatch(event);
                    float tilt = event.getAxisValue(MotionEvent.AXIS_TILT, stylusIdx);
                    float orient = event.getAxisValue(MotionEvent.AXIS_ORIENTATION, stylusIdx);
                    emitStylus(StreamClient.INPUT_PEN_DOWN, tool,
                            event.getX(stylusIdx), event.getY(stylusIdx),
                            event.getPressure(stylusIdx),
                            calcTiltX(tilt, orient), calcTiltY(tilt, orient));
                }
            } else if (action == MotionEvent.ACTION_MOVE) {
                int hist = event.getHistorySize();
                for (int h = 0; h < hist; h++) {
                    float tilt = event.getHistoricalAxisValue(MotionEvent.AXIS_TILT, stylusIdx, h);
                    float orient = event.getHistoricalAxisValue(MotionEvent.AXIS_ORIENTATION, stylusIdx, h);
                    emitStylus(StreamClient.INPUT_PEN_MOVE, tool,
                            event.getHistoricalX(stylusIdx, h),
                            event.getHistoricalY(stylusIdx, h),
                            event.getHistoricalPressure(stylusIdx, h),
                            calcTiltX(tilt, orient), calcTiltY(tilt, orient));
                }
                float tilt = event.getAxisValue(MotionEvent.AXIS_TILT, stylusIdx);
                float orient = event.getAxisValue(MotionEvent.AXIS_ORIENTATION, stylusIdx);
                emitStylus(StreamClient.INPUT_PEN_MOVE, tool,
                        event.getX(stylusIdx), event.getY(stylusIdx),
                        event.getPressure(stylusIdx),
                        calcTiltX(tilt, orient), calcTiltY(tilt, orient));
            } else if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_POINTER_UP ||
                       action == MotionEvent.ACTION_CANCEL || canceled) {
                if (action == MotionEvent.ACTION_UP || action == MotionEvent.ACTION_CANCEL ||
                    canceled || actionIdx == stylusIdx) {
                    emitStylus(StreamClient.INPUT_PEN_UP, tool,
                            event.getX(stylusIdx), event.getY(stylusIdx), 0f, 0f, 0f);
                    stylusActive = false;
                }
            }
            return true;
        }

        /* Strictly ignore fingers for drawing; allow finger panning and double-tap quadrant snaps */
        if (canceled || action == MotionEvent.ACTION_CANCEL) {
            hasPrevTap = false;
            cancelFingerPan();
            return true;
        }
        long nowMs = SystemClock.uptimeMillis();
        if (stylusActive || (nowMs - lastStylusTimeMs) < PALM_REJECT_MS) {
            hasPrevTap = false;
            cancelFingerPan();
            return true;
        }

        int skipIdx = (action == MotionEvent.ACTION_POINTER_UP) ? actionIdx : -1;
        int validCount = 0;
        float sumX = 0f;
        float sumY = 0f;
        int count = event.getPointerCount();
        for (int i = 0; i < count; i++) {
            if (i == skipIdx) continue;
            if (event.getToolType(i) != MotionEvent.TOOL_TYPE_FINGER) continue;
            if (event.getTouchMajor(i) > MAX_FINGER_MAJOR_PX) continue;
            sumX += event.getX(i);
            sumY += event.getY(i);
            validCount++;
        }

        if (action == MotionEvent.ACTION_UP || validCount == 0) {
            if (action == MotionEvent.ACTION_UP &&
                fingerTracking &&
                fingerWasSingleOnly &&
                !panEngaged &&
                !fingerMovedBeyondTapSlop &&
                (nowMs - fingerDownTimeMs) <= TAP_MAX_DURATION_MS &&
                getWidth() > 0 && getHeight() > 0) {
                boolean right = downFingerX >= getWidth() * 0.5f;
                boolean bottom = downFingerY >= getHeight() * 0.5f;
                int quad = (bottom ? 2 : 0) | (right ? 1 : 0);
                if (hasPrevTap &&
                    quad == prevTapQuadrant &&
                    (fingerDownTimeMs - prevTapUpTimeMs) <= DOUBLE_TAP_TIMEOUT_MS &&
                    Math.hypot(downFingerX - prevTapX, downFingerY - prevTapY) <= DOUBLE_TAP_SLOP_PX) {
                    hasPrevTap = false;
                    client.sendSnapQuadrant(quad);
                    Log.i(TAG, "Double-tap snap quadrant=" + quad);
                    if (panListener != null) {
                        panListener.onQuadrantSnap(quad);
                    }
                } else {
                    hasPrevTap = true;
                    prevTapUpTimeMs = nowMs;
                    prevTapX = downFingerX;
                    prevTapY = downFingerY;
                    prevTapQuadrant = quad;
                }
            } else if (action == MotionEvent.ACTION_UP && (panEngaged || fingerMovedBeyondTapSlop || !fingerWasSingleOnly)) {
                hasPrevTap = false;
            }
            cancelFingerPan();
            return true;
        }

        float cx = sumX / validCount;
        float cy = sumY / validCount;

        if (!fingerTracking || action == MotionEvent.ACTION_DOWN) {
            fingerTracking = true;
            panEngaged = false;
            downFingerX = cx;
            downFingerY = cy;
            lastFingerX = cx;
            lastFingerY = cy;
            lastFingerCount = validCount;
            fingerDownTimeMs = nowMs;
            fingerWasSingleOnly = (validCount == 1);
            fingerMovedBeyondTapSlop = false;
            return true;
        }

        if (validCount != lastFingerCount) {
            /* Re-anchor centroid when finger count changes so viewport doesn't jump */
            lastFingerX = cx;
            lastFingerY = cy;
            lastFingerCount = validCount;
            if (validCount > 1) {
                fingerWasSingleOnly = false;
                fingerMovedBeyondTapSlop = true;
            }
            return true;
        }

        if (!fingerMovedBeyondTapSlop &&
            Math.hypot(cx - downFingerX, cy - downFingerY) > TAP_SLOP_PX) {
            fingerMovedBeyondTapSlop = true;
        }

        if (!panEngaged) {
            float dist = (float) Math.hypot(cx - downFingerX, cy - downFingerY);
            if (dist >= PAN_DEADZONE_PX) {
                panEngaged = true;
                hasPrevTap = false;
                lastFingerX = cx;
                lastFingerY = cy;
            }
            return true;
        }

        float dx = cx - lastFingerX;
        float dy = cy - lastFingerY;
        lastFingerX = cx;
        lastFingerY = cy;

        int w = getWidth();
        int h = getHeight();
        if (w > 0 && h > 0 && (Math.abs(dx) > 0.25f || Math.abs(dy) > 0.25f)) {
            float dxNorm = dx / w;
            float dyNorm = dy / h;
            client.sendPanDelta(dxNorm, dyNorm);
            if (panListener != null) {
                panListener.onPanStateChanged(true, dxNorm, dyNorm);
            }
        }
        return true;
    }

    private void cancelFingerPan() {
        if (panEngaged && panListener != null) {
            panListener.onPanStateChanged(false, 0f, 0f);
        }
        fingerTracking = false;
        panEngaged = false;
        lastFingerCount = 0;
    }

    private void emitStylus(int type, int tool, float xPx, float yPx, float pressure, float tiltX, float tiltY) {
        int w = getWidth();
        int h = getHeight();
        if (w <= 0 || h <= 0) return;
        float u = clamp01(xPx / w);
        float v = clamp01(yPx / h);
        client.sendPen(type, tool, u, v, clamp01(pressure), tiltX, tiltY, frameVpX, frameVpY);
    }

    private static int findStylusPointer(MotionEvent ev) {
        int count = ev.getPointerCount();
        for (int i = 0; i < count; i++) {
            int tt = ev.getToolType(i);
            if (tt == MotionEvent.TOOL_TYPE_STYLUS || tt == MotionEvent.TOOL_TYPE_ERASER) {
                return i;
            }
        }
        return -1;
    }

    private static int toProtocolTool(int androidTool) {
        return (androidTool == MotionEvent.TOOL_TYPE_ERASER) ? StreamClient.TOOL_ERASER : StreamClient.TOOL_STYLUS;
    }

    private static float calcTiltX(float tiltRad, float orientRad) {
        return clamp11((float) (Math.sin(tiltRad) * Math.sin(orientRad)));
    }

    private static float calcTiltY(float tiltRad, float orientRad) {
        return clamp11((float) (-Math.sin(tiltRad) * Math.cos(orientRad)));
    }

    private static float clamp01(float x) {
        if (x < 0f) return 0f;
        if (x > 1f) return 1f;
        return x;
    }

    private static float clamp11(float x) {
        if (x < -1f) return -1f;
        if (x > 1f) return 1f;
        return x;
    }
}
