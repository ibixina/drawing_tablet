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
    private static final long TWO_FINGER_TAP_MAX_DURATION_MS = 320L;
    private static final long TWO_FINGER_PAIR_WINDOW_MS = 180L;
    private static final float TWO_FINGER_TAP_SLOP_PX = 36f;
    private static final float TWO_FINGER_PAN_DEADZONE_PX = 24f;

    interface PanListener {
        void onPanStateChanged(boolean panning, float dxNorm, float dyNorm);
        void onStylusActive();
        void onQuadrantSnap(int quadrant);
        void onViewLockChanged(boolean locked);
        void onLockedPanAttempt();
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
    private boolean viewLocked;
    private boolean lockedPanNotified;
    private float lastFingerX;
    private float lastFingerY;
    private float downFingerX;
    private float downFingerY;
    private int lastFingerCount;
    private int maxValidFingerCount;
    private boolean twoFingerCandidate;
    private int twoFingerId0 = -1;
    private int twoFingerId1 = -1;
    private float twoFingerDownX0;
    private float twoFingerDownY0;
    private float twoFingerDownX1;
    private float twoFingerDownY1;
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

    boolean isViewLocked() {
        return viewLocked;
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
                    resetFingerGestureState();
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
            resetFingerGestureState();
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

        /* Strictly ignore fingers for drawing; allow finger panning, double-tap snaps, and 2-finger lock toggle */
        if (canceled || action == MotionEvent.ACTION_CANCEL) {
            resetFingerGestureState();
            hasPrevTap = false;
            cancelFingerPan();
            return true;
        }
        long nowMs = SystemClock.uptimeMillis();
        if (stylusActive || (nowMs - lastStylusTimeMs) < PALM_REJECT_MS) {
            resetFingerGestureState();
            hasPrevTap = false;
            cancelFingerPan();
            return true;
        }

        int skipIdx = (action == MotionEvent.ACTION_POINTER_UP) ? actionIdx : -1;
        int validCount = 0;
        float sumX = 0f;
        float sumY = 0f;
        int id0 = -1, id1 = -1;
        float x0 = 0f, y0 = 0f, x1 = 0f, y1 = 0f;
        int count = event.getPointerCount();
        for (int i = 0; i < count; i++) {
            if (i == skipIdx) continue;
            if (event.getToolType(i) != MotionEvent.TOOL_TYPE_FINGER) continue;
            if (event.getTouchMajor(i) > MAX_FINGER_MAJOR_PX) continue;
            float px = event.getX(i);
            float py = event.getY(i);
            if (validCount == 0) {
                id0 = event.getPointerId(i);
                x0 = px;
                y0 = py;
            } else if (validCount == 1) {
                id1 = event.getPointerId(i);
                x1 = px;
                y1 = py;
            }
            sumX += px;
            sumY += py;
            validCount++;
        }

        if (action == MotionEvent.ACTION_UP || validCount == 0) {
            if (action == MotionEvent.ACTION_UP &&
                twoFingerCandidate &&
                maxValidFingerCount == 2 &&
                !panEngaged &&
                (nowMs - fingerDownTimeMs) <= TWO_FINGER_TAP_MAX_DURATION_MS) {
                viewLocked = !viewLocked;
                hasPrevTap = false;
                Log.i(TAG, "Two-finger tap viewLocked=" + viewLocked);
                if (panListener != null) {
                    panListener.onViewLockChanged(viewLocked);
                }
            } else if (!viewLocked &&
                action == MotionEvent.ACTION_UP &&
                fingerTracking &&
                fingerWasSingleOnly &&
                maxValidFingerCount == 1 &&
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
            resetFingerGestureState();
            cancelFingerPan();
            return true;
        }

        float cx = sumX / validCount;
        float cy = sumY / validCount;

        if (!fingerTracking || action == MotionEvent.ACTION_DOWN) {
            fingerTracking = true;
            panEngaged = false;
            lockedPanNotified = false;
            downFingerX = cx;
            downFingerY = cy;
            lastFingerX = cx;
            lastFingerY = cy;
            lastFingerCount = validCount;
            maxValidFingerCount = validCount;
            fingerDownTimeMs = nowMs;
            fingerWasSingleOnly = (validCount == 1);
            fingerMovedBeyondTapSlop = (validCount > 1);
            twoFingerCandidate = (validCount == 2);
            if (twoFingerCandidate) {
                twoFingerId0 = id0;
                twoFingerDownX0 = x0;
                twoFingerDownY0 = y0;
                twoFingerId1 = id1;
                twoFingerDownX1 = x1;
                twoFingerDownY1 = y1;
                hasPrevTap = false;
            } else if (validCount > 2) {
                hasPrevTap = false;
            }
            return true;
        }

        if (validCount != lastFingerCount) {
            /* Re-anchor centroid when finger count changes so viewport doesn't jump */
            lastFingerX = cx;
            lastFingerY = cy;
            lastFingerCount = validCount;
            if (validCount > maxValidFingerCount) {
                maxValidFingerCount = validCount;
            }
            if (!panEngaged) {
                downFingerX = cx;
                downFingerY = cy;
            }
            if (validCount == 2 && maxValidFingerCount == 2 && !panEngaged && !twoFingerCandidate &&
                (nowMs - fingerDownTimeMs) <= TWO_FINGER_PAIR_WINDOW_MS) {
                twoFingerCandidate = true;
                twoFingerId0 = id0;
                twoFingerDownX0 = x0;
                twoFingerDownY0 = y0;
                twoFingerId1 = id1;
                twoFingerDownX1 = x1;
                twoFingerDownY1 = y1;
                hasPrevTap = false;
                fingerWasSingleOnly = false;
                fingerMovedBeyondTapSlop = true;
            } else if (validCount > 2) {
                twoFingerCandidate = false;
                hasPrevTap = false;
                fingerWasSingleOnly = false;
                fingerMovedBeyondTapSlop = true;
            } else if (validCount > 1) {
                hasPrevTap = false;
                fingerWasSingleOnly = false;
                fingerMovedBeyondTapSlop = true;
            }
            return true;
        }

        if (twoFingerCandidate && action == MotionEvent.ACTION_MOVE) {
            int p0 = event.findPointerIndex(twoFingerId0);
            if (p0 >= 0 && Math.hypot(event.getX(p0) - twoFingerDownX0, event.getY(p0) - twoFingerDownY0) > TWO_FINGER_TAP_SLOP_PX) {
                twoFingerCandidate = false;
            }
            int p1 = event.findPointerIndex(twoFingerId1);
            if (p1 >= 0 && Math.hypot(event.getX(p1) - twoFingerDownX1, event.getY(p1) - twoFingerDownY1) > TWO_FINGER_TAP_SLOP_PX) {
                twoFingerCandidate = false;
            }
        }

        if (!fingerMovedBeyondTapSlop &&
            Math.hypot(cx - downFingerX, cy - downFingerY) > TAP_SLOP_PX) {
            fingerMovedBeyondTapSlop = true;
        }

        if (!panEngaged) {
            float dist = (float) Math.hypot(cx - downFingerX, cy - downFingerY);
            float deadzone = (validCount >= 2 || maxValidFingerCount >= 2) ? TWO_FINGER_PAN_DEADZONE_PX : PAN_DEADZONE_PX;
            if (dist >= deadzone) {
                panEngaged = true;
                twoFingerCandidate = false;
                hasPrevTap = false;
                lastFingerX = cx;
                lastFingerY = cy;
            }
            return true;
        }

        if (viewLocked) {
            if (!lockedPanNotified) {
                lockedPanNotified = true;
                if (panListener != null) {
                    panListener.onLockedPanAttempt();
                }
            }
            lastFingerX = cx;
            lastFingerY = cy;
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

    private void resetFingerGestureState() {
        twoFingerCandidate = false;
        twoFingerId0 = -1;
        twoFingerId1 = -1;
        maxValidFingerCount = 0;
        lockedPanNotified = false;
    }

    private void cancelFingerPan() {
        if (panEngaged && !viewLocked && panListener != null) {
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
