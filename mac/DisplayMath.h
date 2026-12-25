#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

typedef struct {
    double macLogicalW;
    double macLogicalH;
    uint32_t macPixelW;
    uint32_t macPixelH;
    double macMM_W;
    double macMM_H;

    uint32_t surfaceW;
    uint32_t surfaceH;
    double tabletDpiX;
    double tabletDpiY;
    uint32_t videoW;
    uint32_t videoH;

    double vpW;
    double vpH;
    double vpX;
    double vpY;
} DTViewportState;

void dt_viewport_init_mac(DTViewportState *state, CGDirectDisplayID displayID);
void dt_viewport_set_mac_metrics(DTViewportState *state,
                                 double logicalW, double logicalH,
                                 uint32_t pixelW, uint32_t pixelH,
                                 double mmW, double mmH);
void dt_viewport_configure_tablet(DTViewportState *state,
                                  uint32_t surfaceW, uint32_t surfaceH,
                                  double dpiX, double dpiY);
void dt_viewport_clamp(DTViewportState *state);
void dt_viewport_reset(DTViewportState *state);
void dt_snap_viewport_quadrant(DTViewportState *state, uint8_t quadrant);
void dt_apply_pan_delta(DTViewportState *state, double dxNorm, double dyNorm);
void dt_map_pen_to_mac(const DTViewportState *state,
                       double u, double v,
                       double frameVpX, double frameVpY,
                       double *outMacX, double *outMacY);
void dt_compute_uv_crop(const DTViewportState *state,
                        double vpX, double vpY,
                        float *u0, float *v0, float *u1, float *v1);
