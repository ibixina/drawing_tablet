#import "InputInjector.h"
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include "protocol/protocol.h"
#include <math.h>
#include <os/lock.h>

#define DT_TRAIL_MAX 256

@implementation DTInputInjector {
    os_unfair_lock _lock;
    CGEventSourceRef _eventSource;
    dispatch_queue_t _proxQueue;
    uint64_t _proxGen;
    uint8_t _activeProxTool;
    uint64_t _proximityEnterCount;
    uint64_t _proximityExitCount;
    BOOL _isPenDown;
    BOOL _isInProximity;
    BOOL _hasLastPos;
    double _lastMacX;
    double _lastMacY;
    double _lastDownTime;
    double _lastDownX;
    double _lastDownY;
    int64_t _clickState;
    uint64_t _penEventCount;
    uint64_t _panEventCount;
    BOOL _hasPenPoint;
    uint8_t _lastPenTool;
    float _lastPenPressure;
    CGPoint _trail[DT_TRAIL_MAX];
    NSUInteger _trailHead;
    NSUInteger _trailCount;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _lock = OS_UNFAIR_LOCK_INIT;
        _eventSource = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
        _proxQueue = dispatch_queue_create("com.drawingtablet.proximity", DISPATCH_QUEUE_SERIAL);
        _proximityExitDelayMs = 500;
        _injectEnabled = YES;
        _clickState = 1;
        _lastPenTool = DT_TOOL_STYLUS;
        _activeProxTool = DT_TOOL_STYLUS;
    }
    return self;
}

- (void)dealloc {
    if (_eventSource) {
        CFRelease(_eventSource);
        _eventSource = NULL;
    }
}

- (BOOL)isAccessibilityTrusted {
    return AXIsProcessTrusted() ? YES : NO;
}

- (BOOL)requestAccessibilityPrompt {
    NSDictionary *opts = @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES};
    return AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts) ? YES : NO;
}

- (BOOL)isPenDown {
    os_unfair_lock_lock(&_lock);
    BOOL v = _isPenDown;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (BOOL)isInProximity {
    os_unfair_lock_lock(&_lock);
    BOOL v = _isInProximity;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (double)lastMacX {
    os_unfair_lock_lock(&_lock);
    double v = _lastMacX;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (double)lastMacY {
    os_unfair_lock_lock(&_lock);
    double v = _lastMacY;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (uint64_t)penEventCount {
    os_unfair_lock_lock(&_lock);
    uint64_t v = _penEventCount;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (uint64_t)panEventCount {
    os_unfair_lock_lock(&_lock);
    uint64_t v = _panEventCount;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (uint64_t)proximityEnterCount {
    os_unfair_lock_lock(&_lock);
    uint64_t v = _proximityEnterCount;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (uint64_t)proximityExitCount {
    os_unfair_lock_lock(&_lock);
    uint64_t v = _proximityExitCount;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (BOOL)hasPenPoint {
    os_unfair_lock_lock(&_lock);
    BOOL v = _hasPenPoint;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (uint8_t)lastPenTool {
    os_unfair_lock_lock(&_lock);
    uint8_t v = _lastPenTool;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (float)lastPenPressure {
    os_unfair_lock_lock(&_lock);
    float v = _lastPenPressure;
    os_unfair_lock_unlock(&_lock);
    return v;
}

- (void)recordPanEvent {
    os_unfair_lock_lock(&_lock);
    _panEventCount++;
    os_unfair_lock_unlock(&_lock);
}

- (void)copyTrailPoints:(CGPoint *)outPoints maxCount:(NSUInteger)maxCount outCount:(NSUInteger *)outCount {
    if (!outPoints || !outCount) return;
    os_unfair_lock_lock(&_lock);
    NSUInteger n = _trailCount < maxCount ? _trailCount : maxCount;
    NSUInteger start = (_trailHead + DT_TRAIL_MAX - n) % DT_TRAIL_MAX;
    for (NSUInteger i = 0; i < n; i++) {
        outPoints[i] = _trail[(start + i) % DT_TRAIL_MAX];
    }
    *outCount = n;
    os_unfair_lock_unlock(&_lock);
}

static void postProximityEvent(CGEventSourceRef src, BOOL entering, uint8_t toolType, CGPoint pt) {
    CGEventRef prox = CGEventCreate(src);
    if (!prox) return;
    CGEventSetType(prox, kCGEventTabletProximity);
    CGEventSetLocation(prox, pt);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventEnterProximity, entering ? 1 : 0);
    /* 1 = Pen, 3 = Eraser (USB HID / Cocoa tablet pointer types) */
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventPointerType, (toolType == DT_TOOL_ERASER) ? 3 : 1);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventDeviceID, 1);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventVendorID, 1);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventVendorUniqueID, 1001);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventPointerID, 1);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventSystemTabletID, 1);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventTabletID, 1);
    CGEventSetIntegerValueField(prox, kCGTabletProximityEventCapabilityMask, 0x0FFF);
    CGEventPost(kCGHIDEventTap, prox);
    CFRelease(prox);
}

static void postMouseTabletEvent(CGEventSourceRef src,
                                 CGEventType type,
                                 CGPoint pt,
                                 int64_t dx,
                                 int64_t dy,
                                 int64_t clickState,
                                 float pressure,
                                 float tiltX,
                                 float tiltY,
                                 BOOL buttonDown) {
    CGEventRef ev = CGEventCreateMouseEvent(src, type, pt, kCGMouseButtonLeft);
    if (!ev) return;

    CGEventSetIntegerValueField(ev, kCGMouseEventDeltaX, dx);
    CGEventSetIntegerValueField(ev, kCGMouseEventDeltaY, dy);
    CGEventSetIntegerValueField(ev, kCGMouseEventClickState, clickState);
    CGEventSetIntegerValueField(ev, kCGMouseEventSubtype, kCGEventMouseSubtypeTabletPoint);

    CGEventSetDoubleValueField(ev, kCGTabletEventPointPressure, (double)pressure);
    CGEventSetDoubleValueField(ev, kCGTabletEventTiltX, (double)tiltX);
    CGEventSetDoubleValueField(ev, kCGTabletEventTiltY, (double)tiltY);
    CGEventSetIntegerValueField(ev, kCGTabletEventDeviceID, 1);
    CGEventSetIntegerValueField(ev, kCGTabletEventPointButtons, buttonDown ? 1 : 0);
    CGEventSetIntegerValueField(ev, kCGTabletEventPointX, (int64_t)llround(pt.x));
    CGEventSetIntegerValueField(ev, kCGTabletEventPointY, (int64_t)llround(pt.y));

    CGEventPost(kCGHIDEventTap, ev);
    CFRelease(ev);
}

- (void)scheduleDebouncedProximityExitWithGen:(uint64_t)gen {
    uint64_t delayMs = _proximityExitDelayMs;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delayMs * NSEC_PER_MSEC)), _proxQueue, ^{
        __strong typeof(weakSelf) selfRef = weakSelf;
        if (!selfRef) return;

        double x = 0.0, y = 0.0;
        uint8_t tool = DT_TOOL_STYLUS;
        BOOL shouldPost = NO;

        os_unfair_lock_lock(&selfRef->_lock);
        if (selfRef->_proxGen == gen && !selfRef->_isPenDown && selfRef->_isInProximity) {
            selfRef->_isInProximity = NO;
            selfRef->_proximityExitCount++;
            x = selfRef->_lastMacX;
            y = selfRef->_lastMacY;
            tool = selfRef->_activeProxTool;
            shouldPost = YES;
        }
        os_unfair_lock_unlock(&selfRef->_lock);

        if (shouldPost && selfRef->_injectEnabled && AXIsProcessTrusted()) {
            postProximityEvent(selfRef->_eventSource, NO, tool, CGPointMake(x, y));
        }
    });
}

- (void)handlePenEventType:(uint8_t)type
                  toolType:(uint8_t)toolType
                      macX:(double)macX
                      macY:(double)macY
                  pressure:(float)pressure
                     tiltX:(float)tiltX
                     tiltY:(float)tiltY {
    if (!isfinite(macX) || !isfinite(macY)) return;
    if (!isfinite(pressure)) pressure = 0.0f;
    if (pressure < 0.0f) pressure = 0.0f;
    if (pressure > 1.0f) pressure = 1.0f;
    if (!isfinite(tiltX)) tiltX = 0.0f;
    if (!isfinite(tiltY)) tiltY = 0.0f;
    if (tiltX < -1.0f) tiltX = -1.0f;
    if (tiltX > 1.0f) tiltX = 1.0f;
    if (tiltY < -1.0f) tiltY = -1.0f;
    if (tiltY > 1.0f) tiltY = 1.0f;

    if (type == DT_INPUT_PEN_HOVER_EXIT) {
        BOOL scheduleExit = NO;
        uint64_t exitGen = 0;
        os_unfair_lock_lock(&_lock);
        _penEventCount++;
        if (_isPenDown) {
            os_unfair_lock_unlock(&_lock);
            return;
        }
        if (_isInProximity) {
            exitGen = ++_proxGen;
            scheduleExit = YES;
        }
        os_unfair_lock_unlock(&_lock);
        if (scheduleExit) {
            [self scheduleDebouncedProximityExitWithGen:exitGen];
        }
        return;
    }

    BOOL sendEnterProx = NO;
    BOOL sendSwitchToolOut = NO;
    uint8_t oldTool = DT_TOOL_STYLUS;
    BOOL shouldScheduleExit = NO;
    uint64_t upProxGen = 0;
    BOOL wasDown = NO;
    BOOL hadLastPos = NO;
    double prevX = 0.0;
    double prevY = 0.0;
    int64_t dx = 0;
    int64_t dy = 0;
    int64_t clickState = 1;
    double now = CFAbsoluteTimeGetCurrent();

    os_unfair_lock_lock(&_lock);
    _penEventCount++;
    _hasPenPoint = YES;
    _lastPenTool = toolType;
    _lastPenPressure = pressure;

    hadLastPos = _hasLastPos;
    prevX = _lastMacX;
    prevY = _lastMacY;
    if (_hasLastPos) {
        dx = (int64_t)llround(macX - _lastMacX);
        dy = (int64_t)llround(macY - _lastMacY);
    }
    _lastMacX = macX;
    _lastMacY = macY;
    _hasLastPos = YES;
    wasDown = _isPenDown;

    _proxGen++;
    if (!_isInProximity) {
        _isInProximity = YES;
        _activeProxTool = toolType;
        _proximityEnterCount++;
        sendEnterProx = YES;
    } else if (toolType != _activeProxTool) {
        sendSwitchToolOut = YES;
        oldTool = _activeProxTool;
        _activeProxTool = toolType;
        _proximityExitCount++;
        _proximityEnterCount++;
        sendEnterProx = YES;
    }

    if (type == DT_INPUT_PEN_DOWN) {
        double dcInterval = 0.5;
        if ([NSEvent respondsToSelector:@selector(doubleClickInterval)]) {
            dcInterval = [NSEvent doubleClickInterval];
        }
        double dist = hypot(macX - _lastDownX, macY - _lastDownY);
        if ((now - _lastDownTime) <= dcInterval && dist <= 8.0) {
            _clickState = (_clickState < 3) ? (_clickState + 1) : 1;
        } else {
            _clickState = 1;
        }
        _lastDownTime = now;
        _lastDownX = macX;
        _lastDownY = macY;
        _isPenDown = YES;
        clickState = _clickState;
        _trail[_trailHead] = CGPointMake(macX, macY);
        _trailHead = (_trailHead + 1) % DT_TRAIL_MAX;
        if (_trailCount < DT_TRAIL_MAX) _trailCount++;
    } else if (type == DT_INPUT_PEN_MOVE && _isPenDown) {
        clickState = _clickState;
        _trail[_trailHead] = CGPointMake(macX, macY);
        _trailHead = (_trailHead + 1) % DT_TRAIL_MAX;
        if (_trailCount < DT_TRAIL_MAX) _trailCount++;
    } else if (type == DT_INPUT_PEN_UP) {
        clickState = _clickState;
        _isPenDown = NO;
        upProxGen = ++_proxGen;
        shouldScheduleExit = YES;
    }
    os_unfair_lock_unlock(&_lock);

    CGPoint pt = CGPointMake(macX, macY);
    if (_injectEnabled && AXIsProcessTrusted()) {
        if (sendSwitchToolOut) {
            postProximityEvent(_eventSource, NO, oldTool, pt);
        }
        if (sendEnterProx) {
            postProximityEvent(_eventSource, YES, toolType, pt);
        }

        switch (type) {
            case DT_INPUT_PEN_HOVER:
                postMouseTabletEvent(_eventSource,
                                     wasDown ? kCGEventLeftMouseDragged : kCGEventMouseMoved,
                                     pt, dx, dy, wasDown ? clickState : 0,
                                     wasDown ? pressure : 0.0f, tiltX, tiltY, wasDown);
                break;
            case DT_INPUT_PEN_DOWN:
                if (!hadLastPos || hypot(macX - prevX, macY - prevY) > 2.0) {
                    postMouseTabletEvent(_eventSource, kCGEventMouseMoved, pt, dx, dy, 0, 0.0f, tiltX, tiltY, NO);
                }
                postMouseTabletEvent(_eventSource, kCGEventLeftMouseDown, pt, 0, 0, clickState,
                                     pressure > 0.0f ? pressure : 0.5f, tiltX, tiltY, YES);
                break;
            case DT_INPUT_PEN_MOVE:
                postMouseTabletEvent(_eventSource,
                                     wasDown ? kCGEventLeftMouseDragged : kCGEventMouseMoved,
                                     pt, dx, dy, clickState,
                                     wasDown ? pressure : 0.0f, tiltX, tiltY, wasDown);
                break;
            case DT_INPUT_PEN_UP:
                if (wasDown) {
                    postMouseTabletEvent(_eventSource, kCGEventLeftMouseUp, pt, dx, dy, clickState, 0.0f, tiltX, tiltY, NO);
                } else {
                    postMouseTabletEvent(_eventSource, kCGEventMouseMoved, pt, dx, dy, 0, 0.0f, tiltX, tiltY, NO);
                }
                break;
            default:
                break;
        }
    }

    if (shouldScheduleExit) {
        [self scheduleDebouncedProximityExitWithGen:upProxGen];
    }
}

- (void)resetOnDisconnect {
    BOOL wasDown = NO;
    BOOL wasProx = NO;
    double x = 0.0, y = 0.0;
    uint8_t tool = DT_TOOL_STYLUS;

    os_unfair_lock_lock(&_lock);
    _proxGen++;
    wasDown = _isPenDown;
    wasProx = _isInProximity;
    x = _lastMacX;
    y = _lastMacY;
    tool = _activeProxTool;
    if (wasProx) {
        _proximityExitCount++;
    }
    _isPenDown = NO;
    _isInProximity = NO;
    os_unfair_lock_unlock(&_lock);

    if (!_injectEnabled || !AXIsProcessTrusted()) return;
    CGPoint pt = CGPointMake(x, y);
    if (wasDown) {
        postMouseTabletEvent(_eventSource, kCGEventLeftMouseUp, pt, 0, 0, 1, 0.0f, 0.0f, 0.0f, NO);
    }
    if (wasProx) {
        postProximityEvent(_eventSource, NO, tool, pt);
    }
}

@end
