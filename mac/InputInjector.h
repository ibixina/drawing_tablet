#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#include <stdint.h>

@interface DTInputInjector : NSObject

@property (nonatomic, assign) BOOL injectEnabled;
@property (nonatomic, assign) uint64_t proximityExitDelayMs;
@property (nonatomic, readonly) BOOL isPenDown;
@property (nonatomic, readonly) BOOL isInProximity;
@property (nonatomic, readonly) double lastMacX;
@property (nonatomic, readonly) double lastMacY;
@property (nonatomic, readonly) uint64_t penEventCount;
@property (nonatomic, readonly) uint64_t panEventCount;
@property (nonatomic, readonly) uint64_t proximityEnterCount;
@property (nonatomic, readonly) uint64_t proximityExitCount;
@property (nonatomic, readonly) BOOL hasPenPoint;
@property (nonatomic, readonly) uint8_t lastPenTool;
@property (nonatomic, readonly) float lastPenPressure;

- (BOOL)isAccessibilityTrusted;
- (BOOL)requestAccessibilityPrompt;

- (void)handlePenEventType:(uint8_t)type
                  toolType:(uint8_t)toolType
                      macX:(double)macX
                      macY:(double)macY
                  pressure:(float)pressure
                     tiltX:(float)tiltX
                     tiltY:(float)tiltY;

- (void)recordPanEvent;
- (void)resetOnDisconnect;
- (void)copyTrailPoints:(CGPoint *)outPoints maxCount:(NSUInteger)maxCount outCount:(NSUInteger *)outCount;

@end
