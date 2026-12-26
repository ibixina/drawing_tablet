#import <AppKit/AppKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import "DisplayMath.h"
#import "InputInjector.h"
#import "NetworkServer.h"
#import "ScreenStreamer.h"
#include "protocol/protocol.h"
#include <os/lock.h>
#include <stdio.h>

@interface DTAppDelegate : NSObject <NSApplicationDelegate, DTNetworkServerDelegate>
@property (nonatomic, assign) BOOL testPatternMode;
@property (nonatomic, assign) BOOL statsLogMode;
@end

@implementation DTAppDelegate {
    NSStatusItem *_statusItem;
    NSWindow *_window;
    NSTextField *_connLabel;
    NSTextField *_viewportLabel;
    NSTextField *_perfLabel;
    NSTextField *_srLabel;
    NSTextField *_axLabel;
    NSButton *_srBtn;
    NSButton *_axBtn;
    NSButton *_cursorCheckbox;
    NSMenuItem *_cursorMenuItem;

    NSTimer *_uiTimer;
    DTViewportState _viewport;
    os_unfair_lock _vpLock;

    DTInputInjector *_injector;
    DTScreenStreamer *_streamer;
    DTNetworkServer *_server;

    BOOL _tabletConnected;
    uint32_t _tabletW;
    uint32_t _tabletH;
    double _tabletDpiX;
    double _tabletDpiY;
    float _tabletFps;
    float _tabletDecMs;
    uint32_t _tabletDecoded;
    uint32_t _tabletDropped;
    BOOL _lastSentCaptureActive;
    BOOL _lastSentAxTrusted;
    uint64_t _lastStatsLogMs;
}

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    _vpLock = OS_UNFAIR_LOCK_INIT;
    dt_viewport_init_mac(&_viewport, CGMainDisplayID());

    _injector = [[DTInputInjector alloc] init];
    _streamer = [[DTScreenStreamer alloc] initWithTestPattern:_testPatternMode];
    _streamer.inputInjector = _injector;

    _server = [[DTNetworkServer alloc] init];
    _server.delegate = self;

    __weak typeof(self) weakSelf = self;
    _streamer.frameHandler = ^(const uint8_t *annexB, size_t length, BOOL isKeyframe, uint32_t seq, uint64_t captureTsUs, double vpX, double vpY) {
        __strong typeof(weakSelf) selfRef = weakSelf;
        if (!selfRef || !selfRef->_server.isReady) return;
        [selfRef->_server sendVideoFrame:annexB
                                 length:length
                             isKeyframe:isKeyframe
                                    seq:seq
                            captureTsUs:captureTsUs
                                    vpX:vpX
                                    vpY:vpY];
    };

    NSError *err = nil;
    if (![_server startListeningError:&err]) {
        NSLog(@"[DT] Server start failed: %@", err);
        fprintf(stderr, "[DT] Server start failed: %s\n", err.localizedDescription.UTF8String);
    } else {
        fprintf(stderr, "[DT] Listening on 127.0.0.1:%d (video) and :%d (input) testPattern=%d\n",
                DT_VIDEO_PORT, DT_INPUT_PORT, _testPatternMode ? 1 : 0);
        fflush(stderr);
    }

    if (!_statsLogMode) {
        [self buildUI];
    } else {
        [self buildStatusItemOnly];
    }

    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.5
                                                target:self
                                              selector:@selector(onTick)
                                              userInfo:nil
                                               repeats:YES];
    [self onTick];
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    [_uiTimer invalidate];
    [_injector resetOnDisconnect];
    [_streamer stopAll];
    [_server stop];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender {
    (void)sender;
    return NO;
}

- (void)buildStatusItemOnly {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"DT";
}

- (void)buildUI {
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"DT";
    NSMenu *menu = [[NSMenu alloc] init];
    [menu addItemWithTitle:@"Show Status Window" action:@selector(showWindow:) keyEquivalent:@""].target = self;
    [menu addItemWithTitle:@"Reset View (Top-Left)" action:@selector(resetView:) keyEquivalent:@"r"].target = self;
    _cursorMenuItem = [menu addItemWithTitle:@"Show Cursor on Tablet" action:@selector(toggleShowsCursor:) keyEquivalent:@""];
    _cursorMenuItem.target = self;
    _cursorMenuItem.state = NSControlStateValueOff;
    [menu addItemWithTitle:@"Launch Tablet App" action:@selector(launchTablet:) keyEquivalent:@""].target = self;
    [menu addItem:[NSMenuItem separatorItem]];
    [menu addItemWithTitle:@"Quit DrawingTablet" action:@selector(terminate:) keyEquivalent:@"q"];
    _statusItem.menu = menu;

    NSRect frame = NSMakeRect(0, 0, 440, 322);
    _window = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskMiniaturizable)
                                            backing:NSBackingStoreBuffered
                                              defer:NO];
    _window.title = _testPatternMode ? @"Drawing Tablet Host (Test Pattern)" : @"Drawing Tablet Host";
    _window.releasedWhenClosed = NO;
    [_window center];

    NSView *cv = _window.contentView;
    _connLabel = [self makeLabel:@"Waiting for Galaxy Tab S6 Lite over USB..." frame:NSMakeRect(20, 278, 400, 22) bold:YES];
    _viewportLabel = [self makeLabel:@"1:1 Viewport: waiting for handshake" frame:NSMakeRect(20, 250, 400, 20) bold:NO];
    _perfLabel = [self makeLabel:@"FPS: -- | Enc: -- ms | Dec: -- ms" frame:NSMakeRect(20, 224, 400, 20) bold:NO];

    NSBox *sep = [[NSBox alloc] initWithFrame:NSMakeRect(20, 206, 400, 2)];
    sep.boxType = NSBoxSeparator;
    [cv addSubview:sep];

    _srLabel = [self makeLabel:@"Screen Recording: checking..." frame:NSMakeRect(20, 166, 240, 22) bold:NO];
    _srBtn = [[NSButton alloc] initWithFrame:NSMakeRect(268, 162, 152, 28)];
    _srBtn.bezelStyle = NSBezelStyleRounded;
    _srBtn.title = @"Allow Screen Rec";
    _srBtn.target = self;
    _srBtn.action = @selector(requestScreenRecording:);
    [cv addSubview:_srBtn];

    _axLabel = [self makeLabel:@"Accessibility (Pen): checking..." frame:NSMakeRect(20, 126, 240, 22) bold:NO];
    _axBtn = [[NSButton alloc] initWithFrame:NSMakeRect(268, 122, 152, 28)];
    _axBtn.bezelStyle = NSBezelStyleRounded;
    _axBtn.title = @"Allow Accessibility";
    _axBtn.target = self;
    _axBtn.action = @selector(requestAccessibility:);
    [cv addSubview:_axBtn];

    _cursorCheckbox = [NSButton checkboxWithTitle:@"Show cursor on tablet" target:self action:@selector(toggleShowsCursor:)];
    _cursorCheckbox.frame = NSMakeRect(20, 82, 260, 22);
    _cursorCheckbox.state = NSControlStateValueOff;
    [cv addSubview:_cursorCheckbox];

    NSButton *resetBtn = [[NSButton alloc] initWithFrame:NSMakeRect(20, 28, 146, 32)];
    resetBtn.bezelStyle = NSBezelStyleRounded;
    resetBtn.title = @"Reset View";
    resetBtn.target = self;
    resetBtn.action = @selector(resetView:);
    [cv addSubview:resetBtn];

    NSButton *launchBtn = [[NSButton alloc] initWithFrame:NSMakeRect(178, 28, 150, 32)];
    launchBtn.bezelStyle = NSBezelStyleRounded;
    launchBtn.title = @"Open Tablet App";
    launchBtn.target = self;
    launchBtn.action = @selector(launchTablet:);
    [cv addSubview:launchBtn];

    NSButton *quitBtn = [[NSButton alloc] initWithFrame:NSMakeRect(340, 28, 80, 32)];
    quitBtn.bezelStyle = NSBezelStyleRounded;
    quitBtn.title = @"Quit";
    quitBtn.target = NSApp;
    quitBtn.action = @selector(terminate:);
    [cv addSubview:quitBtn];

    [cv addSubview:_connLabel];
    [cv addSubview:_viewportLabel];
    [cv addSubview:_perfLabel];
    [cv addSubview:_srLabel];
    [cv addSubview:_axLabel];

    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (NSTextField *)makeLabel:(NSString *)text frame:(NSRect)frame bold:(BOOL)bold {
    NSTextField *lbl = [[NSTextField alloc] initWithFrame:frame];
    lbl.stringValue = text;
    lbl.bezeled = NO;
    lbl.drawsBackground = NO;
    lbl.editable = NO;
    lbl.selectable = NO;
    lbl.font = bold ? [NSFont boldSystemFontOfSize:14] : [NSFont systemFontOfSize:12];
    return lbl;
}

- (void)showWindow:(id)sender {
    (void)sender;
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

- (void)resetView:(id)sender {
    (void)sender;
    os_unfair_lock_lock(&_vpLock);
    dt_viewport_reset(&_viewport);
    DTViewportState snap = _viewport;
    os_unfair_lock_unlock(&_vpLock);
    [_streamer updateViewport:&snap triggerRender:YES];
}

- (void)launchTablet:(id)sender {
    (void)sender;
    [_server triggerAdbLaunchApp];
}

- (void)toggleShowsCursor:(id)sender {
    BOOL next = !_streamer.showsCursor;
    if (sender == _cursorCheckbox) {
        next = (_cursorCheckbox.state == NSControlStateValueOn);
    }
    _streamer.showsCursor = next;
    NSControlStateValue st = next ? NSControlStateValueOn : NSControlStateValueOff;
    _cursorCheckbox.state = st;
    _cursorMenuItem.state = st;
}

- (void)requestScreenRecording:(id)sender {
    (void)sender;
    BOOL granted = CGRequestScreenCaptureAccess();
    if (!granted) {
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
    [self onTick];
}

- (void)requestAccessibility:(id)sender {
    (void)sender;
    BOOL granted = [_injector requestAccessibilityPrompt];
    if (!granted) {
        NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
    [self onTick];
}

- (uint32_t)currentConfigFlags {
    uint32_t flags = 0;
    if (_streamer.isCapturing) flags |= DT_CONFIG_FLAG_CAPTURE_ACTIVE;
    if (_injector.isAccessibilityTrusted) flags |= DT_CONFIG_FLAG_AX_TRUSTED;
    if (_testPatternMode) flags |= DT_CONFIG_FLAG_TEST_PATTERN;
    return flags;
}

- (void)sendCurrentStatusIfNeeded {
    if (!_server.isReady) return;
    if (_testPatternMode || _streamer.isCapturing) {
        return;
    }
    BOOL sr = CGPreflightScreenCaptureAccess();
    BOOL ax = _injector.isAccessibilityTrusted;
    if (!sr && !ax) {
        [_server sendStatusText:@"Grant Screen Recording & Accessibility to DrawingTablet in Mac System Settings"];
    } else if (!sr) {
        [_server sendStatusText:@"Grant Screen Recording to DrawingTablet in Mac System Settings"];
    }
}

- (void)onTick {
    BOOL sr = _testPatternMode ? YES : (CGPreflightScreenCaptureAccess() ? YES : NO);
    BOOL ax = _injector.isAccessibilityTrusted;

    if (_tabletConnected && sr && !_streamer.isCapturing) {
        os_unfair_lock_lock(&_vpLock);
        DTViewportState snap = _viewport;
        os_unfair_lock_unlock(&_vpLock);
        NSError *err = nil;
        [_streamer startCaptureForDisplay:CGMainDisplayID()
                                macPixelW:snap.macPixelW
                                macPixelH:snap.macPixelH
                                    error:&err];
    }

    if (_tabletConnected && (sr != _lastSentCaptureActive || ax != _lastSentAxTrusted)) {
        _lastSentCaptureActive = sr;
        _lastSentAxTrusted = ax;
        [self sendCurrentStatusIfNeeded];
    }

    if (_window) {
        os_unfair_lock_lock(&_vpLock);
        DTViewportState snap = _viewport;
        os_unfair_lock_unlock(&_vpLock);

        if (_tabletConnected) {
            _connLabel.stringValue = [NSString stringWithFormat:@"Connected: %ux%u @ %.1f DPI (USB)", _tabletW, _tabletH, _tabletDpiX];
            _viewportLabel.stringValue = [NSString stringWithFormat:@"1:1 View: %.0fx%.0f pt at (%.0f, %.0f) / %.0fx%.0f pt",
                                          snap.vpW, snap.vpH, snap.vpX, snap.vpY, snap.macLogicalW, snap.macLogicalH];
            _perfLabel.stringValue = [NSString stringWithFormat:@"Mac %.1f fps (enc %.1f ms) | Tab %.1f fps (dec %.1f ms)",
                                      _streamer.currentFps, _streamer.avgEncodeMs, _tabletFps, _tabletDecMs];
        } else {
            _connLabel.stringValue = _server.adbReverseReady ? @"USB Ready — waiting for tablet app..." : @"Waiting for USB tablet connection...";
            _viewportLabel.stringValue = [NSString stringWithFormat:@"Mac Display: %.0fx%.0f pt (%.1fx%.1f mm)",
                                          snap.macLogicalW, snap.macLogicalH, snap.macMM_W, snap.macMM_H];
            _perfLabel.stringValue = @"FPS: -- | Enc: -- ms | Dec: -- ms";
        }

        _srLabel.stringValue = _testPatternMode ? @"Screen Recording: Test Pattern" : (sr ? @"Screen Recording: Granted" : @"Screen Recording: Needed");
        _srBtn.enabled = !sr && !_testPatternMode;
        _axLabel.stringValue = ax ? @"Accessibility (Pen): Granted" : @"Accessibility (Pen): Needed";
        _axBtn.enabled = !ax;
    }

    if (_statsLogMode) {
        uint64_t nowMs = (uint64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
        if (nowMs - _lastStatsLogMs >= 1000) {
            _lastStatsLogMs = nowMs;
            os_unfair_lock_lock(&_vpLock);
            DTViewportState snap = _viewport;
            os_unfair_lock_unlock(&_vpLock);
            fprintf(stdout,
                    "[STATS] conn=%d vp=(%.1f,%.1f) vpSize=(%.1f,%.1f) macFps=%.1f encMs=%.2f encN=%llu dropN=%llu tabFps=%.1f decMs=%.2f tabDec=%u tabDrop=%u penN=%llu panN=%llu lastPen=(%.1f,%.1f,down=%d)\n",
                    _tabletConnected ? 1 : 0,
                    snap.vpX, snap.vpY, snap.vpW, snap.vpH,
                    _streamer.currentFps, _streamer.avgEncodeMs,
                    (unsigned long long)_streamer.encodedFrames,
                    (unsigned long long)_streamer.droppedFrames,
                    _tabletFps, _tabletDecMs, _tabletDecoded, _tabletDropped,
                    (unsigned long long)_injector.penEventCount,
                    (unsigned long long)_injector.panEventCount,
                    _injector.lastMacX, _injector.lastMacY,
                    _injector.isPenDown ? 1 : 0);
            fflush(stdout);
        }
    }
}

#pragma mark - DTNetworkServerDelegate

- (void)serverDidConnectTabletWithSurfaceW:(uint32_t)surfaceW
                                  surfaceH:(uint32_t)surfaceH
                                      dpiX:(double)dpiX
                                      dpiY:(double)dpiY {
    dispatch_async(dispatch_get_main_queue(), ^{
        self->_tabletConnected = YES;
        self->_tabletW = surfaceW;
        self->_tabletH = surfaceH;
        self->_tabletDpiX = dpiX;
        self->_tabletDpiY = dpiY;

        os_unfair_lock_lock(&self->_vpLock);
        dt_viewport_init_mac(&self->_viewport, CGMainDisplayID());
        dt_viewport_configure_tablet(&self->_viewport, surfaceW, surfaceH, dpiX, dpiY);
        DTViewportState snap = self->_viewport;
        os_unfair_lock_unlock(&self->_vpLock);

        fprintf(stderr, "[DT] Tablet connected: %ux%u dpi=(%.3f,%.3f) video=%ux%u 1:1vp=(%.2fx%.2f pt of %.0fx%.0f pt)\n",
                surfaceW, surfaceH, dpiX, dpiY, snap.videoW, snap.videoH,
                snap.vpW, snap.vpH, snap.macLogicalW, snap.macLogicalH);
        fflush(stderr);

        [self->_streamer configureEncoderWidth:snap.videoW height:snap.videoH state:&snap];

        BOOL sr = self->_testPatternMode ? YES : (CGPreflightScreenCaptureAccess() ? YES : NO);
        if (sr) {
            NSError *err = nil;
            [self->_streamer startCaptureForDisplay:CGMainDisplayID()
                                          macPixelW:snap.macPixelW
                                          macPixelH:snap.macPixelH
                                              error:&err];
        }

        self->_lastSentCaptureActive = sr;
        self->_lastSentAxTrusted = self->_injector.isAccessibilityTrusted;
        [self->_server sendConfigVideoW:snap.videoW
                                 videoH:snap.videoH
                                   macW:snap.macLogicalW
                                   macH:snap.macLogicalH
                                    vpW:snap.vpW
                                    vpH:snap.vpH
                                  flags:[self currentConfigFlags]];
        [self sendCurrentStatusIfNeeded];
        [self onTick];
    });
}

- (void)serverDidDisconnectTablet {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->_injector resetOnDisconnect];
        if (!self->_server.isVideoConnected) {
            self->_tabletConnected = NO;
            [self->_streamer stopCapture];
            fprintf(stderr, "[DT] Tablet disconnected\n");
            fflush(stderr);
        }
        [self onTick];
    });
}

- (void)serverDidReceivePenType:(uint8_t)type
                       toolType:(uint8_t)toolType
                              u:(float)u
                              v:(float)v
                       pressure:(float)pressure
                          tiltX:(float)tiltX
                          tiltY:(float)tiltY
                       frameVpX:(float)frameVpX
                       frameVpY:(float)frameVpY {
    double macX = 0.0, macY = 0.0;
    os_unfair_lock_lock(&_vpLock);
    dt_map_pen_to_mac(&_viewport, u, v, frameVpX, frameVpY, &macX, &macY);
    os_unfair_lock_unlock(&_vpLock);

    [_injector handlePenEventType:type
                         toolType:toolType
                             macX:macX
                             macY:macY
                         pressure:pressure
                            tiltX:tiltX
                            tiltY:tiltY];
}

- (void)serverDidReceivePanDxNorm:(float)dxNorm dyNorm:(float)dyNorm {
    [_injector recordPanEvent];
    os_unfair_lock_lock(&_vpLock);
    dt_apply_pan_delta(&_viewport, dxNorm, dyNorm);
    DTViewportState snap = _viewport;
    os_unfair_lock_unlock(&_vpLock);
    [_streamer updateViewport:&snap triggerRender:YES];
}

- (void)serverDidReceiveSnapQuadrant:(uint8_t)quadrant {
    if (quadrant > DT_QUADRANT_BOTTOM_RIGHT) return;
    [_injector recordPanEvent];
    os_unfair_lock_lock(&_vpLock);
    dt_snap_viewport_quadrant(&_viewport, quadrant);
    DTViewportState snap = _viewport;
    os_unfair_lock_unlock(&_vpLock);
    [_streamer updateViewport:&snap triggerRender:YES];
    if (_statsLogMode) {
        fprintf(stderr, "[DT] Snap quadrant %u -> vp=(%.1f,%.1f)\n", quadrant, snap.vpX, snap.vpY);
        fflush(stderr);
    }
}

- (void)serverDidRequestKeyframe {
    [_streamer requestKeyframe];
}

- (void)serverDidReceiveMetricsFps:(float)fps
                       avgDecodeMs:(float)avgDecodeMs
                     decodedFrames:(uint32_t)decodedFrames
                     droppedFrames:(uint32_t)droppedFrames {
    _tabletFps = fps;
    _tabletDecMs = avgDecodeMs;
    _tabletDecoded = decodedFrames;
    _tabletDropped = droppedFrames;
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        BOOL testPattern = NO;
        BOOL statsLog = NO;
        for (int i = 1; i < argc; i++) {
            if (strcmp(argv[i], "--test-pattern") == 0) {
                testPattern = YES;
            } else if (strcmp(argv[i], "--stats-log") == 0) {
                statsLog = YES;
            }
        }

        NSApplication *app = [NSApplication sharedApplication];
        [app setActivationPolicy:statsLog ? NSApplicationActivationPolicyAccessory : NSApplicationActivationPolicyRegular];
        DTAppDelegate *delegate = [[DTAppDelegate alloc] init];
        delegate.testPatternMode = testPattern;
        delegate.statsLogMode = statsLog;
        app.delegate = delegate;
        [app run];
    }
    return 0;
}
