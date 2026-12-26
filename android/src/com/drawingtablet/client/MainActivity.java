package com.drawingtablet.client;

import android.app.Activity;
import android.graphics.Rect;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.util.DisplayMetrics;
import android.util.Log;
import android.view.ViewGroup;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.widget.FrameLayout;

public final class MainActivity extends Activity implements StreamClient.Listener, VideoDecoder.Callback, TabletSurfaceView.PanListener {
    private static final String TAG = "DrawingTablet";

    private TabletSurfaceView surfaceView;
    private OverlayView overlayView;
    private VideoDecoder decoder;
    private StreamClient client;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private final Runnable hideTransientOverlayTask = () -> {
        if (overlayView != null) {
            overlayView.hideMinimap();
            overlayView.hideToast();
        }
    };

    private volatile float macW = 1470f;
    private volatile float macH = 956f;
    private volatile float vpW = 1143f;
    private volatile float vpH = 683f;
    private volatile float curVpX = 0f;
    private volatile float curVpY = 0f;

    @Override
    protected void onCreate(Bundle savedInstanceState) {
        super.onCreate(savedInstanceState);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(0xFF000000);

        surfaceView = new TabletSurfaceView(this);
        overlayView = new OverlayView(this);
        root.addView(surfaceView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        root.addView(overlayView, new FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT));
        setContentView(root);
        applyImmersiveFullscreen();

        decoder = new VideoDecoder(this);
        client = new StreamClient(this, decoder);
        surfaceView.bind(client, decoder, this);

        Rect bounds = getWindowManager().getCurrentWindowMetrics().getBounds();
        DisplayMetrics dm = getResources().getDisplayMetrics();
        int sw = Math.max(bounds.width(), bounds.height());
        int sh = Math.min(bounds.width(), bounds.height());
        client.updateDisplayMetrics(sw, sh, dm.xdpi, dm.ydpi);
        Log.i(TAG, "Display metrics: " + sw + "x" + sh + " dpi=(" + dm.xdpi + "," + dm.ydpi + ")");

        overlayView.setStatus("Waiting for Mac Host...", "Keep USB connected and open DrawingTablet on your Mac.");
    }

    @Override
    protected void onStart() {
        super.onStart();
        applyImmersiveFullscreen();
        client.start();
    }

    @Override
    protected void onStop() {
        super.onStop();
        client.stop();
        decoder.release();
    }

    @Override
    protected void onDestroy() {
        mainHandler.removeCallbacksAndMessages(null);
        super.onDestroy();
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus) {
            applyImmersiveFullscreen();
        }
    }

    private void applyImmersiveFullscreen() {
        WindowInsetsController ctrl = getWindow().getInsetsController();
        if (ctrl != null) {
            ctrl.hide(WindowInsets.Type.statusBars() | WindowInsets.Type.navigationBars());
            ctrl.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
        }
    }

    /* StreamClient.Listener */

    @Override
    public void onConnected(int videoW, int videoH, float macW, float macH, float vpW, float vpH, int flags) {
        this.macW = macW;
        this.macH = macH;
        this.vpW = vpW;
        this.vpH = vpH;
        this.curVpX = 0f;
        this.curVpY = 0f;
        decoder.setVideoSize(videoW, videoH);
        surfaceView.setPresentedViewport(0f, 0f);
        mainHandler.post(() -> {
            overlayView.updateMinimapConfig(macW, macH, vpW, vpH);
            if ((flags & 1) == 0 && (flags & 4) == 0) {
                overlayView.setStatus("Connected — waiting for screen access", "Grant Screen Recording to DrawingTablet on your Mac.");
            }
        });
    }

    @Override
    public void onDisconnected() {
        mainHandler.post(() -> {
            mainHandler.removeCallbacks(hideTransientOverlayTask);
            overlayView.hideToast();
            overlayView.setStatus("Waiting for Mac Host...", "Reconnecting over USB...");
        });
    }

    @Override
    public void onStatusText(String text) {
        mainHandler.post(() -> {
            if (text == null || text.isEmpty()) {
                overlayView.clearStatus();
            } else {
                overlayView.setStatus("Connected", text);
            }
        });
    }

    @Override
    public void onFrameReceived(byte[] data, int length, boolean isKeyframe, float vpX, float vpY) {
        decoder.decodeFrame(data, length, isKeyframe, vpX, vpY);
    }

    /* VideoDecoder.Callback */

    @Override
    public void onFirstFrameDecoded() {
        mainHandler.post(() -> overlayView.clearStatus());
    }

    @Override
    public void onFramePresented(float vpX, float vpY) {
        this.curVpX = vpX;
        this.curVpY = vpY;
        surfaceView.setPresentedViewport(vpX, vpY);
    }

    @Override
    public void onRequestKeyframe() {
        client.sendRequestKeyframe();
    }

    @Override
    public void onDecoderError(String message) {
        mainHandler.post(() -> overlayView.setStatus("Decoder Error", message));
    }

    /* TabletSurfaceView.PanListener */

    @Override
    public void onPanStateChanged(boolean panning, float dxNorm, float dyNorm) {
        if (panning) {
            curVpX = Math.max(0f, Math.min(curVpX - dxNorm * vpW, Math.max(0f, macW - vpW)));
            curVpY = Math.max(0f, Math.min(curVpY - dyNorm * vpH, Math.max(0f, macH - vpH)));
            mainHandler.removeCallbacks(hideTransientOverlayTask);
            overlayView.showMinimapAt(curVpX, curVpY);
        } else {
            mainHandler.removeCallbacks(hideTransientOverlayTask);
            mainHandler.postDelayed(hideTransientOverlayTask, 800L);
        }
    }

    @Override
    public void onStylusActive() {
        mainHandler.removeCallbacks(hideTransientOverlayTask);
        overlayView.hideMinimap();
        overlayView.hideToast();
    }

    @Override
    public void onQuadrantSnap(int quadrant) {
        float maxX = Math.max(0f, macW - vpW);
        float maxY = Math.max(0f, macH - vpH);
        curVpX = (quadrant & 1) != 0 ? maxX : 0f;
        curVpY = (quadrant & 2) != 0 ? maxY : 0f;
        surfaceView.setPresentedViewport(curVpX, curVpY);
        mainHandler.removeCallbacks(hideTransientOverlayTask);
        overlayView.showMinimapAt(curVpX, curVpY);
        mainHandler.postDelayed(hideTransientOverlayTask, 800L);
    }

    @Override
    public void onViewLockChanged(boolean locked) {
        mainHandler.removeCallbacks(hideTransientOverlayTask);
        overlayView.showToast(locked ? "View Locked" : "View Unlocked", locked);
        mainHandler.postDelayed(hideTransientOverlayTask, 900L);
    }

    @Override
    public void onLockedPanAttempt() {
        mainHandler.removeCallbacks(hideTransientOverlayTask);
        overlayView.showToast("View Locked", true);
        mainHandler.postDelayed(hideTransientOverlayTask, 900L);
    }
}
