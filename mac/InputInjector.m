#import "InputInjector.h"
#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include "protocol/protocol.h"
#include <math.h>
#include <os/lock.h>

#define DT_TRAIL_MAX 256

@implementation DTInputInjector {
    os_unfair_lock _lock;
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
        _injectEnabled = YES;
        _clickState = 1;
        _lastPenTool = DT_TOOL_STYLUS;
    }
    return self;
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

static void postProximityEvent(BOOL entering, uint8_t toolType) {
    CGEventRef prox = CGEventCreate(NULL);
    if (!prox) return;
    CGEventSetType(prox, kCGEventTabletProximity);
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

static void postMouseTabletEvent(CGEventType type,
                                 CGPoint pt,
                                 int64_t dx,
                                 int64_t dy,
                                 int64_t clickState,
                                 float pressure,
                                 float tiltX,
                                 float tiltY,
                                 BOOL buttonDown) {
    CGEventRef ev = CGEventCreateMouseEvent(NULL, type, pt, kCGMouseButtonLeft);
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

    BOOL sendEnterProx = NO;
    BOOL sendExitProx = NO;
    BOOL wasDown = NO;
    int64_t dx = 0;
    int64_t dy = 0;
    int64_t clickState = 1;
    double now = CFAbsoluteTimeGetCurrent();

    os_unfair_lock_lock(&_lock);
    _penEventCount++;
    _hasPenPoint = YES;
    _lastPenTool = toolType;
    _lastPenPressure = pressure;

    if (_hasLastPos) {
        dx = (int64_t)llround(macX - _lastMacX);
        dy = (int64_t)llround(macY - _lastMacY);
    }
    _lastMacX = macX;
    _lastMacY = macY;
    _hasLastPos = YES;
    wasDown = _isPenDown;

    if (type == DT_INPUT_PEN_HOVER_EXIT) {
        if (_isPenDown) {
            _isPenDown = NO;
        }
        if (_isInProximity) {
            _isInProximity = NO;
            sendExitProx = YES;
        }
    } else {
        if (!_isInProximity) {
            _isInProximity = YES;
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
        }
    }
    os_unfair_lock_unlock(&_lock);

    if (!_injectEnabled || !AXIsProcessTrusted()) {
        return;
    }

    CGPoint pt = CGPointMake(macX, macY);
    if (sendEnterProx) {
        postProximityEvent(YES, toolType);
    }

    switch (type) {
        case DT_INPUT_PEN_HOVER:
            postMouseTabletEvent(wasDown ? kCGEventLeftMouseDragged : kCGEventMouseMoved,
                                 pt, dx, dy, wasDown ? clickState : 0,
                                 wasDown ? pressure : 0.0f, tiltX, tiltY, wasDown);
            break;
        case DT_INPUT_PEN_DOWN:
            /* Position cursor cleanly at pen landing spot before mouseDown */
            postMouseTabletEvent(kCGEventMouseMoved, pt, dx, dy, 0, 0.0f, tiltX, tiltY, NO);
            postMouseTabletEvent(kCGEventLeftMouseDown, pt, 0, 0, clickState,
                                 pressure > 0.0f ? pressure : 0.5f, tiltX, tiltY, YES);
            break;
        case DT_INPUT_PEN_MOVE:
            postMouseTabletEvent(wasDown ? kCGEventLeftMouseDragged : kCGEventMouseMoved,
                                 pt, dx, dy, clickState,
                                 wasDown ? pressure : 0.0f, tiltX, tiltY, wasDown);
            break;
        case DT_INPUT_PEN_UP:
            if (wasDown) {
                postMouseTabletEvent(kCGEventLeftMouseUp, pt, dx, dy, clickState, 0.0f, tiltX, tiltY, NO);
            } else {
                postMouseTabletEvent(kCGEventMouseMoved, pt, dx, dy, 0, 0.0f, tiltX, tiltY, NO);
            }
            break;
        case DT_INPUT_PEN_HOVER_EXIT:
            if (wasDown) {
                postMouseTabletEvent(kCGEventLeftMouseUp, pt, 0, 0, clickState, 0.0f, tiltX, tiltY, NO);
            }
            if (sendExitProx) {
                postProximityEvent(NO, toolType);
            }
            break;
        default:
            break;
    }
}

- (void)resetOnDisconnect {
    BOOL wasDown = NO;
    BOOL wasProx = NO;
    double x = 0.0, y = 0.0;
    uint8_t tool = DT_TOOL_STYLUS;

    os_unfair_lock_lock(&_lock);
    wasDown = _isPenDown;
    wasProx = _isInProximity;
    x = _lastMacX;
    y = _lastMacY;
    tool = _lastPenTool;
    _isPenDown = NO;
    _isInProximity = NO;
    os_unfair_lock_unlock(&_lock);

    if (!_injectEnabled || !AXIsProcessTrusted()) return;
    if (wasDown) {
        postMouseTabletEvent(kCGEventLeftMouseUp, CGPointMake(x, y), 0, 0, 1, 0.0f, 0.0f, 0.0f, NO);
    }
    if (wasProx) {
        postProximityEvent(NO, tool);
    }
}

@end
