#import <Foundation/Foundation.h>
#include <stdint.h>

@protocol DTNetworkServerDelegate <NSObject>
- (void)serverDidConnectTabletWithSurfaceW:(uint32_t)surfaceW
                                  surfaceH:(uint32_t)surfaceH
                                      dpiX:(double)dpiX
                                      dpiY:(double)dpiY;
- (void)serverDidDisconnectTablet;
- (void)serverDidReceivePenType:(uint8_t)type
                       toolType:(uint8_t)toolType
                              u:(float)u
                              v:(float)v
                       pressure:(float)pressure
                          tiltX:(float)tiltX
                          tiltY:(float)tiltY
                       frameVpX:(float)frameVpX
                       frameVpY:(float)frameVpY;
- (void)serverDidReceivePanDxNorm:(float)dxNorm dyNorm:(float)dyNorm;
- (void)serverDidReceiveSnapQuadrant:(uint8_t)quadrant;
- (void)serverDidRequestKeyframe;
- (void)serverDidReceiveMetricsFps:(float)fps
                       avgDecodeMs:(float)avgDecodeMs
                     decodedFrames:(uint32_t)decodedFrames
                     droppedFrames:(uint32_t)droppedFrames;
@end

@interface DTNetworkServer : NSObject

@property (nonatomic, weak) id<DTNetworkServerDelegate> delegate;
@property (nonatomic, readonly) BOOL isVideoConnected;
@property (nonatomic, readonly) BOOL isInputConnected;
@property (nonatomic, readonly) BOOL isReady;
@property (nonatomic, readonly) BOOL adbReverseReady;

- (BOOL)startListeningError:(NSError **)error;
- (void)stop;

- (BOOL)sendConfigVideoW:(uint32_t)videoW
                  videoH:(uint32_t)videoH
                   macW:(double)macW
                   macH:(double)macH
                    vpW:(double)vpW
                    vpH:(double)vpH
                  flags:(uint32_t)flags;

- (BOOL)sendVideoFrame:(const uint8_t *)annexB
                length:(size_t)length
            isKeyframe:(BOOL)isKeyframe
                   seq:(uint32_t)seq
           captureTsUs:(uint64_t)captureTsUs
                   vpX:(double)vpX
                   vpY:(double)vpY;

- (BOOL)sendStatusText:(NSString *)status;
- (void)triggerAdbLaunchApp;

@end
