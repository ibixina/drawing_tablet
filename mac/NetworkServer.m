#import "NetworkServer.h"
#include "protocol/protocol.h"
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <os/lock.h>
#include <pthread.h>
#include <sys/socket.h>
#include <unistd.h>

@implementation DTNetworkServer {
    int _videoListenFd;
    int _inputListenFd;
    int _videoClientFd;
    int _inputClientFd;

    os_unfair_lock _fdLock;
    pthread_mutex_t _sendMutex;
    volatile BOOL _running;
    volatile BOOL _handshakeComplete;
    volatile BOOL _adbReverseReady;

    NSThread *_videoThread;
    NSThread *_inputThread;
    dispatch_source_t _adbTimer;
    dispatch_queue_t _adbQueue;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _videoListenFd = -1;
        _inputListenFd = -1;
        _videoClientFd = -1;
        _inputClientFd = -1;
        _fdLock = OS_UNFAIR_LOCK_INIT;
        pthread_mutex_init(&_sendMutex, NULL);
        _adbQueue = dispatch_queue_create("com.drawingtablet.adb", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc {
    [self stop];
    pthread_mutex_destroy(&_sendMutex);
}

- (BOOL)isVideoConnected {
    os_unfair_lock_lock(&_fdLock);
    BOOL c = (_videoClientFd >= 0 && _handshakeComplete);
    os_unfair_lock_unlock(&_fdLock);
    return c;
}

- (BOOL)isInputConnected {
    os_unfair_lock_lock(&_fdLock);
    BOOL c = (_inputClientFd >= 0);
    os_unfair_lock_unlock(&_fdLock);
    return c;
}

- (BOOL)isReady {
    return self.isVideoConnected;
}

- (BOOL)adbReverseReady {
    return _adbReverseReady;
}

static int createListenSocket(uint16_t port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;

    int yes = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons(port);
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    if (listen(fd, 2) < 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void configureClientSocket(int fd, BOOL isVideo) {
    int yes = 1;
    setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &yes, sizeof(yes));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    if (isVideo) {
        int sndbuf = 131072;
        setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &sndbuf, sizeof(sndbuf));
    } else {
        int rcvbuf = 65536;
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvbuf, sizeof(rcvbuf));
    }
}

static BOOL readExact(int fd, uint8_t *buf, size_t len) {
    size_t got = 0;
    while (got < len) {
        ssize_t n = recv(fd, buf + got, len - got, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        got += (size_t)n;
    }
    return YES;
}

static BOOL writeExact(int fd, const uint8_t *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t n = send(fd, buf + sent, len - sent, 0);
        if (n <= 0) {
            if (n < 0 && errno == EINTR) continue;
            return NO;
        }
        sent += (size_t)n;
    }
    return YES;
}

- (BOOL)startListeningError:(NSError **)error {
    if (_running) return YES;

    _videoListenFd = createListenSocket(DT_VIDEO_PORT);
    _inputListenFd = createListenSocket(DT_INPUT_PORT);
    if (_videoListenFd < 0 || _inputListenFd < 0) {
        int e = errno;
        [self stop];
        if (error) {
            *error = [NSError errorWithDomain:NSPOSIXErrorDomain
                                         code:e
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Failed to bind ports %d/%d: %s", DT_VIDEO_PORT, DT_INPUT_PORT, strerror(e)]}];
        }
        return NO;
    }

    _running = YES;
    _videoThread = [[NSThread alloc] initWithTarget:self selector:@selector(videoAcceptLoop) object:nil];
    _videoThread.name = @"DT-VideoAccept";
    _videoThread.qualityOfService = NSQualityOfServiceUserInteractive;
    [_videoThread start];

    _inputThread = [[NSThread alloc] initWithTarget:self selector:@selector(inputAcceptLoop) object:nil];
    _inputThread.name = @"DT-InputLoop";
    _inputThread.qualityOfService = NSQualityOfServiceUserInteractive;
    [_inputThread start];

    [self startAdbMonitor];
    return YES;
}

- (void)stop {
    _running = NO;
    if (_adbTimer) {
        dispatch_source_cancel(_adbTimer);
        _adbTimer = nil;
    }

    os_unfair_lock_lock(&_fdLock);
    int vListen = _videoListenFd; _videoListenFd = -1;
    int iListen = _inputListenFd; _inputListenFd = -1;
    int vClient = _videoClientFd; _videoClientFd = -1;
    int iClient = _inputClientFd; _inputClientFd = -1;
    _handshakeComplete = NO;
    os_unfair_lock_unlock(&_fdLock);

    if (vClient >= 0) { shutdown(vClient, SHUT_RDWR); close(vClient); }
    if (iClient >= 0) { shutdown(iClient, SHUT_RDWR); close(iClient); }
    if (vListen >= 0) { shutdown(vListen, SHUT_RDWR); close(vListen); }
    if (iListen >= 0) { shutdown(iListen, SHUT_RDWR); close(iListen); }
}

- (NSString *)findAdbPath {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *candidates = @[
        @"/opt/homebrew/bin/adb",
        @"/usr/local/bin/adb",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Android/sdk/platform-tools/adb"]
    ];
    for (NSString *path in candidates) {
        if ([fm isExecutableFileAtPath:path]) {
            return path;
        }
    }
    return nil;
}

- (BOOL)runAdbCommand:(NSArray<NSString *> *)args {
    NSString *adbPath = [self findAdbPath];
    if (!adbPath) {
        return NO;
    }
    @try {
        NSTask *task = [[NSTask alloc] init];
        task.executableURL = [NSURL fileURLWithPath:adbPath];
        task.arguments = args;
        task.standardOutput = [NSPipe pipe];
        task.standardError = [NSPipe pipe];
        NSError *err = nil;
        if (![task launchAndReturnError:&err]) return NO;
        [task waitUntilExit];
        return task.terminationStatus == 0;
    } @catch (NSException *ex) {
        (void)ex;
        return NO;
    }
}

- (void)startAdbMonitor {
    _adbTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _adbQueue);
    dispatch_source_set_timer(_adbTimer, dispatch_time(DISPATCH_TIME_NOW, 0), 2 * NSEC_PER_SEC, 200 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(_adbTimer, ^{
        __strong typeof(weakSelf) selfRef = weakSelf;
        if (!selfRef || !selfRef->_running) return;
        if (selfRef.isVideoConnected && selfRef.isInputConnected) return;

        BOOL ok1 = [selfRef runAdbCommand:@[@"reverse",
                                            [NSString stringWithFormat:@"tcp:%d", DT_VIDEO_PORT],
                                            [NSString stringWithFormat:@"tcp:%d", DT_VIDEO_PORT]]];
        BOOL ok2 = [selfRef runAdbCommand:@[@"reverse",
                                            [NSString stringWithFormat:@"tcp:%d", DT_INPUT_PORT],
                                            [NSString stringWithFormat:@"tcp:%d", DT_INPUT_PORT]]];
        selfRef->_adbReverseReady = (ok1 && ok2);
    });
    dispatch_resume(_adbTimer);
}

- (void)triggerAdbLaunchApp {
    dispatch_async(_adbQueue, ^{
        [self runAdbCommand:@[@"reverse",
                              [NSString stringWithFormat:@"tcp:%d", DT_VIDEO_PORT],
                              [NSString stringWithFormat:@"tcp:%d", DT_VIDEO_PORT]]];
        [self runAdbCommand:@[@"reverse",
                              [NSString stringWithFormat:@"tcp:%d", DT_INPUT_PORT],
                              [NSString stringWithFormat:@"tcp:%d", DT_INPUT_PORT]]];
        [self runAdbCommand:@[@"shell", @"am", @"start", @"-n", @"com.drawingtablet.client/.MainActivity"]];
    });
}

- (void)closeVideoClientIfMatching:(int)fd notify:(BOOL)notify {
    BOOL closed = NO;
    os_unfair_lock_lock(&_fdLock);
    if (_videoClientFd == fd && fd >= 0) {
        _videoClientFd = -1;
        _handshakeComplete = NO;
        closed = YES;
    }
    os_unfair_lock_unlock(&_fdLock);
    if (closed) {
        shutdown(fd, SHUT_RDWR);
        close(fd);
        if (notify) {
            [self.delegate serverDidDisconnectTablet];
        }
    }
}

- (void)videoAcceptLoop {
    @autoreleasepool {
        while (_running) {
            struct sockaddr_in cli;
            socklen_t cliLen = sizeof(cli);
            int listenFd = _videoListenFd;
            if (listenFd < 0) break;
            int fd = accept(listenFd, (struct sockaddr *)&cli, &cliLen);
            if (fd < 0) {
                if (!_running) break;
                usleep(50000);
                continue;
            }
            configureClientSocket(fd, YES);

            uint8_t hs[DT_HANDSHAKE_SIZE];
            if (!readExact(fd, hs, DT_HANDSHAKE_SIZE) || memcmp(hs, DT_MAGIC_TABLET, 4) != 0) {
                close(fd);
                continue;
            }
            uint16_t ver = dt_read_be16(hs + 4);
            uint32_t surfW = dt_read_be32(hs + 8);
            uint32_t surfH = dt_read_be32(hs + 12);
            uint32_t dpiXm = dt_read_be32(hs + 16);
            uint32_t dpiYm = dt_read_be32(hs + 20);
            if (ver != DT_PROTOCOL_VERSION) {
                close(fd);
                continue;
            }

            os_unfair_lock_lock(&_fdLock);
            int oldFd = _videoClientFd;
            _videoClientFd = fd;
            _handshakeComplete = YES;
            os_unfair_lock_unlock(&_fdLock);
            if (oldFd >= 0) {
                shutdown(oldFd, SHUT_RDWR);
                close(oldFd);
            }

            [self.delegate serverDidConnectTabletWithSurfaceW:surfW
                                                     surfaceH:surfH
                                                         dpiX:(double)dpiXm / 1000.0
                                                         dpiY:(double)dpiYm / 1000.0];
        }
    }
}

- (void)inputAcceptLoop {
    @autoreleasepool {
        while (_running) {
            struct sockaddr_in cli;
            socklen_t cliLen = sizeof(cli);
            int listenFd = _inputListenFd;
            if (listenFd < 0) break;
            int fd = accept(listenFd, (struct sockaddr *)&cli, &cliLen);
            if (fd < 0) {
                if (!_running) break;
                usleep(50000);
                continue;
            }
            configureClientSocket(fd, NO);

            os_unfair_lock_lock(&_fdLock);
            int oldFd = _inputClientFd;
            _inputClientFd = fd;
            os_unfair_lock_unlock(&_fdLock);
            if (oldFd >= 0) {
                shutdown(oldFd, SHUT_RDWR);
                close(oldFd);
            }

            uint8_t pkt[DT_INPUT_PACKET_SIZE];
            while (_running && readExact(fd, pkt, DT_INPUT_PACKET_SIZE)) {
                uint8_t type = pkt[0];
                uint8_t toolType = pkt[2];
                if (type >= DT_INPUT_PEN_HOVER && type <= DT_INPUT_PEN_HOVER_EXIT) {
                    float u = dt_read_be_f32(pkt + 4);
                    float v = dt_read_be_f32(pkt + 8);
                    float pressure = dt_read_be_f32(pkt + 12);
                    float tiltX = dt_read_be_f32(pkt + 16);
                    float tiltY = dt_read_be_f32(pkt + 20);
                    float fVpX = dt_read_be_f32(pkt + 24);
                    float fVpY = dt_read_be_f32(pkt + 28);
                    [self.delegate serverDidReceivePenType:type
                                                  toolType:toolType
                                                         u:u
                                                         v:v
                                                  pressure:pressure
                                                     tiltX:tiltX
                                                     tiltY:tiltY
                                                  frameVpX:fVpX
                                                  frameVpY:fVpY];
                } else if (type == DT_INPUT_PAN_DELTA) {
                    float dxNorm = dt_read_be_f32(pkt + 4);
                    float dyNorm = dt_read_be_f32(pkt + 8);
                    [self.delegate serverDidReceivePanDxNorm:dxNorm dyNorm:dyNorm];
                } else if (type == DT_INPUT_SNAP_VIEWPORT) {
                    uint8_t quadrant = pkt[1];
                    [self.delegate serverDidReceiveSnapQuadrant:quadrant];
                } else if (type == DT_INPUT_REQ_KEYFRAME) {
                    [self.delegate serverDidRequestKeyframe];
                } else if (type == DT_INPUT_METRICS_REPORT) {
                    float fps = dt_read_be_f32(pkt + 4);
                    float decMs = dt_read_be_f32(pkt + 8);
                    uint32_t decoded = dt_read_be32(pkt + 12);
                    uint32_t dropped = dt_read_be32(pkt + 16);
                    [self.delegate serverDidReceiveMetricsFps:fps
                                                  avgDecodeMs:decMs
                                                decodedFrames:decoded
                                                droppedFrames:dropped];
                }
            }

            os_unfair_lock_lock(&_fdLock);
            BOOL wasCurrent = (_inputClientFd == fd);
            if (wasCurrent) {
                _inputClientFd = -1;
            }
            os_unfair_lock_unlock(&_fdLock);
            close(fd);
            if (wasCurrent) {
                [self.delegate serverDidDisconnectTablet];
            }
        }
    }
}

- (BOOL)sendConfigVideoW:(uint32_t)videoW
                  videoH:(uint32_t)videoH
                   macW:(double)macW
                   macH:(double)macH
                    vpW:(double)vpW
                    vpH:(double)vpH
                  flags:(uint32_t)flags {
    uint8_t buf[DT_CONFIG_SIZE];
    memcpy(buf, DT_MAGIC_MAC, 4);
    dt_write_be32(buf + 4, videoW);
    dt_write_be32(buf + 8, videoH);
    dt_write_be32(buf + 12, (uint32_t)llround(macW * 100.0));
    dt_write_be32(buf + 16, (uint32_t)llround(macH * 100.0));
    dt_write_be32(buf + 20, (uint32_t)llround(vpW * 100.0));
    dt_write_be32(buf + 24, (uint32_t)llround(vpH * 100.0));
    dt_write_be32(buf + 28, flags);

    pthread_mutex_lock(&_sendMutex);
    os_unfair_lock_lock(&_fdLock);
    int fd = _videoClientFd;
    os_unfair_lock_unlock(&_fdLock);
    BOOL ok = (fd >= 0) && writeExact(fd, buf, sizeof(buf));
    pthread_mutex_unlock(&_sendMutex);

    if (!ok && fd >= 0) {
        [self closeVideoClientIfMatching:fd notify:YES];
    }
    return ok;
}

- (BOOL)sendVideoFrame:(const uint8_t *)annexB
                length:(size_t)length
            isKeyframe:(BOOL)isKeyframe
                   seq:(uint32_t)seq
           captureTsUs:(uint64_t)captureTsUs
                   vpX:(double)vpX
                   vpY:(double)vpY {
    if (!annexB || length == 0) return NO;

    uint8_t hdr[DT_FRAME_HEADER_SIZE];
    hdr[0] = DT_FRAME_TYPE_VIDEO;
    hdr[1] = isKeyframe ? DT_FRAME_FLAG_KEYFRAME : 0;
    dt_write_be16(hdr + 2, 0);
    dt_write_be32(hdr + 4, seq);
    dt_write_be64(hdr + 8, captureTsUs);
    dt_write_be32(hdr + 16, (uint32_t)llround(vpX * 100.0));
    dt_write_be32(hdr + 20, (uint32_t)llround(vpY * 100.0));
    dt_write_be32(hdr + 24, (uint32_t)length);

    pthread_mutex_lock(&_sendMutex);
    os_unfair_lock_lock(&_fdLock);
    int fd = (_handshakeComplete ? _videoClientFd : -1);
    os_unfair_lock_unlock(&_fdLock);
    BOOL ok = (fd >= 0) && writeExact(fd, hdr, sizeof(hdr)) && writeExact(fd, annexB, length);
    pthread_mutex_unlock(&_sendMutex);

    if (!ok && fd >= 0) {
        [self closeVideoClientIfMatching:fd notify:YES];
    }
    return ok;
}

- (BOOL)sendStatusText:(NSString *)status {
    NSData *utf8 = [status ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
    uint8_t hdr[DT_FRAME_HEADER_SIZE];
    memset(hdr, 0, sizeof(hdr));
    hdr[0] = DT_FRAME_TYPE_STATUS;
    dt_write_be32(hdr + 24, (uint32_t)utf8.length);

    pthread_mutex_lock(&_sendMutex);
    os_unfair_lock_lock(&_fdLock);
    int fd = (_handshakeComplete ? _videoClientFd : -1);
    os_unfair_lock_unlock(&_fdLock);
    BOOL ok = (fd >= 0) && writeExact(fd, hdr, sizeof(hdr)) &&
              (utf8.length == 0 || writeExact(fd, (const uint8_t *)utf8.bytes, utf8.length));
    pthread_mutex_unlock(&_sendMutex);

    if (!ok && fd >= 0) {
        [self closeVideoClientIfMatching:fd notify:YES];
    }
    return ok;
}

@end
