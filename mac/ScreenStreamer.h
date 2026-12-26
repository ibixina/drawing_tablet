#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import "DisplayMath.h"
#include <stdint.h>

@class DTInputInjector;

typedef void (^DTEncodedFrameHandler)(const uint8_t *annexB,
                                      size_t length,
                                      BOOL isKeyframe,
                                      uint32_t seq,
                                      uint64_t captureTsUs,
                                      double vpX,
                                      double vpY);

@interface DTScreenStreamer : NSObject

@property (nonatomic, copy) DTEncodedFrameHandler frameHandler;
@property (nonatomic, strong) DTInputInjector *inputInjector;
@property (nonatomic, assign) BOOL showsCursor;
@property (nonatomic, readonly) BOOL isCapturing;
@property (nonatomic, readonly) BOOL testPatternMode;
@property (nonatomic, readonly) double currentFps;
@property (nonatomic, readonly) double avgEncodeMs;
@property (nonatomic, readonly) uint64_t encodedFrames;
@property (nonatomic, readonly) uint64_t droppedFrames;

- (instancetype)initWithTestPattern:(BOOL)testPattern;

- (BOOL)configureEncoderWidth:(uint32_t)videoW
                       height:(uint32_t)videoH
                        state:(const DTViewportState *)state;

- (BOOL)startCaptureForDisplay:(CGDirectDisplayID)displayID
                    macPixelW:(uint32_t)pixelW
                    macPixelH:(uint32_t)pixelH
                        error:(NSError **)error;

- (void)stopCapture;
- (void)stopAll;

- (void)updateViewport:(const DTViewportState *)state triggerRender:(BOOL)trigger;
- (void)requestKeyframe;

/* Exposed for unit tests */
- (BOOL)encodeSyntheticFrameForTestWithViewport:(const DTViewportState *)state
                                  forceKeyframe:(BOOL)forceKeyframe;

@end
