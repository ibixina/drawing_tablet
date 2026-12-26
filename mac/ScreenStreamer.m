#import "ScreenStreamer.h"
#import "InputInjector.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <IOSurface/IOSurface.h>
#include <math.h>
#include <os/lock.h>
#include <stdlib.h>
#include <string.h>

static uint64_t dt_now_us(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000ULL + (uint64_t)(ts.tv_nsec / 1000ULL);
}

typedef struct {
    double vpX;
    double vpY;
    uint64_t captureTsUs;
    uint64_t encodeStartUs;
} DTFrameMeta;

static NSString *const kCropShaderSource =
    @"#include <metal_stdlib>\n"
     "using namespace metal;\n"
     "struct CropUniforms {\n"
     "    float u0;\n"
     "    float v0;\n"
     "    float u1;\n"
     "    float v1;\n"
     "};\n"
     "struct VOut {\n"
     "    float4 pos [[position]];\n"
     "    float2 uv;\n"
     "};\n"
     "vertex VOut vs_crop(uint vid [[vertex_id]], constant CropUniforms &u [[buffer(0)]]) {\n"
     "    const float2 pos[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
     "    const float2 uv[4]  = { float2(u.u0, u.v1), float2(u.u1, u.v1), float2(u.u0, u.v0), float2(u.u1, u.v0) };\n"
     "    VOut o;\n"
     "    o.pos = float4(pos[vid], 0.0, 1.0);\n"
     "    o.uv = uv[vid];\n"
     "    return o;\n"
     "}\n"
     "fragment float4 fs_crop(VOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {\n"
     "    constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);\n"
     "    return tex.sample(s, in.uv);\n"
     "}\n";

typedef struct {
    float u0;
    float v0;
    float u1;
    float v1;
} DTCropUniforms;

@interface DTScreenStreamer () <SCStreamOutput, SCStreamDelegate>
@end

@implementation DTScreenStreamer {
    BOOL _testPatternMode;
    BOOL _isCapturing;

    dispatch_queue_t _captureQueue;
    dispatch_queue_t _encodeQueue;
    dispatch_source_t _patternTimer;

    os_unfair_lock _stateLock;
    DTViewportState _viewport;
    BOOL _hasViewport;
    BOOL _encodeBusy;
    BOOL _pendingEncode;
    BOOL _forceKeyframe;
    uint32_t _seq;
    CVPixelBufferRef _latestSource;

    uint32_t _videoW;
    uint32_t _videoH;
    VTCompressionSessionRef _vtSession;
    CVPixelBufferPoolRef _outPool;

    id<MTLDevice> _mtlDevice;
    id<MTLCommandQueue> _mtlQueue;
    id<MTLRenderPipelineState> _mtlPipeline;
    CVMetalTextureCacheRef _mtlTexCache;

    SCStream *_scStream;
    SCStreamConfiguration *_scConfig;
    BOOL _startingCapture;
    BOOL _showsCursor;
    uint32_t _capturePixelW;
    uint32_t _capturePixelH;
    uint64_t _patternFrameIdx;

    uint8_t *_annexBBuf;
    size_t _annexBCap;

    /* Stats */
    uint64_t _encodedFrames;
    uint64_t _droppedFrames;
    double _avgEncodeMs;
    uint64_t _fpsWindowFrames;
    uint64_t _fpsWindowStartUs;
    double _currentFps;
}

static void vtOutputCallback(void *outputCallbackRefCon,
                             void *sourceFrameRefCon,
                             OSStatus status,
                             VTEncodeInfoFlags infoFlags,
                             CMSampleBufferRef sampleBuffer);

- (instancetype)initWithTestPattern:(BOOL)testPattern {
    self = [super init];
    if (self) {
        _testPatternMode = testPattern;
        _showsCursor = NO;
        _stateLock = OS_UNFAIR_LOCK_INIT;
        _captureQueue = dispatch_queue_create("com.drawingtablet.capture", DISPATCH_QUEUE_SERIAL);
        _encodeQueue = dispatch_queue_create("com.drawingtablet.encode", DISPATCH_QUEUE_SERIAL);
        _annexBCap = 1024 * 1024;
        _annexBBuf = (uint8_t *)malloc(_annexBCap);
        _fpsWindowStartUs = dt_now_us();
        [self setupMetal];
    }
    return self;
}

- (void)dealloc {
    [self stopAll];
    if (_annexBBuf) {
        free(_annexBBuf);
        _annexBBuf = NULL;
    }
    if (_mtlTexCache) {
        CFRelease(_mtlTexCache);
        _mtlTexCache = NULL;
    }
}

- (BOOL)setupMetal {
    _mtlDevice = MTLCreateSystemDefaultDevice();
    if (!_mtlDevice) {
        return NO;
    }
    _mtlQueue = [_mtlDevice newCommandQueue];
    if (!_mtlQueue) return NO;

    NSError *err = nil;
    id<MTLLibrary> lib = [_mtlDevice newLibraryWithSource:kCropShaderSource options:nil error:&err];
    if (!lib || err) {
        NSLog(@"[DT] Metal shader compile failed: %@", err);
        _mtlDevice = nil;
        return NO;
    }
    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = [lib newFunctionWithName:@"vs_crop"];
    desc.fragmentFunction = [lib newFunctionWithName:@"fs_crop"];
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    _mtlPipeline = [_mtlDevice newRenderPipelineStateWithDescriptor:desc error:&err];
    if (!_mtlPipeline || err) {
        NSLog(@"[DT] Metal pipeline creation failed: %@", err);
        _mtlDevice = nil;
        return NO;
    }
    CVReturn cvr = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, _mtlDevice, nil, &_mtlTexCache);
    if (cvr != kCVReturnSuccess) {
        NSLog(@"[DT] CVMetalTextureCacheCreate failed: %d", cvr);
        _mtlDevice = nil;
        return NO;
    }
    return YES;
}

- (BOOL)testPatternMode {
    return _testPatternMode;
}

- (BOOL)isCapturing {
    os_unfair_lock_lock(&_stateLock);
    BOOL v = _isCapturing || _startingCapture;
    os_unfair_lock_unlock(&_stateLock);
    return v;
}

- (double)currentFps {
    os_unfair_lock_lock(&_stateLock);
    double v = _currentFps;
    os_unfair_lock_unlock(&_stateLock);
    return v;
}

- (double)avgEncodeMs {
    os_unfair_lock_lock(&_stateLock);
    double v = _avgEncodeMs;
    os_unfair_lock_unlock(&_stateLock);
    return v;
}

- (uint64_t)encodedFrames {
    os_unfair_lock_lock(&_stateLock);
    uint64_t v = _encodedFrames;
    os_unfair_lock_unlock(&_stateLock);
    return v;
}

- (uint64_t)droppedFrames {
    os_unfair_lock_lock(&_stateLock);
    uint64_t v = _droppedFrames;
    os_unfair_lock_unlock(&_stateLock);
    return v;
}

- (void)teardownEncoderLocked {
    if (_vtSession) {
        VTCompressionSessionCompleteFrames(_vtSession, kCMTimeInvalid);
        VTCompressionSessionInvalidate(_vtSession);
        CFRelease(_vtSession);
        _vtSession = NULL;
    }
    if (_outPool) {
        CVPixelBufferPoolRelease(_outPool);
        _outPool = NULL;
    }
    _encodeBusy = NO;
    _pendingEncode = NO;
}

- (BOOL)configureEncoderWidth:(uint32_t)videoW
                       height:(uint32_t)videoH
                        state:(const DTViewportState *)state {
    __block BOOL ok = NO;
    dispatch_sync(_encodeQueue, ^{
        [self teardownEncoderLocked];

        os_unfair_lock_lock(&_stateLock);
        if (state) {
            _viewport = *state;
            _hasViewport = YES;
        }
        _videoW = videoW;
        _videoH = videoH;
        _forceKeyframe = YES;
        os_unfair_lock_unlock(&_stateLock);

        NSDictionary *poolAttrs = @{
            (__bridge NSString *)kCVPixelBufferPoolMinimumBufferCountKey: @4
        };
        NSDictionary *pbAttrs = @{
            (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
            (__bridge NSString *)kCVPixelBufferWidthKey: @(videoW),
            (__bridge NSString *)kCVPixelBufferHeightKey: @(videoH),
            (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
            (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES,
            (__bridge NSString *)kCVPixelBufferCGImageCompatibilityKey: @NO,
            (__bridge NSString *)kCVPixelBufferCGBitmapContextCompatibilityKey: @NO
        };
        CVReturn poolRet = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                   (__bridge CFDictionaryRef)poolAttrs,
                                                   (__bridge CFDictionaryRef)pbAttrs,
                                                   &_outPool);
        if (poolRet != kCVReturnSuccess) {
            NSLog(@"[DT] CVPixelBufferPoolCreate failed: %d", poolRet);
            return;
        }

        NSDictionary *encSpec = @{
            (__bridge NSString *)kVTVideoEncoderSpecification_EnableHardwareAcceleratedVideoEncoder: @YES
        };
        OSStatus st = VTCompressionSessionCreate(kCFAllocatorDefault,
                                                 (int32_t)videoW,
                                                 (int32_t)videoH,
                                                 kCMVideoCodecType_H264,
                                                 (__bridge CFDictionaryRef)encSpec,
                                                 NULL,
                                                 kCFAllocatorDefault,
                                                 vtOutputCallback,
                                                 (__bridge void *)self,
                                                 &_vtSession);
        if (st != noErr || !_vtSession) {
            NSLog(@"[DT] VTCompressionSessionCreate failed: %d", (int)st);
            return;
        }

        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel);
        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
        int one = 1;
        CFNumberRef maxDelay = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &one);
        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_MaxFrameDelayCount, maxDelay);
        CFRelease(maxDelay);

        int fps = 60;
        CFNumberRef fpsNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &fps);
        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_ExpectedFrameRate, fpsNum);
        CFRelease(fpsNum);

        int keyInt = 180;
        CFNumberRef keyNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &keyInt);
        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_MaxKeyFrameInterval, keyNum);
        CFRelease(keyNum);

        int bitRate = 10000000;
        CFNumberRef brNum = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bitRate);
        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_AverageBitRate, brNum);
        CFRelease(brNum);

        int bytesPerSec = 1800000;
        double oneSec = 1.0;
        CFNumberRef limitBytes = CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &bytesPerSec);
        CFNumberRef limitSec = CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &oneSec);
        const void *limitArrVals[2] = { limitBytes, limitSec };
        CFArrayRef limitArr = CFArrayCreate(kCFAllocatorDefault, limitArrVals, 2, &kCFTypeArrayCallBacks);
        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_DataRateLimits, limitArr);
        CFRelease(limitArr);
        CFRelease(limitBytes);
        CFRelease(limitSec);

        VTSessionSetProperty(_vtSession, kVTCompressionPropertyKey_PrioritizeEncodingSpeedOverQuality, kCFBooleanTrue);

        st = VTCompressionSessionPrepareToEncodeFrames(_vtSession);
        if (st != noErr) {
            NSLog(@"[DT] VTCompressionSessionPrepareToEncodeFrames failed: %d", (int)st);
            [self teardownEncoderLocked];
            return;
        }
        ok = YES;
    });
    return ok;
}

- (BOOL)showsCursor {
    os_unfair_lock_lock(&_stateLock);
    BOOL v = _showsCursor;
    os_unfair_lock_unlock(&_stateLock);
    return v;
}

- (void)setShowsCursor:(BOOL)showsCursor {
    SCStream *stream = nil;
    SCStreamConfiguration *cfg = nil;
    os_unfair_lock_lock(&_stateLock);
    _showsCursor = showsCursor;
    stream = _scStream;
    cfg = _scConfig;
    if (cfg) {
        cfg.showsCursor = showsCursor;
    }
    os_unfair_lock_unlock(&_stateLock);
    if (stream && cfg) {
        [stream updateConfiguration:cfg completionHandler:^(NSError * _Nullable error) {
            if (error) {
                NSLog(@"[DT] updateConfiguration showsCursor failed: %@", error);
            }
        }];
    }
}

- (void)stopCapture {
    if (_patternTimer) {
        dispatch_source_cancel(_patternTimer);
        _patternTimer = nil;
    }
    SCStream *s = nil;
    os_unfair_lock_lock(&_stateLock);
    s = _scStream;
    _scStream = nil;
    _scConfig = nil;
    _isCapturing = NO;
    _startingCapture = NO;
    os_unfair_lock_unlock(&_stateLock);
    if (s) {
        [s stopCaptureWithCompletionHandler:^(NSError * _Nullable error) {
            (void)error;
        }];
    }
}

- (void)stopAll {
    [self stopCapture];
    dispatch_sync(_encodeQueue, ^{
        [self teardownEncoderLocked];
        os_unfair_lock_lock(&_stateLock);
        if (_latestSource) {
            CVPixelBufferRelease(_latestSource);
            _latestSource = NULL;
        }
        os_unfair_lock_unlock(&_stateLock);
    });
}

- (BOOL)startCaptureForDisplay:(CGDirectDisplayID)displayID
                    macPixelW:(uint32_t)pixelW
                    macPixelH:(uint32_t)pixelH
                        error:(NSError **)error {
    [self stopCapture];
    _capturePixelW = pixelW;
    _capturePixelH = pixelH;

    if (_testPatternMode) {
        os_unfair_lock_lock(&_stateLock);
        _isCapturing = YES;
        os_unfair_lock_unlock(&_stateLock);
        [self startPatternTimer];
        return YES;
    }

    if (!CGPreflightScreenCaptureAccess()) {
        if (error) {
            *error = [NSError errorWithDomain:@"DrawingTablet"
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: @"Screen Recording permission required"}];
        }
        return NO;
    }

    os_unfair_lock_lock(&_stateLock);
    _startingCapture = YES;
    os_unfair_lock_unlock(&_stateLock);

    __weak typeof(self) weakSelf = self;
    [SCShareableContent getShareableContentExcludingDesktopWindows:NO
                                               onScreenWindowsOnly:YES
                                                 completionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable err) {
        __strong typeof(weakSelf) selfRef = weakSelf;
        if (!selfRef) return;
        if (err || !content) {
            NSLog(@"[DT] getShareableContent failed: %@", err);
            os_unfair_lock_lock(&selfRef->_stateLock);
            selfRef->_startingCapture = NO;
            os_unfair_lock_unlock(&selfRef->_stateLock);
            return;
        }
        SCDisplay *target = nil;
        for (SCDisplay *d in content.displays) {
            if (d.displayID == displayID) {
                target = d;
                break;
            }
        }
        if (!target && content.displays.count > 0) {
            target = content.displays[0];
        }
        if (!target) {
            NSLog(@"[DT] No SCDisplay found");
            os_unfair_lock_lock(&selfRef->_stateLock);
            selfRef->_startingCapture = NO;
            os_unfair_lock_unlock(&selfRef->_stateLock);
            return;
        }

        SCContentFilter *filter = [[SCContentFilter alloc] initWithDisplay:target excludingWindows:@[]];
        SCStreamConfiguration *cfg = [[SCStreamConfiguration alloc] init];
        cfg.width = pixelW;
        cfg.height = pixelH;
        cfg.pixelFormat = kCVPixelFormatType_32BGRA;
        cfg.minimumFrameInterval = CMTimeMake(1, 60);
        os_unfair_lock_lock(&selfRef->_stateLock);
        cfg.showsCursor = selfRef->_showsCursor;
        os_unfair_lock_unlock(&selfRef->_stateLock);
        cfg.queueDepth = 3;
        cfg.colorSpaceName = kCGColorSpaceSRGB;

        NSError *addErr = nil;
        SCStream *stream = [[SCStream alloc] initWithFilter:filter configuration:cfg delegate:selfRef];
        if (![stream addStreamOutput:selfRef type:SCStreamOutputTypeScreen sampleHandlerQueue:selfRef->_captureQueue error:&addErr]) {
            NSLog(@"[DT] addStreamOutput failed: %@", addErr);
            os_unfair_lock_lock(&selfRef->_stateLock);
            selfRef->_startingCapture = NO;
            os_unfair_lock_unlock(&selfRef->_stateLock);
            return;
        }
        os_unfair_lock_lock(&selfRef->_stateLock);
        BOOL stillStarting = selfRef->_startingCapture;
        if (stillStarting) {
            selfRef->_scStream = stream;
            selfRef->_scConfig = cfg;
        }
        os_unfair_lock_unlock(&selfRef->_stateLock);
        if (!stillStarting) return;

        [stream startCaptureWithCompletionHandler:^(NSError * _Nullable startErr) {
            if (startErr) {
                NSLog(@"[DT] SCStream startCapture failed: %@", startErr);
                os_unfair_lock_lock(&selfRef->_stateLock);
                selfRef->_scStream = nil;
                selfRef->_scConfig = nil;
                selfRef->_startingCapture = NO;
                os_unfair_lock_unlock(&selfRef->_stateLock);
                return;
            }
            os_unfair_lock_lock(&selfRef->_stateLock);
            selfRef->_startingCapture = NO;
            selfRef->_isCapturing = YES;
            os_unfair_lock_unlock(&selfRef->_stateLock);
            NSLog(@"[DT] SCStream started %ux%u @60fps", pixelW, pixelH);
        }];
    }];
    return YES;
}

- (void)startPatternTimer {
    _patternTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _captureQueue);
    dispatch_source_set_timer(_patternTimer,
                              dispatch_time(DISPATCH_TIME_NOW, 0),
                              NSEC_PER_SEC / 60,
                              NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_patternTimer, ^{
        __strong typeof(weakSelf) selfRef = weakSelf;
        if (!selfRef) return;
        CVPixelBufferRef pb = [selfRef generateTestPatternPixelBuffer];
        if (!pb) return;
        os_unfair_lock_lock(&selfRef->_stateLock);
        if (selfRef->_latestSource) {
            CVPixelBufferRelease(selfRef->_latestSource);
        }
        selfRef->_latestSource = pb;
        os_unfair_lock_unlock(&selfRef->_stateLock);
        [selfRef scheduleEncode];
    });
    dispatch_resume(_patternTimer);
}

static void fillRect(uint8_t *base, size_t bpr, int w, int h, int x0, int y0, int rw, int rh, uint32_t bgra) {
    int x1 = x0 + rw;
    int y1 = y0 + rh;
    if (x0 < 0) x0 = 0;
    if (y0 < 0) y0 = 0;
    if (x1 > w) x1 = w;
    if (y1 > h) y1 = h;
    for (int y = y0; y < y1; y++) {
        uint32_t *row = (uint32_t *)(base + (size_t)y * bpr);
        for (int x = x0; x < x1; x++) {
            row[x] = bgra;
        }
    }
}

/* Minimal 5x7 ASCII bitmap font for test-pattern coordinate verification */
static const uint8_t *glyph5x7(char c) {
    static const uint8_t empty[7] = {0};
    static const uint8_t digits[10][7] = {
        {0x0E,0x11,0x13,0x15,0x19,0x11,0x0E}, // 0
        {0x04,0x0C,0x04,0x04,0x04,0x04,0x0E}, // 1
        {0x0E,0x11,0x01,0x02,0x04,0x08,0x1F}, // 2
        {0x1F,0x02,0x04,0x02,0x01,0x11,0x0E}, // 3
        {0x02,0x06,0x0A,0x12,0x1F,0x02,0x02}, // 4
        {0x1F,0x10,0x1E,0x01,0x01,0x11,0x0E}, // 5
        {0x06,0x08,0x10,0x1E,0x11,0x11,0x0E}, // 6
        {0x1F,0x01,0x02,0x04,0x08,0x08,0x08}, // 7
        {0x0E,0x11,0x11,0x0E,0x11,0x11,0x0E}, // 8
        {0x0E,0x11,0x11,0x0F,0x01,0x02,0x0C}, // 9
    };
    static const uint8_t gComma[7] = {0,0,0,0,0x04,0x04,0x08};
    static const uint8_t gLParen[7] = {0x02,0x04,0x08,0x08,0x08,0x04,0x02};
    static const uint8_t gRParen[7] = {0x08,0x04,0x02,0x02,0x02,0x04,0x08};
    static const uint8_t gColon[7] = {0,0x04,0x04,0,0x04,0x04,0};
    static const uint8_t gDash[7] = {0,0,0,0x1F,0,0,0};
    static const uint8_t gF[7] = {0x1F,0x10,0x10,0x1E,0x10,0x10,0x10};
    static const uint8_t gP[7] = {0x1E,0x11,0x11,0x1E,0x10,0x10,0x10};
    static const uint8_t gS[7] = {0x0F,0x10,0x10,0x0E,0x01,0x01,0x1E};
    static const uint8_t gX[7] = {0x11,0x11,0x0A,0x04,0x0A,0x11,0x11};
    static const uint8_t gY[7] = {0x11,0x11,0x0A,0x04,0x04,0x04,0x04};
    static const uint8_t gT[7] = {0x1F,0x04,0x04,0x04,0x04,0x04,0x04};
    static const uint8_t gE[7] = {0x1F,0x10,0x10,0x1E,0x10,0x10,0x1F};
    static const uint8_t gN[7] = {0x11,0x19,0x15,0x13,0x11,0x11,0x11};
    static const uint8_t gV[7] = {0x11,0x11,0x11,0x11,0x11,0x0A,0x04};

    if (c >= '0' && c <= '9') return digits[c - '0'];
    switch (c) {
        case ',': return gComma;
        case '(': return gLParen;
        case ')': return gRParen;
        case ':': return gColon;
        case '-': return gDash;
        case 'F': return gF;
        case 'P': return gP;
        case 'S': return gS;
        case 'X': return gX;
        case 'Y': return gY;
        case 'T': return gT;
        case 'E': return gE;
        case 'N': return gN;
        case 'V': return gV;
        default: return empty;
    }
}

static void drawText(uint8_t *base, size_t bpr, int w, int h, int x, int y, const char *str, int scale, uint32_t bgra) {
    int cx = x;
    for (const char *p = str; *p; p++) {
        const uint8_t *g = glyph5x7(*p);
        for (int row = 0; row < 7; row++) {
            for (int col = 0; col < 5; col++) {
                if (g[row] & (1 << (4 - col))) {
                    fillRect(base, bpr, w, h, cx + col * scale, y + row * scale, scale, scale, bgra);
                }
            }
        }
        cx += 6 * scale;
    }
}

- (CVPixelBufferRef)generateTestPatternPixelBuffer {
    DTViewportState vp;
    os_unfair_lock_lock(&_stateLock);
    vp = _viewport;
    os_unfair_lock_unlock(&_stateLock);

    uint32_t w = _capturePixelW > 0 ? _capturePixelW : 2940;
    uint32_t h = _capturePixelH > 0 ? _capturePixelH : 1912;

    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferMetalCompatibilityKey: @YES
    };
    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)attrs, &pb);
    if (r != kCVReturnSuccess || !pb) return NULL;

    CVPixelBufferLockBaseAddress(pb, 0);
    uint8_t *base = (uint8_t *)CVPixelBufferGetBaseAddress(pb);
    size_t bpr = CVPixelBufferGetBytesPerRow(pb);

    /* Dark slate background (#101418) in BGRA little-endian: 0xFF101418 */
    for (uint32_t y = 0; y < h; y++) {
        uint32_t *row = (uint32_t *)(base + (size_t)y * bpr);
        uint32_t bg = ((y / 200) % 2 == 0) ? 0xFF131820u : 0xFF10151Cu;
        for (uint32_t x = 0; x < w; x++) {
            row[x] = bg;
        }
    }

    double sx = (double)w / vp.macLogicalW;
    double sy = (double)h / vp.macLogicalH;

    /* 100-pt Mac logical grid */
    for (int lx = 0; lx <= (int)vp.macLogicalW; lx += 100) {
        int px = (int)llround(lx * sx);
        uint32_t col = (lx % 500 == 0) ? 0xFF4A90E2u : 0xFF283444u;
        fillRect(base, bpr, (int)w, (int)h, px, 0, (lx % 500 == 0) ? 3 : 2, (int)h, col);
    }
    for (int ly = 0; ly <= (int)vp.macLogicalH; ly += 100) {
        int py = (int)llround(ly * sy);
        uint32_t col = (ly % 500 == 0) ? 0xFF4A90E2u : 0xFF283444u;
        fillRect(base, bpr, (int)w, (int)h, 0, py, (int)w, (ly % 500 == 0) ? 3 : 2, col);
    }

    /* Outer border of Mac screen (bright teal) */
    fillRect(base, bpr, (int)w, (int)h, 0, 0, (int)w, 12, 0xFF2DD4BFu);
    fillRect(base, bpr, (int)w, (int)h, 0, (int)h - 12, (int)w, 12, 0xFF2DD4BFu);
    fillRect(base, bpr, (int)w, (int)h, 0, 0, 12, (int)h, 0xFF2DD4BFu);
    fillRect(base, bpr, (int)w, (int)h, (int)w - 12, 0, 12, (int)h, 0xFF2DD4BFu);

    /* Colored quadrant markers at 4 corners & center for clear pan verification */
    fillRect(base, bpr, (int)w, (int)h, 30, 30, 120, 120, 0xFF22C55Eu);          // Top-left green
    fillRect(base, bpr, (int)w, (int)h, (int)w - 150, 30, 120, 120, 0xFFEF4444u); // Top-right red
    fillRect(base, bpr, (int)w, (int)h, 30, (int)h - 150, 120, 120, 0xFF3B82F6u); // Bottom-left blue
    fillRect(base, bpr, (int)w, (int)h, (int)w - 150, (int)h - 150, 120, 120, 0xFFEAB308u); // Bottom-right yellow

    /* Coordinate labels at 300-pt intervals */
    char lbl[64];
    for (int ly = 200; ly < (int)vp.macLogicalH; ly += 300) {
        for (int lx = 200; lx < (int)vp.macLogicalW; lx += 400) {
            snprintf(lbl, sizeof(lbl), "(%d,%d)", lx, ly);
            int px = (int)llround(lx * sx) + 8;
            int py = (int)llround(ly * sy) + 8;
            fillRect(base, bpr, (int)w, (int)h, px - 6, py - 6, 260, 44, 0xFF0B0E14u);
            drawText(base, bpr, (int)w, (int)h, px, py, lbl, 4, 0xFFE2E8F0u);
        }
    }

    /* Animated 60fps scan bar at top-left so latency/freshness is visually obvious */
    uint64_t fidx = _patternFrameIdx++;
    int barX = (int)((fidx * 24) % (w - 120));
    fillRect(base, bpr, (int)w, (int)h, barX, 20, 120, 14, 0xFF38BDF8u);

    snprintf(lbl, sizeof(lbl), "F:%llu", (unsigned long long)fidx);
    fillRect(base, bpr, (int)w, (int)h, 180, 48, 280, 56, 0xFF0B0E14u);
    drawText(base, bpr, (int)w, (int)h, 192, 58, lbl, 5, 0xFFFDE047u);

    snprintf(lbl, sizeof(lbl), "VP:%d,%d", (int)llround(vp.vpX), (int)llround(vp.vpY));
    fillRect(base, bpr, (int)w, (int)h, 180, 114, 340, 52, 0xFF0B0E14u);
    drawText(base, bpr, (int)w, (int)h, 192, 122, lbl, 5, 0xFF2DD4BFu);

    /* Draw physical 1cm scale bar (Mac display mm -> pixels) */
    double pxPerCm = (vp.macMM_W > 1.0) ? ((double)w / vp.macMM_W) * 10.0 : 101.0;
    int cmStartX = 200;
    int cmY = 230;
    for (int i = 0; i < 5; i++) {
        int x0 = cmStartX + (int)llround(i * pxPerCm);
        int x1 = cmStartX + (int)llround((i + 1) * pxPerCm);
        fillRect(base, bpr, (int)w, (int)h, x0, cmY, x1 - x0, 16, (i % 2 == 0) ? 0xFFFFFFFFu : 0xFF64748Bu);
    }

    /* Draw S Pen trail & live crosshair if pen events arrived */
    if (_inputInjector && _inputInjector.hasPenPoint) {
        CGPoint pts[256];
        NSUInteger count = 0;
        [_inputInjector copyTrailPoints:pts maxCount:256 outCount:&count];
        for (NSUInteger i = 0; i < count; i++) {
            int tx = (int)llround(pts[i].x * sx);
            int ty = (int)llround(pts[i].y * sy);
            fillRect(base, bpr, (int)w, (int)h, tx - 5, ty - 5, 11, 11, 0xFFF43F5Eu);
        }
        int cx = (int)llround(_inputInjector.lastMacX * sx);
        int cy = (int)llround(_inputInjector.lastMacY * sy);
        uint32_t crossCol = _inputInjector.isPenDown ? 0xFF22D3EEu : 0xFFF472B6u;
        fillRect(base, bpr, (int)w, (int)h, cx - 32, cy - 2, 65, 5, crossCol);
        fillRect(base, bpr, (int)w, (int)h, cx - 2, cy - 32, 5, 65, crossCol);
        snprintf(lbl, sizeof(lbl), "PEN:%d,%d", (int)llround(_inputInjector.lastMacX), (int)llround(_inputInjector.lastMacY));
        fillRect(base, bpr, (int)w, (int)h, cx + 16, cy - 42, 300, 42, 0xFF0B0E14u);
        drawText(base, bpr, (int)w, (int)h, cx + 22, cy - 36, lbl, 4, crossCol);
    }

    CVPixelBufferUnlockBaseAddress(pb, 0);
    return pb;
}

- (void)stream:(SCStream *)stream didStopWithError:(NSError *)error {
    NSLog(@"[DT] SCStream stopped with error: %@", error);
    os_unfair_lock_lock(&_stateLock);
    _isCapturing = NO;
    _startingCapture = NO;
    os_unfair_lock_unlock(&_stateLock);
}

- (void)stream:(SCStream *)stream
didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
        ofType:(SCStreamOutputType)type {
    if (type != SCStreamOutputTypeScreen || !sampleBuffer) return;

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
    if (attachments && CFArrayGetCount(attachments) > 0) {
        CFDictionaryRef att = (CFDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        CFNumberRef statusRef = (CFNumberRef)CFDictionaryGetValue(att, (__bridge const void *)SCStreamFrameInfoStatus);
        if (statusRef) {
            int statusVal = 0;
            CFNumberGetValue(statusRef, kCFNumberIntType, &statusVal);
            if (statusVal != SCFrameStatusComplete) {
                return;
            }
        }
    }

    CVPixelBufferRef img = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!img) return;
    CVPixelBufferRetain(img);

    os_unfair_lock_lock(&_stateLock);
    if (_latestSource) {
        CVPixelBufferRelease(_latestSource);
    }
    _latestSource = img;
    os_unfair_lock_unlock(&_stateLock);

    [self scheduleEncode];
}

- (void)updateViewport:(const DTViewportState *)state triggerRender:(BOOL)trigger {
    if (!state) return;
    os_unfair_lock_lock(&_stateLock);
    _viewport = *state;
    _hasViewport = YES;
    os_unfair_lock_unlock(&_stateLock);
    if (trigger) {
        [self scheduleEncode];
    }
}

- (void)requestKeyframe {
    os_unfair_lock_lock(&_stateLock);
    _forceKeyframe = YES;
    os_unfair_lock_unlock(&_stateLock);
    [self scheduleEncode];
}

- (void)scheduleEncode {
    dispatch_async(_encodeQueue, ^{
        [self runPendingEncodeLocked];
    });
}

- (BOOL)cropSource:(CVPixelBufferRef)src
            intoDst:(CVPixelBufferRef)dst
               u0:(float)u0 v0:(float)v0 u1:(float)u1 v1:(float)v1 {
    if (_mtlDevice && _mtlPipeline && _mtlTexCache && _mtlQueue) {
        size_t srcW = CVPixelBufferGetWidth(src);
        size_t srcH = CVPixelBufferGetHeight(src);
        size_t dstW = CVPixelBufferGetWidth(dst);
        size_t dstH = CVPixelBufferGetHeight(dst);

        CVMetalTextureRef srcTexRef = NULL;
        CVMetalTextureRef dstTexRef = NULL;
        CVReturn r1 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                _mtlTexCache, src, NULL,
                                                                MTLPixelFormatBGRA8Unorm,
                                                                srcW, srcH, 0, &srcTexRef);
        CVReturn r2 = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                _mtlTexCache, dst, NULL,
                                                                MTLPixelFormatBGRA8Unorm,
                                                                dstW, dstH, 0, &dstTexRef);
        if (r1 == kCVReturnSuccess && r2 == kCVReturnSuccess && srcTexRef && dstTexRef) {
            id<MTLTexture> srcTex = CVMetalTextureGetTexture(srcTexRef);
            id<MTLTexture> dstTex = CVMetalTextureGetTexture(dstTexRef);
            id<MTLCommandBuffer> cmd = [_mtlQueue commandBuffer];
            MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
            rpd.colorAttachments[0].texture = dstTex;
            rpd.colorAttachments[0].loadAction = MTLLoadActionDontCare;
            rpd.colorAttachments[0].storeAction = MTLStoreActionStore;

            id<MTLRenderCommandEncoder> enc = [cmd renderCommandEncoderWithDescriptor:rpd];
            [enc setRenderPipelineState:_mtlPipeline];
            DTCropUniforms u = { u0, v0, u1, v1 };
            [enc setVertexBytes:&u length:sizeof(u) atIndex:0];
            [enc setFragmentTexture:srcTex atIndex:0];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [enc endEncoding];

            [cmd commit];
            [cmd waitUntilCompleted];

            CFRelease(srcTexRef);
            CFRelease(dstTexRef);
            CVMetalTextureCacheFlush(_mtlTexCache, 0);
            return cmd.status == MTLCommandBufferStatusCompleted;
        }
        if (srcTexRef) CFRelease(srcTexRef);
        if (dstTexRef) CFRelease(dstTexRef);
    }

    /* CPU fallback (used only if Metal device is unavailable, e.g., sandboxed tests) */
    CVPixelBufferLockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    CVPixelBufferLockBaseAddress(dst, 0);
    int srcW = (int)CVPixelBufferGetWidth(src);
    int srcH = (int)CVPixelBufferGetHeight(src);
    size_t srcBpr = CVPixelBufferGetBytesPerRow(src);
    const uint8_t *srcBase = (const uint8_t *)CVPixelBufferGetBaseAddress(src);

    int dstW = (int)CVPixelBufferGetWidth(dst);
    int dstH = (int)CVPixelBufferGetHeight(dst);
    size_t dstBpr = CVPixelBufferGetBytesPerRow(dst);
    uint8_t *dstBase = (uint8_t *)CVPixelBufferGetBaseAddress(dst);

    float sx0 = u0 * (float)(srcW - 1);
    float sy0 = v0 * (float)(srcH - 1);
    float sSpanX = (u1 - u0) * (float)(srcW - 1);
    float sSpanY = (v1 - v0) * (float)(srcH - 1);

    for (int y = 0; y < dstH; y++) {
        int sy = (int)lrintf(sy0 + ((float)y / (float)(dstH - 1)) * sSpanY);
        if (sy < 0) sy = 0;
        if (sy >= srcH) sy = srcH - 1;
        const uint32_t *srow = (const uint32_t *)(srcBase + (size_t)sy * srcBpr);
        uint32_t *drow = (uint32_t *)(dstBase + (size_t)y * dstBpr);
        for (int x = 0; x < dstW; x++) {
            int sx = (int)lrintf(sx0 + ((float)x / (float)(dstW - 1)) * sSpanX);
            if (sx < 0) sx = 0;
            if (sx >= srcW) sx = srcW - 1;
            drow[x] = srow[sx];
        }
    }

    CVPixelBufferUnlockBaseAddress(dst, 0);
    CVPixelBufferUnlockBaseAddress(src, kCVPixelBufferLock_ReadOnly);
    return YES;
}

- (void)runPendingEncodeLocked {
    if (!_vtSession || !_outPool) return;

    os_unfair_lock_lock(&_stateLock);
    if (_encodeBusy) {
        _pendingEncode = YES;
        _droppedFrames++;
        os_unfair_lock_unlock(&_stateLock);
        return;
    }
    if (!_latestSource || !_hasViewport) {
        os_unfair_lock_unlock(&_stateLock);
        return;
    }
    CVPixelBufferRef src = _latestSource;
    CVPixelBufferRetain(src);
    DTViewportState vp = _viewport;
    BOOL forceKey = _forceKeyframe;
    _forceKeyframe = NO;
    _encodeBusy = YES;
    _pendingEncode = NO;
    os_unfair_lock_unlock(&_stateLock);

    CVPixelBufferRef dst = NULL;
    CVReturn pr = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, _outPool, &dst);
    if (pr != kCVReturnSuccess || !dst) {
        CVPixelBufferRelease(src);
        os_unfair_lock_lock(&_stateLock);
        _encodeBusy = NO;
        os_unfair_lock_unlock(&_stateLock);
        return;
    }

    float u0 = 0.0f, v0 = 0.0f, u1 = 1.0f, v1 = 1.0f;
    dt_compute_uv_crop(&vp, vp.vpX, vp.vpY, &u0, &v0, &u1, &v1);
    uint64_t tsUs = dt_now_us();

    BOOL cropped = [self cropSource:src intoDst:dst u0:u0 v0:v0 u1:u1 v1:v1];
    CVPixelBufferRelease(src);
    if (!cropped) {
        CVPixelBufferRelease(dst);
        os_unfair_lock_lock(&_stateLock);
        _encodeBusy = NO;
        os_unfair_lock_unlock(&_stateLock);
        return;
    }

    DTFrameMeta *meta = (DTFrameMeta *)malloc(sizeof(DTFrameMeta));
    meta->vpX = vp.vpX;
    meta->vpY = vp.vpY;
    meta->captureTsUs = tsUs;
    meta->encodeStartUs = dt_now_us();

    NSDictionary *frameProps = forceKey ? @{(__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @YES} : nil;
    CMTime pts = CMTimeMake((int64_t)meta->encodeStartUs, 1000000);
    CMTime dur = CMTimeMake(1, 60);
    OSStatus st = VTCompressionSessionEncodeFrame(_vtSession, dst, pts, dur,
                                                  (__bridge CFDictionaryRef)frameProps,
                                                  meta, NULL);
    CVPixelBufferRelease(dst);
    if (st != noErr) {
        NSLog(@"[DT] VTCompressionSessionEncodeFrame failed: %d", (int)st);
        free(meta);
        os_unfair_lock_lock(&_stateLock);
        _encodeBusy = NO;
        os_unfair_lock_unlock(&_stateLock);
    }
}

- (BOOL)encodeSyntheticFrameForTestWithViewport:(const DTViewportState *)state
                                  forceKeyframe:(BOOL)forceKeyframe {
    if (!state) return NO;
    os_unfair_lock_lock(&_stateLock);
    _viewport = *state;
    _hasViewport = YES;
    _capturePixelW = state->macPixelW;
    _capturePixelH = state->macPixelH;
    if (forceKeyframe) _forceKeyframe = YES;
    os_unfair_lock_unlock(&_stateLock);

    CVPixelBufferRef pb = [self generateTestPatternPixelBuffer];
    if (!pb) return NO;

    os_unfair_lock_lock(&_stateLock);
    if (_latestSource) CVPixelBufferRelease(_latestSource);
    _latestSource = pb;
    os_unfair_lock_unlock(&_stateLock);

    dispatch_sync(_encodeQueue, ^{
        [self runPendingEncodeLocked];
        if (_vtSession) {
            VTCompressionSessionCompleteFrames(_vtSession, kCMTimeInvalid);
        }
    });
    return YES;
}

- (void)ensureAnnexBCapacity:(size_t)needed {
    if (needed <= _annexBCap) return;
    size_t newCap = _annexBCap ? _annexBCap : 65536;
    while (newCap < needed) newCap *= 2;
    uint8_t *nb = (uint8_t *)realloc(_annexBBuf, newCap);
    if (nb) {
        _annexBBuf = nb;
        _annexBCap = newCap;
    }
}

- (void)handleEncodedSampleBuffer:(CMSampleBufferRef)sampleBuffer
                           status:(OSStatus)status
                             meta:(DTFrameMeta *)meta {
    uint64_t doneUs = dt_now_us();
    BOOL scheduleNext = NO;
    double vpX = 0.0, vpY = 0.0;
    uint64_t captureTsUs = doneUs;
    double encodeMs = 0.0;

    if (meta) {
        vpX = meta->vpX;
        vpY = meta->vpY;
        captureTsUs = meta->captureTsUs;
        encodeMs = (double)(doneUs - meta->encodeStartUs) / 1000.0;
        free(meta);
    }

    if (status == noErr && sampleBuffer) {
        BOOL isKeyframe = YES;
        CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, false);
        if (atts && CFArrayGetCount(atts) > 0) {
            CFDictionaryRef d = (CFDictionaryRef)CFArrayGetValueAtIndex(atts, 0);
            if (CFDictionaryContainsKey(d, kCMSampleAttachmentKey_NotSync)) {
                isKeyframe = NO;
            }
        }

        static const uint8_t startCode[4] = { 0x00, 0x00, 0x00, 0x01 };
        size_t pos = 0;

        if (isKeyframe) {
            CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sampleBuffer);
            if (fmt) {
                size_t psCount = 0;
                int nalHdrLen = 4;
                if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, 0, NULL, NULL, &psCount, &nalHdrLen) == noErr) {
                    for (size_t i = 0; i < psCount; i++) {
                        const uint8_t *psPtr = NULL;
                        size_t psSize = 0;
                        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, i, &psPtr, &psSize, NULL, NULL) == noErr && psPtr && psSize > 0) {
                            [self ensureAnnexBCapacity:pos + 4 + psSize];
                            memcpy(_annexBBuf + pos, startCode, 4);
                            pos += 4;
                            memcpy(_annexBBuf + pos, psPtr, psSize);
                            pos += psSize;
                        }
                    }
                }
            }
        }

        CMBlockBufferRef block = CMSampleBufferGetDataBuffer(sampleBuffer);
        if (block) {
            size_t totalLen = 0;
            char *dataPtr = NULL;
            if (CMBlockBufferGetDataPointer(block, 0, NULL, &totalLen, &dataPtr) == kCMBlockBufferNoErr && dataPtr) {
                size_t offset = 0;
                while (offset + 4 <= totalLen) {
                    uint32_t nalLen = 0;
                    memcpy(&nalLen, dataPtr + offset, 4);
                    nalLen = CFSwapInt32BigToHost(nalLen);
                    offset += 4;
                    if (offset + nalLen > totalLen) break;
                    [self ensureAnnexBCapacity:pos + 4 + nalLen];
                    memcpy(_annexBBuf + pos, startCode, 4);
                    pos += 4;
                    memcpy(_annexBBuf + pos, dataPtr + offset, nalLen);
                    pos += nalLen;
                    offset += nalLen;
                }
            }
        }

        uint32_t seqOut = 0;
        os_unfair_lock_lock(&_stateLock);
        seqOut = ++_seq;
        _encodedFrames++;
        _avgEncodeMs = (_encodedFrames == 1) ? encodeMs : (_avgEncodeMs * 0.85 + encodeMs * 0.15);
        _fpsWindowFrames++;
        uint64_t elapsed = doneUs - _fpsWindowStartUs;
        if (elapsed >= 500000ULL) {
            _currentFps = (double)_fpsWindowFrames * 1000000.0 / (double)elapsed;
            _fpsWindowFrames = 0;
            _fpsWindowStartUs = doneUs;
        }
        os_unfair_lock_unlock(&_stateLock);

        if (pos > 0 && _frameHandler) {
            _frameHandler(_annexBBuf, pos, isKeyframe, seqOut, captureTsUs, vpX, vpY);
        }
    }

    os_unfair_lock_lock(&_stateLock);
    _encodeBusy = NO;
    scheduleNext = _pendingEncode;
    _pendingEncode = NO;
    os_unfair_lock_unlock(&_stateLock);

    if (scheduleNext) {
        [self scheduleEncode];
    }
}

static void vtOutputCallback(void *outputCallbackRefCon,
                             void *sourceFrameRefCon,
                             OSStatus status,
                             VTEncodeInfoFlags infoFlags,
                             CMSampleBufferRef sampleBuffer) {
    (void)infoFlags;
    DTScreenStreamer *selfRef = (__bridge DTScreenStreamer *)outputCallbackRefCon;
    DTFrameMeta *meta = (DTFrameMeta *)sourceFrameRefCon;
    if (!selfRef) {
        if (meta) free(meta);
        return;
    }
    [selfRef handleEncodedSampleBuffer:sampleBuffer status:status meta:meta];
}

@end
