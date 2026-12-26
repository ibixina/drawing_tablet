#import <Foundation/Foundation.h>
#import "../DisplayMath.h"
#import "../InputInjector.h"
#import "../ScreenStreamer.h"
#include "../../protocol/protocol.h"
#include <assert.h>
#include <math.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

static uint64_t now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000ULL);
}

static void assert_near(double a, double b, double tol, const char *name) {
    if (fabs(a - b) > tol) {
        fprintf(stderr, "FAIL %s: expected %.6f, got %.6f (diff %.6f > %.6f)\n",
                name, b, a, fabs(a - b), tol);
        exit(1);
    }
}

static void test_display_math(void) {
    DTViewportState st;
    dt_viewport_set_mac_metrics(&st, 1470.0, 956.0, 2940, 1912, 290.568, 188.968);
    dt_viewport_configure_tablet(&st, 2000, 1200, 224.778, 225.777);

    /* Tablet mm: 2000/224.778*25.4 = 225.9999 mm; 1200/225.777*25.4 = 135.0005 mm */
    double expectedVpW = 1470.0 * ((2000.0 / 224.778 * 25.4) / 290.568);
    double expectedVpH = 956.0 * ((1200.0 / 225.777 * 25.4) / 188.968);
    assert_near(st.vpW, expectedVpW, 0.01, "1:1 vpW");
    assert_near(st.vpH, expectedVpH, 0.01, "1:1 vpH");
    assert(st.videoW == 2000 && st.videoH == 1200);
    assert_near(st.vpX, 0.0, 0.001, "initial vpX");
    assert_near(st.vpY, 0.0, 0.001, "initial vpY");

    /* Natural pan: dragging finger left (negative dx) shifts viewport right (positive vpX) */
    dt_apply_pan_delta(&st, -0.25, -0.20);
    assert_near(st.vpX, 0.25 * st.vpW, 0.001, "pan vpX");
    assert_near(st.vpY, 0.20 * st.vpH, 0.001, "pan vpY");

    /* Clamp at bottom-right */
    dt_apply_pan_delta(&st, -10.0, -10.0);
    assert_near(st.vpX, st.macLogicalW - st.vpW, 0.001, "clamp maxX");
    assert_near(st.vpY, st.macLogicalH - st.vpH, 0.001, "clamp maxY");

    /* Clamp at top-left */
    dt_apply_pan_delta(&st, 10.0, 10.0);
    assert_near(st.vpX, 0.0, 0.001, "clamp minX");
    assert_near(st.vpY, 0.0, 0.001, "clamp minY");

    /* Quadrant snap shortcuts */
    double maxX = st.macLogicalW - st.vpW;
    double maxY = st.macLogicalH - st.vpH;
    dt_snap_viewport_quadrant(&st, DT_QUADRANT_TOP_RIGHT);
    assert_near(st.vpX, maxX, 0.001, "snap TR x");
    assert_near(st.vpY, 0.0, 0.001, "snap TR y");

    dt_snap_viewport_quadrant(&st, DT_QUADRANT_BOTTOM_RIGHT);
    assert_near(st.vpX, maxX, 0.001, "snap BR x");
    assert_near(st.vpY, maxY, 0.001, "snap BR y");

    dt_snap_viewport_quadrant(&st, DT_QUADRANT_BOTTOM_LEFT);
    assert_near(st.vpX, 0.0, 0.001, "snap BL x");
    assert_near(st.vpY, maxY, 0.001, "snap BL y");

    dt_snap_viewport_quadrant(&st, DT_QUADRANT_TOP_LEFT);
    assert_near(st.vpX, 0.0, 0.001, "snap TL x");
    assert_near(st.vpY, 0.0, 0.001, "snap TL y");

    /* Invalid quadrant is a safe no-op */
    dt_snap_viewport_quadrant(&st, 99);
    assert_near(st.vpX, 0.0, 0.001, "snap invalid x");
    assert_near(st.vpY, 0.0, 0.001, "snap invalid y");

    /* Pen mapping inverse check */
    dt_apply_pan_delta(&st, -0.1, -0.15);
    double mx = 0.0, my = 0.0;
    dt_map_pen_to_mac(&st, 0.5, 0.25, st.vpX, st.vpY, &mx, &my);
    assert_near(mx, st.vpX + 0.5 * st.vpW, 0.001, "pen macX");
    assert_near(my, st.vpY + 0.25 * st.vpH, 0.001, "pen macY");

    /* Pen uses authoritative displayed frame viewport when provided */
    dt_map_pen_to_mac(&st, 0.5, 0.5, 10.0, 20.0, &mx, &my);
    assert_near(mx, 10.0 + 0.5 * st.vpW, 0.001, "pen frameVpX");
    assert_near(my, 20.0 + 0.5 * st.vpH, 0.001, "pen frameVpY");

    /* UV crop bounds */
    float u0, v0, u1, v1;
    dt_compute_uv_crop(&st, 0.0, 0.0, &u0, &v0, &u1, &v1);
    assert_near(u0, 0.0, 1e-5, "u0");
    assert_near(v0, 0.0, 1e-5, "v0");
    assert_near(u1, st.vpW / st.macLogicalW, 1e-5, "u1");
    assert_near(v1, st.vpH / st.macLogicalH, 1e-5, "v1");

    /* Tablet larger than Mac clamps viewport to Mac logical size */
    DTViewportState big;
    dt_viewport_set_mac_metrics(&big, 1470.0, 956.0, 2940, 1912, 290.568, 188.968);
    dt_viewport_configure_tablet(&big, 3000, 2000, 200.0, 200.0);
    assert_near(big.vpW, 1470.0, 0.001, "big vpW clamped");
    assert_near(big.vpH, 956.0, 0.001, "big vpH clamped");

    printf("PASS display_math (1:1 viewport = %.2f x %.2f pt)\n", st.vpW, st.vpH);
}

static void test_input_injector_state(void) {
    DTInputInjector *inj = [[DTInputInjector alloc] init];
    inj.injectEnabled = NO; /* pure state test without requiring AX */
    inj.proximityExitDelayMs = 40;

    [inj handlePenEventType:DT_INPUT_PEN_HOVER toolType:DT_TOOL_STYLUS macX:100.0 macY:200.0 pressure:0.0f tiltX:0.1f tiltY:-0.2f];
    assert(inj.isInProximity && !inj.isPenDown);
    assert(inj.proximityEnterCount == 1 && inj.proximityExitCount == 0);
    assert_near(inj.lastMacX, 100.0, 0.001, "hover x");

    /* Android fires HOVER_EXIT right before PEN_DOWN; proximity must not drop. */
    [inj handlePenEventType:DT_INPUT_PEN_HOVER_EXIT toolType:DT_TOOL_STYLUS macX:100.0 macY:200.0 pressure:0.0f tiltX:0.0f tiltY:0.0f];
    assert(inj.isInProximity && inj.proximityExitCount == 0);

    [inj handlePenEventType:DT_INPUT_PEN_DOWN toolType:DT_TOOL_STYLUS macX:110.0 macY:220.0 pressure:0.6f tiltX:0.2f tiltY:-0.1f];
    assert(inj.isPenDown && inj.isInProximity);
    assert(inj.proximityEnterCount == 1 && inj.proximityExitCount == 0);

    /* HOVER_EXIT arriving mid-stroke must be ignored completely. */
    [inj handlePenEventType:DT_INPUT_PEN_HOVER_EXIT toolType:DT_TOOL_STYLUS macX:110.0 macY:220.0 pressure:0.0f tiltX:0.0f tiltY:0.0f];
    assert(inj.isPenDown && inj.isInProximity && inj.proximityExitCount == 0);

    [inj handlePenEventType:DT_INPUT_PEN_MOVE toolType:DT_TOOL_STYLUS macX:150.0 macY:240.0 pressure:0.8f tiltX:0.2f tiltY:-0.1f];
    assert(inj.isPenDown);

    [inj handlePenEventType:DT_INPUT_PEN_UP toolType:DT_TOOL_STYLUS macX:150.0 macY:240.0 pressure:0.0f tiltX:0.0f tiltY:0.0f];
    assert(!inj.isPenDown && inj.isInProximity);

    /* Returning to hover within the debounce window keeps proximity active. */
    [inj handlePenEventType:DT_INPUT_PEN_HOVER toolType:DT_TOOL_STYLUS macX:152.0 macY:241.0 pressure:0.0f tiltX:0.0f tiltY:0.0f];
    assert(inj.isInProximity && inj.proximityEnterCount == 1 && inj.proximityExitCount == 0);

    /* After HOVER_EXIT and waiting past debounce delay, proximity exits cleanly once. */
    [inj handlePenEventType:DT_INPUT_PEN_HOVER_EXIT toolType:DT_TOOL_STYLUS macX:152.0 macY:241.0 pressure:0.0f tiltX:0.0f tiltY:0.0f];
    assert(inj.isInProximity && inj.proximityExitCount == 0);
    usleep(90000);
    assert(!inj.isInProximity && inj.proximityExitCount == 1);

    [inj recordPanEvent];
    assert(inj.panEventCount == 1);

    printf("PASS input_injector_state\n");
}

static BOOL containsNalType(const uint8_t *buf, size_t len, uint8_t targetType) {
    for (size_t i = 0; i + 4 < len; i++) {
        if (buf[i] == 0x00 && buf[i+1] == 0x00 && buf[i+2] == 0x00 && buf[i+3] == 0x01) {
            uint8_t nalType = buf[i+4] & 0x1F;
            if (nalType == targetType) return YES;
        }
    }
    return NO;
}

static void test_encoder(void) {
    DTViewportState st;
    dt_viewport_set_mac_metrics(&st, 1470.0, 956.0, 2940, 1912, 290.568, 188.968);
    dt_viewport_configure_tablet(&st, 2000, 1200, 224.778, 225.777);

    DTScreenStreamer *streamer = [[DTScreenStreamer alloc] initWithTestPattern:YES];
    __block int frameCount = 0;
    __block BOOL sawSPS = NO, sawPPS = NO, sawIDR = NO;
    __block size_t firstBytes = 0;
    streamer.frameHandler = ^(const uint8_t *annexB, size_t length, BOOL isKeyframe, uint32_t seq, uint64_t captureTsUs, double vpX, double vpY) {
        (void)seq; (void)captureTsUs; (void)vpX; (void)vpY;
        frameCount++;
        if (firstBytes == 0) firstBytes = length;
        if (isKeyframe) {
            if (containsNalType(annexB, length, 7)) sawSPS = YES;
            if (containsNalType(annexB, length, 8)) sawPPS = YES;
            if (containsNalType(annexB, length, 5)) sawIDR = YES;
        }
    };

    BOOL ok = [streamer configureEncoderWidth:st.videoW height:st.videoH state:&st];
    if (!ok) {
        fprintf(stderr, "SKIP encoder (VTCompressionSession unavailable in current environment)\n");
        return;
    }

    uint64_t t0 = now_us();
    for (int i = 0; i < 5; i++) {
        BOOL encOk = [streamer encodeSyntheticFrameForTestWithViewport:&st forceKeyframe:(i == 0)];
        assert(encOk);
    }
    double avgMs = (double)(now_us() - t0) / 5000.0;
    [streamer stopAll];

    assert(frameCount >= 5);
    assert(sawSPS && sawPPS && sawIDR);
    printf("PASS encoder (frames=%d, first=%zu B, sps=%d pps=%d idr=%d, avg=%.2f ms/frame including synth gen)\n",
           frameCount, firstBytes, sawSPS, sawPPS, sawIDR, avgMs);
}

int main(void) {
    @autoreleasepool {
        test_display_math();
        test_input_injector_state();
        test_encoder();
    }
    return 0;
}
