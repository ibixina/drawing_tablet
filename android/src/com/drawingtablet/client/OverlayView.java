package com.drawingtablet.client;

import android.content.Context;
import android.graphics.Canvas;
import android.graphics.Paint;
import android.graphics.RectF;
import android.view.View;

/**
 * Lightweight overlay that stays GONE (0% CPU/GPU cost) while drawing.
 * Shows either a clean status card (disconnected/waiting for permission)
 * or a subtle bottom-right viewport minimap while panning with fingers.
 */
final class OverlayView extends View {
    private boolean showStatus;
    private String statusTitle = "Waiting for Mac Host...";
    private String statusDetail = "Keep USB cable connected and open DrawingTablet on your Mac.";

    private boolean showMinimap;
    private float macW = 1470f;
    private float macH = 956f;
    private float vpW = 1143f;
    private float vpH = 683f;
    private float vpX = 0f;
    private float vpY = 0f;

    private boolean showToast;
    private String toastText = "";
    private boolean toastLocked;

    private final Paint cardPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint borderPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint lockedBorderPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint titlePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint detailPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint toastTextPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint vpFillPaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final Paint vpStrokePaint = new Paint(Paint.ANTI_ALIAS_FLAG);
    private final RectF rect = new RectF();
    private final RectF vpRect = new RectF();

    OverlayView(Context context) {
        super(context);
        float d = context.getResources().getDisplayMetrics().density;

        cardPaint.setColor(0xE011161E);
        cardPaint.setStyle(Paint.Style.FILL);

        borderPaint.setColor(0x664A90E2);
        borderPaint.setStyle(Paint.Style.STROKE);
        borderPaint.setStrokeWidth(1.5f * d);

        lockedBorderPaint.setColor(0xFF2DD4BF);
        lockedBorderPaint.setStyle(Paint.Style.STROKE);
        lockedBorderPaint.setStrokeWidth(1.5f * d);

        titlePaint.setColor(0xFFF1F5F9);
        titlePaint.setTextSize(19f * d);
        titlePaint.setTextAlign(Paint.Align.CENTER);
        titlePaint.setFakeBoldText(true);

        detailPaint.setColor(0xFF94A3B8);
        detailPaint.setTextSize(13f * d);
        detailPaint.setTextAlign(Paint.Align.CENTER);

        toastTextPaint.setColor(0xFFF1F5F9);
        toastTextPaint.setTextSize(14f * d);
        toastTextPaint.setTextAlign(Paint.Align.CENTER);
        toastTextPaint.setFakeBoldText(true);

        vpFillPaint.setColor(0x552DD4BF);
        vpFillPaint.setStyle(Paint.Style.FILL);

        vpStrokePaint.setColor(0xFF2DD4BF);
        vpStrokePaint.setStyle(Paint.Style.STROKE);
        vpStrokePaint.setStrokeWidth(2f * d);

        setWillNotDraw(false);
    }

    void setStatus(String title, String detail) {
        showStatus = true;
        showMinimap = false;
        showToast = false;
        statusTitle = title != null ? title : "";
        statusDetail = detail != null ? detail : "";
        setVisibility(View.VISIBLE);
        invalidate();
    }

    void clearStatus() {
        showStatus = false;
        if (!showMinimap && !showToast) {
            setVisibility(View.GONE);
        } else {
            invalidate();
        }
    }

    void updateMinimapConfig(float macW, float macH, float vpW, float vpH) {
        this.macW = macW > 1f ? macW : 1470f;
        this.macH = macH > 1f ? macH : 956f;
        this.vpW = vpW > 1f ? vpW : this.macW;
        this.vpH = vpH > 1f ? vpH : this.macH;
    }

    void showMinimapAt(float vpX, float vpY) {
        this.vpX = vpX;
        this.vpY = vpY;
        if (!showStatus) {
            showToast = false;
            showMinimap = true;
            setVisibility(View.VISIBLE);
            invalidate();
        }
    }

    void hideMinimap() {
        showMinimap = false;
        if (!showStatus && !showToast) {
            setVisibility(View.GONE);
        } else {
            invalidate();
        }
    }

    void showToast(String text, boolean locked) {
        toastText = text != null ? text : "";
        toastLocked = locked;
        if (!showStatus) {
            showMinimap = false;
            showToast = true;
            setVisibility(View.VISIBLE);
            invalidate();
        }
    }

    void hideToast() {
        showToast = false;
        if (!showStatus && !showMinimap) {
            setVisibility(View.GONE);
        } else {
            invalidate();
        }
    }

    @Override
    protected void onDraw(Canvas canvas) {
        int w = getWidth();
        int h = getHeight();
        float d = getResources().getDisplayMetrics().density;

        if (showStatus) {
            canvas.drawColor(0xFF0B0F14);
            float cardW = Math.min(w * 0.72f, 520f * d);
            float cardH = 128f * d;
            float left = (w - cardW) * 0.5f;
            float top = (h - cardH) * 0.5f;
            rect.set(left, top, left + cardW, top + cardH);
            canvas.drawRoundRect(rect, 16f * d, 16f * d, cardPaint);
            canvas.drawRoundRect(rect, 16f * d, 16f * d, borderPaint);
            canvas.drawText(statusTitle, w * 0.5f, top + 52f * d, titlePaint);
            canvas.drawText(statusDetail, w * 0.5f, top + 86f * d, detailPaint);
            return;
        }

        if (showMinimap) {
            float mapW = 160f * d;
            float mapH = mapW * (macH / macW);
            float margin = 20f * d;
            float left = w - mapW - margin;
            float top = h - mapH - margin;
            rect.set(left, top, left + mapW, top + mapH);
            canvas.drawRoundRect(rect, 6f * d, 6f * d, cardPaint);
            canvas.drawRoundRect(rect, 6f * d, 6f * d, borderPaint);

            float sx = mapW / macW;
            float sy = mapH / macH;
            float vx = Math.max(0f, Math.min(vpX, Math.max(0f, macW - vpW)));
            float vy = Math.max(0f, Math.min(vpY, Math.max(0f, macH - vpH)));
            vpRect.set(left + vx * sx, top + vy * sy, left + (vx + vpW) * sx, top + (vy + vpH) * sy);
            canvas.drawRoundRect(vpRect, 3f * d, 3f * d, vpFillPaint);
            canvas.drawRoundRect(vpRect, 3f * d, 3f * d, vpStrokePaint);
            return;
        }

        if (showToast) {
            float pillW = 148f * d;
            float pillH = 38f * d;
            float margin = 20f * d;
            float left = w - pillW - margin;
            float top = h - pillH - margin;
            rect.set(left, top, left + pillW, top + pillH);
            canvas.drawRoundRect(rect, pillH * 0.5f, pillH * 0.5f, cardPaint);
            canvas.drawRoundRect(rect, pillH * 0.5f, pillH * 0.5f, toastLocked ? lockedBorderPaint : borderPaint);
            float baseline = top + (pillH - (toastTextPaint.descent() + toastTextPaint.ascent())) * 0.5f;
            canvas.drawText(toastText, left + pillW * 0.5f, baseline, toastTextPaint);
        }
    }
}
