#import "DisplayMath.h"
#include "protocol/protocol.h"
#include <math.h>
#include <string.h>

static double dt_clamp(double x, double lo, double hi) {
    if (x < lo) return lo;
    if (x > hi) return hi;
    return x;
}

void dt_viewport_set_mac_metrics(DTViewportState *state,
                                 double logicalW, double logicalH,
                                 uint32_t pixelW, uint32_t pixelH,
                                 double mmW, double mmH) {
    if (!state) return;
    state->macLogicalW = logicalW > 0 ? logicalW : 1470.0;
    state->macLogicalH = logicalH > 0 ? logicalH : 956.0;
    state->macPixelW = pixelW > 0 ? pixelW : (uint32_t)(state->macLogicalW * 2.0);
    state->macPixelH = pixelH > 0 ? pixelH : (uint32_t)(state->macLogicalH * 2.0);
    state->macMM_W = mmW > 10.0 ? mmW : 290.57;
    state->macMM_H = mmH > 10.0 ? mmH : 188.97;
    dt_viewport_clamp(state);
}

void dt_viewport_init_mac(DTViewportState *state, CGDirectDisplayID displayID) {
    if (!state) return;
    memset(state, 0, sizeof(*state));

    CGSize mm = CGDisplayScreenSize(displayID);
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(displayID);
    double logicalW = 1470.0;
    double logicalH = 956.0;
    uint32_t pixelW = 2940;
    uint32_t pixelH = 1912;

    if (mode) {
        logicalW = (double)CGDisplayModeGetWidth(mode);
        logicalH = (double)CGDisplayModeGetHeight(mode);
        pixelW = (uint32_t)CGDisplayModeGetPixelWidth(mode);
        pixelH = (uint32_t)CGDisplayModeGetPixelHeight(mode);
        CGDisplayModeRelease(mode);
    }

    dt_viewport_set_mac_metrics(state, logicalW, logicalH, pixelW, pixelH, mm.width, mm.height);
    state->vpW = state->macLogicalW;
    state->vpH = state->macLogicalH;
    state->vpX = 0.0;
    state->vpY = 0.0;
}

void dt_viewport_configure_tablet(DTViewportState *state,
                                  uint32_t surfaceW, uint32_t surfaceH,
                                  double dpiX, double dpiY) {
    if (!state) return;
    if (surfaceW < 64) surfaceW = 2000;
    if (surfaceH < 64) surfaceH = 1200;
    if (!isfinite(dpiX) || dpiX < 50.0 || dpiX > 1000.0) dpiX = 224.778;
    if (!isfinite(dpiY) || dpiY < 50.0 || dpiY > 1000.0) dpiY = 225.777;

    state->surfaceW = surfaceW;
    state->surfaceH = surfaceH;
    state->tabletDpiX = dpiX;
    state->tabletDpiY = dpiY;

    /* Align encoded video dimensions down to multiples of 16 for HW codecs */
    state->videoW = surfaceW & ~15u;
    state->videoH = surfaceH & ~15u;
    if (state->videoW < 64) state->videoW = 64;
    if (state->videoH < 64) state->videoH = 64;

    /* Exact 1:1 physical scale mapping between tablet display (mm) and Mac display (mm) */
    double tabMM_W = ((double)surfaceW / dpiX) * 25.4;
    double tabMM_H = ((double)surfaceH / dpiY) * 25.4;

    double vpW = state->macLogicalW * (tabMM_W / state->macMM_W);
    double vpH = state->macLogicalH * (tabMM_H / state->macMM_H);

    state->vpW = dt_clamp(vpW, 1.0, state->macLogicalW);
    state->vpH = dt_clamp(vpH, 1.0, state->macLogicalH);
    state->vpX = 0.0;
    state->vpY = 0.0;
}

void dt_viewport_clamp(DTViewportState *state) {
    if (!state) return;
    double maxX = fmax(0.0, state->macLogicalW - state->vpW);
    double maxY = fmax(0.0, state->macLogicalH - state->vpH);
    state->vpX = dt_clamp(state->vpX, 0.0, maxX);
    state->vpY = dt_clamp(state->vpY, 0.0, maxY);
}

void dt_viewport_reset(DTViewportState *state) {
    if (!state) return;
    state->vpX = 0.0;
    state->vpY = 0.0;
}

void dt_snap_viewport_quadrant(DTViewportState *state, uint8_t quadrant) {
    if (!state) return;
    double maxX = fmax(0.0, state->macLogicalW - state->vpW);
    double maxY = fmax(0.0, state->macLogicalH - state->vpH);
    switch (quadrant) {
        case DT_QUADRANT_TOP_LEFT:
            state->vpX = 0.0;
            state->vpY = 0.0;
            break;
        case DT_QUADRANT_TOP_RIGHT:
            state->vpX = maxX;
            state->vpY = 0.0;
            break;
        case DT_QUADRANT_BOTTOM_LEFT:
            state->vpX = 0.0;
            state->vpY = maxY;
            break;
        case DT_QUADRANT_BOTTOM_RIGHT:
            state->vpX = maxX;
            state->vpY = maxY;
            break;
        default:
            return;
    }
    dt_viewport_clamp(state);
}

void dt_apply_pan_delta(DTViewportState *state, double dxNorm, double dyNorm) {
    if (!state) return;
    if (!isfinite(dxNorm) || !isfinite(dyNorm)) return;
    /* Natural direct-manipulation drag: moving finger right drags canvas right (viewport shifts left) */
    state->vpX -= dxNorm * state->vpW;
    state->vpY -= dyNorm * state->vpH;
    dt_viewport_clamp(state);
}

void dt_map_pen_to_mac(const DTViewportState *state,
                       double u, double v,
                       double frameVpX, double frameVpY,
                       double *outMacX, double *outMacY) {
    if (!state || !outMacX || !outMacY) return;
    double maxX = fmax(0.0, state->macLogicalW - state->vpW);
    double maxY = fmax(0.0, state->macLogicalH - state->vpH);

    double baseX = (isfinite(frameVpX) && frameVpX >= 0.0) ? dt_clamp(frameVpX, 0.0, maxX) : state->vpX;
    double baseY = (isfinite(frameVpY) && frameVpY >= 0.0) ? dt_clamp(frameVpY, 0.0, maxY) : state->vpY;

    double cu = isfinite(u) ? dt_clamp(u, 0.0, 1.0) : 0.0;
    double cv = isfinite(v) ? dt_clamp(v, 0.0, 1.0) : 0.0;

    *outMacX = dt_clamp(baseX + cu * state->vpW, 0.0, state->macLogicalW - 0.001);
    *outMacY = dt_clamp(baseY + cv * state->vpH, 0.0, state->macLogicalH - 0.001);
}

void dt_compute_uv_crop(const DTViewportState *state,
                        double vpX, double vpY,
                        float *u0, float *v0, float *u1, float *v1) {
    if (!state || !u0 || !v0 || !u1 || !v1) return;
    double maxX = fmax(0.0, state->macLogicalW - state->vpW);
    double maxY = fmax(0.0, state->macLogicalH - state->vpH);
    double cx = dt_clamp(vpX, 0.0, maxX);
    double cy = dt_clamp(vpY, 0.0, maxY);

    *u0 = (float)(cx / state->macLogicalW);
    *v0 = (float)(cy / state->macLogicalH);
    *u1 = (float)((cx + state->vpW) / state->macLogicalW);
    *v1 = (float)((cy + state->vpH) / state->macLogicalH);
}
