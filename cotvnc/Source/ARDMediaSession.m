//
//  ARDMediaSession.m
//  Chicken Fork
//
//  Coordinates Apple High Performance UDP SRTP/SRTCP video + audio streams.
//

#import "ARDMediaSession.h"
#import "ARDAudioDecoder.h"
#import "ARDSRTPContext.h"
#import "ARDVideoDecoder.h"
#import "ARDVideoDepacketizer.h"
#import "debug.h"
#import <Security/SecRandom.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <netinet/in.h>
#import <sys/socket.h>
#import <unistd.h>

static const uint64_t kARDStartupWatchdogSeconds = 5;
static const double kARDMinRecoveryIntervalSec = 1.0;
static const uint16_t kARDDefaultRCTLKbps = 60000;
static const uint16_t kARDLowPowerMaxBitrateKbps = 6000;
static const uint16_t kARDBackgroundMaxBitrateKbps = 2000;
static const double kARDLowPowerFrameIntervalSec = 1.0 / 15.0;
static const double kARDLowPowerBoostFrameIntervalSec = 1.0 / 30.0;

static uint32_t ARDRandomSSRC(void)
{
    uint32_t val = 0;
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(val), &val) != errSecSuccess || val == 0) {
        val = arc4random() | 1u;
    }
    return val;
}

static int ARDCreateConnectedUDPSocket(int tcpFD, uint16_t port)
{
    struct sockaddr_storage peerAddr;
    socklen_t peerLen = sizeof(peerAddr);
    if (getpeername(tcpFD, (struct sockaddr *)&peerAddr, &peerLen) != 0) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDMediaSession: getpeername failed (errno %d)", errno);
        return -1;
    }

    int family = peerAddr.ss_family;
    if (family != AF_INET && family != AF_INET6) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDMediaSession: Unsupported address family %d", family);
        return -1;
    }

    int fd = socket(family, SOCK_DGRAM, IPPROTO_UDP);
    if (fd < 0) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDMediaSession: socket() failed (errno %d)", errno);
        return -1;
    }

    int one = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, sizeof(one));
    setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &one, sizeof(one));

    // Larger receive buffer for 4K keyframes (500-730 KB bursts)
    int rcvBuf = 2 * 1024 * 1024;
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &rcvBuf, sizeof(rcvBuf));

    int flags = fcntl(fd, F_GETFL, 0);
    if (flags >= 0) {
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
    }

    // Bind local port matching the Mac's announced port (5900 audio / 5901 video)
    struct sockaddr_storage bindAddr;
    memset(&bindAddr, 0, sizeof(bindAddr));
    socklen_t bindLen = 0;
    if (family == AF_INET) {
        struct sockaddr_in *sin = (struct sockaddr_in *)&bindAddr;
        sin->sin_len = sizeof(struct sockaddr_in);
        sin->sin_family = AF_INET;
        sin->sin_port = htons(port);
        sin->sin_addr.s_addr = INADDR_ANY;
        bindLen = sizeof(struct sockaddr_in);
        ((struct sockaddr_in *)&peerAddr)->sin_port = htons(port);
    } else {
        struct sockaddr_in6 *sin6 = (struct sockaddr_in6 *)&bindAddr;
        sin6->sin6_len = sizeof(struct sockaddr_in6);
        sin6->sin6_family = AF_INET6;
        sin6->sin6_port = htons(port);
        sin6->sin6_addr = in6addr_any;
        bindLen = sizeof(struct sockaddr_in6);
        ((struct sockaddr_in6 *)&peerAddr)->sin6_port = htons(port);
    }

    if (bind(fd, (struct sockaddr *)&bindAddr, bindLen) != 0) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDMediaSession: bind(UDP %u) failed (errno %d: %s)", (unsigned)port, errno, strerror(errno));
        close(fd);
        return -1;
    }

    if (connect(fd, (struct sockaddr *)&peerAddr, peerLen) != 0) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDMediaSession: connect(UDP %u) failed (errno %d: %s)", (unsigned)port, errno, strerror(errno));
        close(fd);
        return -1;
    }

    return fd;
}

static BOOL ARDIsRTCPPacket(const uint8_t *b, NSUInteger len)
{
    if (len < 8 || (b[0] >> 6) != 2) return NO;
    return (b[1] >= 192 && b[1] <= 223);
}

static NSData *ARDRTCPReceiverReport(uint32_t viewerSSRC, uint32_t mediaSSRC,
                                     uint8_t fracLost, uint32_t cumLost,
                                     uint32_t extHighestSeq, uint32_t lastSR,
                                     uint32_t delaySinceSR, BOOL appendSDES)
{
    NSMutableData *d = [NSMutableData dataWithCapacity:appendSDES ? 44 : 32];
    uint8_t hdr[8];
    hdr[0] = 0x81; // V=2, RC=1
    hdr[1] = 201;  // RR
    hdr[2] = 0; hdr[3] = 7; // length = 7 words (32 bytes)
    uint32_t sBE = CFSwapInt32HostToBig(viewerSSRC);
    memcpy(hdr + 4, &sBE, 4);
    [d appendBytes:hdr length:8];

    uint32_t words[6];
    words[0] = CFSwapInt32HostToBig(mediaSSRC);
    words[1] = CFSwapInt32HostToBig(((uint32_t)fracLost << 24) | (cumLost & 0x00FFFFFFu));
    words[2] = CFSwapInt32HostToBig(extHighestSeq);
    words[3] = 0; // jitter
    words[4] = CFSwapInt32HostToBig(lastSR);
    words[5] = CFSwapInt32HostToBig(delaySinceSR);
    [d appendBytes:words length:sizeof(words)];

    if (appendSDES) {
        uint8_t sdes[12];
        sdes[0] = 0x81; // V=2, SC=1
        sdes[1] = 202;  // SDES
        sdes[2] = 0; sdes[3] = 2; // 2 words = 12 bytes
        memcpy(sdes + 4, &sBE, 4);
        sdes[8] = 1; sdes[9] = 0; sdes[10] = 0; sdes[11] = 0; // CNAME len 0 + end
        [d appendBytes:sdes length:12];
    }
    return d;
}

static NSData *ARDRTCPPictureAck(uint32_t viewerSSRC, uint32_t rtpTimestamp)
{
    uint32_t words[4];
    words[0] = CFSwapInt32HostToBig((0x80u << 24) | (204u << 16) | 3u);
    words[1] = CFSwapInt32HostToBig(viewerSSRC);
    words[2] = CFSwapInt32HostToBig(5u);
    words[3] = CFSwapInt32HostToBig(rtpTimestamp);
    return [NSData dataWithBytes:words length:sizeof(words)];
}

static NSData *ARDRTCPPLI(uint32_t viewerSSRC, uint32_t mediaSSRC)
{
    uint32_t words[3];
    words[0] = CFSwapInt32HostToBig((0x81u << 24) | (206u << 16) | 2u);
    words[1] = CFSwapInt32HostToBig(viewerSSRC);
    words[2] = CFSwapInt32HostToBig(mediaSSRC);
    return [NSData dataWithBytes:words length:sizeof(words)];
}

static NSData *ARDRTCPRefresh(uint32_t viewerSSRC, uint32_t mediaSSRC, uint16_t width, uint16_t height)
{
    uint32_t words[4];
    words[0] = CFSwapInt32HostToBig((0x82u << 24) | (206u << 16) | 3u);
    words[1] = CFSwapInt32HostToBig(viewerSSRC);
    words[2] = CFSwapInt32HostToBig(mediaSSRC);
    words[3] = CFSwapInt32HostToBig(((uint32_t)width << 16) | (uint32_t)height);
    return [NSData dataWithBytes:words length:sizeof(words)];
}

static NSData *ARDRTCPRCTL(uint32_t viewerSSRC, uint32_t newestTimestamp, double heldSec,
                           double elapsedSec, double delaySec, uint8_t burstNibble,
                           uint32_t receivedCount, uint16_t kbps)
{
    NSMutableData *d = [NSMutableData dataWithCapacity:32];
    uint32_t hdr[2];
    hdr[0] = CFSwapInt32HostToBig((0x80u << 24) | (204u << 16) | 7u);
    hdr[1] = CFSwapInt32HostToBig(viewerSSRC);
    [d appendBytes:hdr length:8];
    [d appendBytes:"RCTL" length:4];

    uint8_t b0 = 0x85, b1 = 0x00;
    [d appendBytes:&b0 length:1];
    [d appendBytes:&b1 length:1];

    uint16_t w4 = CFSwapInt16HostToBig(4);
    uint16_t tsEcho = CFSwapInt16HostToBig((uint16_t)((newestTimestamp >> 8) & 0xFFFFu));
    uint32_t zero = 0;
    uint16_t heldMs = CFSwapInt16HostToBig((uint16_t)MIN(MAX(heldSec * 1000.0, 0.0), 65535.0));
    uint16_t clk = CFSwapInt16HostToBig((uint16_t)((uint64_t)(elapsedSec * 1024.0) & 0xFFFFu));
    uint16_t del = CFSwapInt16HostToBig((uint16_t)MIN(MAX(delaySec * 8192.0, 0.0), 65535.0));
    uint16_t burstAndCnt = CFSwapInt16HostToBig((uint16_t)(((uint16_t)(burstNibble & 0x0F) << 12) | (uint16_t)(receivedCount & 0x0FFF)));
    uint16_t bw = CFSwapInt16HostToBig(kbps);

    [d appendBytes:&w4 length:2];
    [d appendBytes:&tsEcho length:2];
    [d appendBytes:&zero length:4];
    [d appendBytes:&heldMs length:2];
    [d appendBytes:&clk length:2];
    [d appendBytes:&del length:2];
    [d appendBytes:&burstAndCnt length:2];
    [d appendBytes:&bw length:2];
    return d;
}

@implementation ARDMediaSession {
    dispatch_queue_t _mediaQueue;
    int _audioFD;
    int _videoFD;
    dispatch_source_t _audioSource;
    dispatch_source_t _videoSource;
    dispatch_source_t _rtcpTimer;
    dispatch_source_t _watchdogTimer;

    uint32_t _audioViewerSSRC;
    uint32_t _videoViewerSSRC;
    ARDSRTPContext *_audioSRTPIn;
    ARDSRTPContext *_audioSRTPOut;
    ARDSRTPContext *_videoSRTPIn;
    ARDSRTPContext *_videoSRTPOut;

    uint16_t _videoWidth;
    uint16_t _videoHeight;
    ARDMediaBandwidthProfile _bandwidthProfile;
    uint16_t _maxBitrateKbps;

    ARDVideoDepacketizer *_depacketizer;
    ARDVideoDecoder *_videoDecoder;
    ARDAudioDecoder *_audioDecoder;

    // Reception & RTCP state
    BOOL _hasVideoMediaSSRC;
    uint32_t _videoMediaSSRC;
    uint32_t _videoExtHighestSeq;
    BOOL _hasVideoSeq;
    uint32_t _videoReceived;
    uint32_t _videoNewestTS;
    double _videoNewestArrival;
    uint32_t _videoLastSR;
    double _videoLastSRArrival;
    double _lastRecoveryTime;
    double _epochTime;
    BOOL _hasAcknowledgedFrame;

    BOOL _hasAudioMediaSSRC;
    uint32_t _audioMediaSSRC;
    uint32_t _audioExtHighestSeq;
    BOOL _hasAudioSeq;
    uint32_t _audioLastSR;
    double _audioLastSRArrival;

    BOOL _lowPowerMode;
    BOOL _videoPresentationPaused;
    double _minPresentationInterval;
    CFAbsoluteTime _lastPresentedFrameTime;
    CFAbsoluteTime _inputBoostUntil;
    CVPixelBufferRef _lastDecodedPixelBuffer;
    BOOL _stopped;
}

- (instancetype)initWithSessionID:(NSUUID *)sessionID
{
    self = [super init];
    if (self) {
        _sessionID = sessionID ?: [NSUUID UUID];
        _mediaQueue = dispatch_queue_create("net.sourceforge.chicken.ard.media",
                                            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
        _audioFD = -1;
        _videoFD = -1;
        _epochTime = CFAbsoluteTimeGetCurrent();
        _videoDecoder = [[ARDVideoDecoder alloc] init];
        _audioDecoder = [[ARDAudioDecoder alloc] init];

        __weak ARDMediaSession *weakSelf = self;
        _videoDecoder.onDecodedFrame = ^(CVPixelBufferRef pixelBuffer, uint32_t rtpTimestamp) {
            (void)rtpTimestamp;
            ARDMediaSession *strongSelf = weakSelf;
            if (!strongSelf || strongSelf->_stopped) return;
            BOOL isFirst = !strongSelf->_hasReceivedVideoFrame;
            if (isFirst) {
                strongSelf->_hasReceivedVideoFrame = YES;
                if (strongSelf->_watchdogTimer) {
                    dispatch_source_cancel(strongSelf->_watchdogTimer);
                    strongSelf->_watchdogTimer = nil;
                }
                void (^firstCB)(void) = strongSelf.onFirstVideoFrame;
                if (firstCB) {
                    dispatch_async(dispatch_get_main_queue(), firstCB);
                }
            }
            if (strongSelf->_lastDecodedPixelBuffer) {
                CVPixelBufferRelease(strongSelf->_lastDecodedPixelBuffer);
            }
            strongSelf->_lastDecodedPixelBuffer = CVPixelBufferRetain(pixelBuffer);

            if (strongSelf->_videoPresentationPaused) {
                return;
            }
            double now = CFAbsoluteTimeGetCurrent();
            double minInterval = strongSelf->_minPresentationInterval;
            if (strongSelf->_lowPowerMode) {
                if (minInterval < kARDLowPowerFrameIntervalSec) {
                    minInterval = kARDLowPowerFrameIntervalSec;
                }
                if (now < strongSelf->_inputBoostUntil &&
                    kARDLowPowerBoostFrameIntervalSec < minInterval) {
                    minInterval = kARDLowPowerBoostFrameIntervalSec;
                }
            }
            if (minInterval > 0.0 && strongSelf->_lastPresentedFrameTime > 0.0 &&
                (now - strongSelf->_lastPresentedFrameTime) < minInterval) {
                return;
            }
            strongSelf->_lastPresentedFrameTime = now;

            void (^frameCB)(CVPixelBufferRef) = strongSelf.onVideoFrame;
            if (frameCB) {
                frameCB(pixelBuffer);
            }
        };
    }
    return self;
}

- (void)dealloc
{
    [self stop];
}

- (BOOL)isAudioMuted
{
    return [_audioDecoder isMuted];
}

- (void)setAudioMuted:(BOOL)audioMuted
{
    [_audioDecoder setMuted:audioMuted];
}

- (BOOL)lowPowerMode
{
    return __atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE);
}

- (void)setLowPowerMode:(BOOL)lowPowerMode
{
    __atomic_store_n(&_lowPowerMode, lowPowerMode, __ATOMIC_RELEASE);
    dispatch_async(_mediaQueue, ^{
        if (!lowPowerMode) {
            self->_inputBoostUntil = 0.0;
        }
        [self _updateRTCPTimerLeewayOnQueue];
    });
}

- (double)minPresentationInterval
{
    __block double value = 0.0;
    dispatch_sync(_mediaQueue, ^{
        value = self->_minPresentationInterval;
    });
    return value;
}

- (void)setMinPresentationInterval:(double)minPresentationInterval
{
    double clamped = (minPresentationInterval > 0.0) ? minPresentationInterval : 0.0;
    dispatch_async(_mediaQueue, ^{
        self->_minPresentationInterval = clamped;
    });
}

- (BOOL)isVideoPresentationPaused
{
    return __atomic_load_n(&_videoPresentationPaused, __ATOMIC_ACQUIRE);
}

- (void)setVideoPresentationPaused:(BOOL)videoPresentationPaused
{
    BOOL wasPaused = __atomic_exchange_n(&_videoPresentationPaused, videoPresentationPaused, __ATOMIC_ACQ_REL);
    dispatch_async(_mediaQueue, ^{
        if (wasPaused && !videoPresentationPaused && !self->_stopped) {
            if (self->_lastDecodedPixelBuffer) {
                void (^frameCB)(CVPixelBufferRef) = self.onVideoFrame;
                if (frameCB) {
                    self->_lastPresentedFrameTime = CFAbsoluteTimeGetCurrent();
                    frameCB(self->_lastDecodedPixelBuffer);
                }
            } else {
                [self _requestRecoveryOnQueue];
            }
        }
    });
}

- (void)noteUserInput
{
    dispatch_async(_mediaQueue, ^{
        if (self->_lowPowerMode) {
            self->_inputBoostUntil = CFAbsoluteTimeGetCurrent() + 0.25;
        }
    });
}

- (void)_updateRTCPTimerLeewayOnQueue
{
    if (!_rtcpTimer) {
        return;
    }
    uint64_t leewayNs = (_lowPowerMode ? 250 : 50) * NSEC_PER_MSEC;
    dispatch_source_set_timer(_rtcpTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)NSEC_PER_SEC),
                              NSEC_PER_SEC,
                              leewayNs);
}

- (void)_closeSocketsOnQueue
{
    if (_audioSource) {
        dispatch_source_cancel(_audioSource);
        _audioSource = nil;
    } else if (_audioFD >= 0) {
        close(_audioFD);
    }
    _audioFD = -1;

    if (_videoSource) {
        dispatch_source_cancel(_videoSource);
        _videoSource = nil;
    } else if (_videoFD >= 0) {
        close(_videoFD);
    }
    _videoFD = -1;
}

- (void)_cancelTimersOnQueue
{
    if (_rtcpTimer) {
        dispatch_source_cancel(_rtcpTimer);
        _rtcpTimer = nil;
    }
    if (_watchdogTimer) {
        dispatch_source_cancel(_watchdogTimer);
        _watchdogTimer = nil;
    }
}

- (nullable NSData *)prepareOfferForTCPFileDescriptor:(int)tcpFD
                                            audioPort:(uint16_t)audioPort
                                            videoPort:(uint16_t)videoPort
                                           videoWidth:(uint16_t)videoWidth
                                          videoHeight:(uint16_t)videoHeight
                                     bandwidthProfile:(ARDMediaBandwidthProfile)profile
                                       maxBitrateKbps:(uint16_t)maxBitrateKbps
{
    __block NSData *offerData = nil;
    dispatch_sync(_mediaQueue, ^{
        if (self->_stopped) return;
        [self _cancelTimersOnQueue];
        [self _closeSocketsOnQueue];

        ARDMediaLegKeys *audioKeys = [ARDMediaLegKeys randomLegKeys];
        ARDMediaLegKeys *videoKeys = [ARDMediaLegKeys randomLegKeys];
        if (!audioKeys || !videoKeys) return;

        int aFD = ARDCreateConnectedUDPSocket(tcpFD, audioPort);
        int vFD = ARDCreateConnectedUDPSocket(tcpFD, videoPort);
        if (aFD < 0 || vFD < 0) {
            if (aFD >= 0) close(aFD);
            if (vFD >= 0) close(vFD);
            return;
        }

        self->_audioFD = aFD;
        self->_videoFD = vFD;
        self->_audioViewerSSRC = ARDRandomSSRC();
        self->_videoViewerSSRC = ARDRandomSSRC();
        self->_audioSRTPOut = [[ARDSRTPContext alloc] initWithMasterKeyAndSalt:audioKeys.viewerToServerKey];
        self->_audioSRTPIn  = [[ARDSRTPContext alloc] initWithMasterKeyAndSalt:audioKeys.serverToViewerKey];
        self->_videoSRTPOut = [[ARDSRTPContext alloc] initWithMasterKeyAndSalt:videoKeys.viewerToServerKey];
        self->_videoSRTPIn  = [[ARDSRTPContext alloc] initWithMasterKeyAndSalt:videoKeys.serverToViewerKey];
        self->_videoWidth = videoWidth;
        self->_videoHeight = videoHeight;
        self->_bandwidthProfile = profile;
        self->_maxBitrateKbps = (maxBitrateKbps > 0)
            ? maxBitrateKbps
            : ((profile == ARDMediaBandwidthProfileConstrained) ? 6000 : kARDDefaultRCTLKbps);

        self->_depacketizer = [[ARDVideoDepacketizer alloc] initWithCodec:ARDMediaVideoCodecHEVC];
        self->_hasVideoMediaSSRC = NO;
        self->_hasVideoSeq = NO;
        self->_videoReceived = 0;
        self->_hasAcknowledgedFrame = NO;
        self->_hasAudioMediaSSRC = NO;
        self->_hasAudioSeq = NO;
        self->_hasReceivedVideoFrame = NO;

        [self _installReadSourcesOnQueue];

        ARDMediaOffer *offer = [[ARDMediaOffer alloc] init];
        offer.sessionID = self->_sessionID;
        offer.bandwidthProfile = profile;
        offer.flags = ARDMediaOfferFlagOmitCursor | (self->_lowPowerMode ? 0u : ARDMediaOfferFlagSixtyFPS);
        offer.audioSSRC = self->_audioViewerSSRC;
        offer.audioKeys = audioKeys;
        offer.videoSSRC = self->_videoViewerSSRC;
        offer.videoKeys = videoKeys;
        offer.videoWidth = videoWidth;
        offer.videoHeight = videoHeight;
        offer.videoCodec = ARDMediaVideoCodecHEVC;
        offer.tilesPerFrame = 1;
        offer.offersHDR = NO;
        offerData = [offer encodedMessage];
    });
    return offerData;
}

- (void)_installReadSourcesOnQueue
{
    __weak ARDMediaSession *weakSelf = self;

    if (_audioFD >= 0) {
        int fd = _audioFD;
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _mediaQueue);
        dispatch_source_set_event_handler(src, ^{
            ARDMediaSession *s = weakSelf;
            if (!s || s->_stopped) return;
            [s _drainUDPSocket:fd isVideo:NO];
        });
        dispatch_source_set_cancel_handler(src, ^{
            close(fd);
        });
        _audioSource = src;
        dispatch_resume(src);
    }

    if (_videoFD >= 0) {
        int fd = _videoFD;
        dispatch_source_t src = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)fd, 0, _mediaQueue);
        dispatch_source_set_event_handler(src, ^{
            ARDMediaSession *s = weakSelf;
            if (!s || s->_stopped) return;
            [s _drainUDPSocket:fd isVideo:YES];
        });
        dispatch_source_set_cancel_handler(src, ^{
            close(fd);
        });
        _videoSource = src;
        dispatch_resume(src);
    }
}

- (void)handleMediaAnswer
{
    dispatch_async(_mediaQueue, ^{
        if (self->_stopped) return;
        [self _cancelTimersOnQueue];

        __weak ARDMediaSession *weakSelf = self;

        // 1 Hz RTCP + RCTL keepalive timer
        dispatch_source_t rtcp = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_mediaQueue);
        uint64_t rtcpLeewayNs = (self->_lowPowerMode ? 250 : 50) * NSEC_PER_MSEC;
        dispatch_source_set_timer(rtcp, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)), NSEC_PER_SEC, rtcpLeewayNs);
        dispatch_source_set_event_handler(rtcp, ^{
            ARDMediaSession *s = weakSelf;
            if (!s || s->_stopped) return;
            [s _sendPeriodicRTCPOnQueue];
        });
        self->_rtcpTimer = rtcp;
        dispatch_resume(rtcp);

        // 5-second startup watchdog for blocked UDP / NAT fallback
        dispatch_source_t wd = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self->_mediaQueue);
        dispatch_source_set_timer(wd, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kARDStartupWatchdogSeconds * NSEC_PER_SEC)), DISPATCH_TIME_FOREVER, 100 * NSEC_PER_MSEC);
        dispatch_source_set_event_handler(wd, ^{
            ARDMediaSession *s = weakSelf;
            if (!s || s->_stopped || s->_hasReceivedVideoFrame) return;
            DiagnosticLog(DiagnosticLogLevelBasic, @"ARDMediaSession: No UDP video arrived within %llus — triggering TCP Virtual Display fallback.", kARDStartupWatchdogSeconds);
            void (^cb)(void) = s.onStartupTimeout;
            if (cb) {
                dispatch_async(dispatch_get_main_queue(), cb);
            }
        });
        self->_watchdogTimer = wd;
        dispatch_resume(wd);
    });
}

- (void)_sendRTCPData:(NSData *)rtcp isVideo:(BOOL)isVideo
{
    int fd = isVideo ? _videoFD : _audioFD;
    ARDSRTPContext *ctx = isVideo ? _videoSRTPOut : _audioSRTPOut;
    if (fd < 0 || !ctx || !rtcp) return;
    NSData *srtcp = [ctx protectRTCPPacket:rtcp error:nil];
    if (srtcp) {
        (void)send(fd, [srtcp bytes], [srtcp length], 0);
    }
}

- (void)_sendPeriodicRTCPOnQueue
{
    double now = CFAbsoluteTimeGetCurrent();

    // Audio RR + empty CNAME SDES (58 bytes on wire)
    uint32_t aDLSR = (_audioLastSRArrival > 0) ? (uint32_t)((now - _audioLastSRArrival) * 65536.0) : 0;
    NSData *audioRR = ARDRTCPReceiverReport(_audioViewerSSRC,
                                            _hasAudioMediaSSRC ? _audioMediaSSRC : 0,
                                            0, 0, _audioExtHighestSeq, _audioLastSR, aDLSR, YES);
    [self _sendRTCPData:audioRR isVideo:NO];

    // Video RR
    uint32_t vDLSR = (_videoLastSRArrival > 0) ? (uint32_t)((now - _videoLastSRArrival) * 65536.0) : 0;
    NSData *videoRR = ARDRTCPReceiverReport(_videoViewerSSRC,
                                            _hasVideoMediaSSRC ? _videoMediaSSRC : 0,
                                            0, 0, _videoExtHighestSeq, _videoLastSR, vDLSR, NO);
    [self _sendRTCPData:videoRR isVideo:YES];

    // Standalone RCTL packet once we have received at least one video packet
    if (_videoReceived > 0) {
        uint16_t capKbps = (_maxBitrateKbps > 0)
            ? _maxBitrateKbps
            : ((_bandwidthProfile == ARDMediaBandwidthProfileConstrained) ? 6000 : kARDDefaultRCTLKbps);
        if ((_videoPresentationPaused || _minPresentationInterval >= 0.5) && capKbps > kARDBackgroundMaxBitrateKbps) {
            capKbps = kARDBackgroundMaxBitrateKbps;
        } else if (_lowPowerMode && capKbps > kARDLowPowerMaxBitrateKbps) {
            capKbps = kARDLowPowerMaxBitrateKbps;
        }
        NSData *rctl = ARDRTCPRCTL(_videoViewerSSRC, _videoNewestTS, now - _videoNewestArrival,
                                   now - _epochTime, 0.0, 0, _videoReceived, capKbps);
        [self _sendRTCPData:rctl isVideo:YES];
    }

    // If still waiting for initial keyframe, nudge with PLI (rate-limited to 1/s)
    if (!_hasReceivedVideoFrame && _hasVideoMediaSSRC && (now - _lastRecoveryTime) >= kARDMinRecoveryIntervalSec) {
        _lastRecoveryTime = now;
        [self _sendRTCPData:ARDRTCPPLI(_videoViewerSSRC, _videoMediaSSRC) isVideo:YES];
    }
}

- (void)_requestRecoveryOnQueue
{
    if (!_hasVideoMediaSSRC) return;
    double now = CFAbsoluteTimeGetCurrent();
    if ((now - _lastRecoveryTime) < kARDMinRecoveryIntervalSec) return;
    _lastRecoveryTime = now;

    if (_hasAcknowledgedFrame && _depacketizer.acceptsRefresh) {
        [self _sendRTCPData:ARDRTCPRefresh(_videoViewerSSRC, _videoMediaSSRC, _videoWidth, _videoHeight) isVideo:YES];
    } else {
        [self _sendRTCPData:ARDRTCPPLI(_videoViewerSSRC, _videoMediaSSRC) isVideo:YES];
    }
}

- (void)_drainUDPSocket:(int)fd isVideo:(BOOL)isVideo
{
    uint8_t buf[65536];
    for (;;) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) {
            break;
        }
        NSData *dgram = [NSData dataWithBytes:buf length:(NSUInteger)n];
        if (ARDIsRTCPPacket(buf, (NSUInteger)n)) {
            [self _handleIncomingRTCP:dgram isVideo:isVideo];
        } else {
            [self _handleIncomingRTP:dgram isVideo:isVideo];
        }
    }
}

- (void)_handleIncomingRTCP:(NSData *)srtcp isVideo:(BOOL)isVideo
{
    ARDSRTPContext *ctx = isVideo ? _videoSRTPIn : _audioSRTPIn;
    if (!ctx) return;
    NSData *plain = [ctx unprotectRTCPPacket:srtcp error:nil];
    if (!plain || [plain length] < 16) return;
    const uint8_t *b = (const uint8_t *)[plain bytes];
    if (b[1] == 200) { // Sender Report
        uint32_t ntpMid = ((uint32_t)b[10] << 24) | ((uint32_t)b[11] << 16) | ((uint32_t)b[12] << 8) | (uint32_t)b[13];
        double now = CFAbsoluteTimeGetCurrent();
        if (isVideo) {
            _videoLastSR = ntpMid;
            _videoLastSRArrival = now;
        } else {
            _audioLastSR = ntpMid;
            _audioLastSRArrival = now;
        }
    }
}

- (void)_handleIncomingRTP:(NSData *)srtp isVideo:(BOOL)isVideo
{
    ARDSRTPContext *ctx = isVideo ? _videoSRTPIn : _audioSRTPIn;
    if (!ctx) return;
    NSData *plain = [ctx unprotectRTPPacket:srtp error:nil];
    if (!plain) return;

    ARDRTPPacket *pkt = [ARDRTPPacket packetWithData:plain];
    if (!pkt) return;

    if (!isVideo) {
        if (!_hasAudioMediaSSRC || pkt.ssrc != _audioMediaSSRC) {
            _hasAudioMediaSSRC = YES;
            _audioMediaSSRC = pkt.ssrc;
            _hasAudioSeq = NO;
        }
        if (!_hasAudioSeq) {
            _hasAudioSeq = YES;
            _audioExtHighestSeq = pkt.sequence;
        } else {
            int16_t delta = (int16_t)(pkt.sequence - (uint16_t)_audioExtHighestSeq);
            if (delta > 0) _audioExtHighestSeq += (uint32_t)delta;
        }
        if (pkt.payloadType == 101 && [pkt.payload length] > 0) {
            [_audioDecoder enqueueAACELDPayload:pkt.payload];
        }
        return;
    }

    // Video leg
    double now = CFAbsoluteTimeGetCurrent();
    if (!_hasVideoMediaSSRC || pkt.ssrc != _videoMediaSSRC) {
        _hasVideoMediaSSRC = YES;
        _videoMediaSSRC = pkt.ssrc;
        _hasVideoSeq = NO;
        _hasAcknowledgedFrame = NO;
    }
    if (!_hasVideoSeq) {
        _hasVideoSeq = YES;
        _videoExtHighestSeq = pkt.sequence;
    } else {
        int16_t delta = (int16_t)(pkt.sequence - (uint16_t)_videoExtHighestSeq);
        if (delta > 0) _videoExtHighestSeq += (uint32_t)delta;
    }
    _videoReceived += 1;
    if (pkt.timestamp != _videoNewestTS) {
        _videoNewestTS = pkt.timestamp;
        _videoNewestArrival = now;
    }

    // Switch depacketizer codec automatically if server picks H.264 (123) vs HEVC (100)
    if ((pkt.payloadType == ARDMediaVideoCodecHEVC || pkt.payloadType == ARDMediaVideoCodecH264) &&
        _depacketizer.codec != (ARDMediaVideoCodec)pkt.payloadType) {
        _depacketizer = [[ARDVideoDepacketizer alloc] initWithCodec:(ARDMediaVideoCodec)pkt.payloadType];
    }

    ARDAccessUnit *au = nil;
    ARDDepacketizerResult res = [_depacketizer pushPacket:pkt accessUnit:&au];
    if (res == ARDDepacketizerResultLoss) {
        [self _requestRecoveryOnQueue];
        return;
    }
    if (res == ARDDepacketizerResultPicture && au != nil) {
        if ([_videoDecoder decodeAccessUnit:au]) {
            if (au.wantsAcknowledgement) {
                _hasAcknowledgedFrame = YES;
                _depacketizer.acceptsRefresh = YES;
                [self _sendRTCPData:ARDRTCPPictureAck(_videoViewerSSRC, au.timestamp) isVideo:YES];
            }
        } else {
            [_depacketizer requireKeyframe];
            _hasAcknowledgedFrame = NO;
            [self _requestRecoveryOnQueue];
        }
    }
}

- (void)stop
{
    dispatch_sync(_mediaQueue, ^{
        if (self->_stopped) return;
        self->_stopped = YES;
        [self _cancelTimersOnQueue];
        [self _closeSocketsOnQueue];
        [self->_videoDecoder invalidate];
        if (self->_lastDecodedPixelBuffer) {
            CVPixelBufferRelease(self->_lastDecodedPixelBuffer);
            self->_lastDecodedPixelBuffer = NULL;
        }
    });
    [_audioDecoder stop];
}

@end
