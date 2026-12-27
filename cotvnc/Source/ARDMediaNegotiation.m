//
//  ARDMediaNegotiation.m
//  Chicken Fork
//
//  Apple RFB 003.889 High Performance media-stream negotiation (0x3f2 / 0x1c).
//

#import "ARDMediaNegotiation.h"
#import "rfbproto.h"
#import <Security/SecRandom.h>
#import <zlib.h>

const NSUInteger kARDMediaKeyLength = 46; // 32B AES-256 key + 14B salt

static inline uint16_t ARDMNReadU16BE(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t ARDMNReadU32BE(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline void ARDMNAppendU8(NSMutableData *d, uint8_t v) { [d appendBytes:&v length:1]; }
static inline void ARDMNAppendU16BE(NSMutableData *d, uint16_t v) { uint16_t be = CFSwapInt16HostToBig(v); [d appendBytes:&be length:2]; }
static inline void ARDMNAppendU32BE(NSMutableData *d, uint32_t v) { uint32_t be = CFSwapInt32HostToBig(v); [d appendBytes:&be length:4]; }

// Minimal Protocol Buffers writer (varint + length-delimited)
static void ARDPBVarint(NSMutableData *d, uint64_t val)
{
    while (val >= 0x80) {
        uint8_t b = (uint8_t)((val & 0x7F) | 0x80);
        [d appendBytes:&b length:1];
        val >>= 7;
    }
    uint8_t b = (uint8_t)val;
    [d appendBytes:&b length:1];
}

static void ARDPBUint(NSMutableData *d, uint64_t field, uint64_t val)
{
    ARDPBVarint(d, field << 3);
    ARDPBVarint(d, val);
}

static void ARDPBBytes(NSMutableData *d, uint64_t field, NSData *bytes)
{
    ARDPBVarint(d, (field << 3) | 2);
    ARDPBVarint(d, (uint64_t)[bytes length]);
    if ([bytes length] > 0) {
        [d appendData:bytes];
    }
}

static void ARDPBString(NSMutableData *d, uint64_t field, NSString *str)
{
    NSData *utf8 = [str dataUsingEncoding:NSUTF8StringEncoding] ?: [NSData data];
    ARDPBBytes(d, field, utf8);
}

static void ARDPBMessage(NSMutableData *d, uint64_t field, void (^build)(NSMutableData *inner))
{
    NSMutableData *inner = [NSMutableData data];
    build(inner);
    ARDPBBytes(d, field, inner);
}

static NSData *ARDZlibDeflate(NSData *input)
{
    if ([input length] == 0) {
        return [NSData data];
    }
    z_stream strm;
    memset(&strm, 0, sizeof(strm));
    if (deflateInit(&strm, Z_DEFAULT_COMPRESSION) != Z_OK) {
        return nil;
    }
    strm.next_in = (Bytef *)[input bytes];
    strm.avail_in = (uInt)[input length];

    NSMutableData *out = [NSMutableData dataWithCapacity:[input length] + 32];
    uint8_t buf[4096];
    int ret = Z_OK;
    do {
        strm.next_out = buf;
        strm.avail_out = sizeof(buf);
        ret = deflate(&strm, Z_FINISH);
        if (ret == Z_STREAM_ERROR) {
            deflateEnd(&strm);
            return nil;
        }
        NSUInteger have = sizeof(buf) - strm.avail_out;
        if (have > 0) {
            [out appendBytes:buf length:have];
        }
    } while (ret != Z_STREAM_END);

    deflateEnd(&strm);
    return out;
}

#pragma mark - ARDMediaReply

@interface ARDMediaReply ()
@property (nonatomic, readwrite) ARDMediaReplyKind kind;
@property (nonatomic, readwrite) uint16_t rawType;
@property (nonatomic, readwrite) uint16_t audioPort;
@property (nonatomic, readwrite) uint16_t videoPort;
@property (nonatomic, readwrite) BOOL hasSecondVideoPort;
@property (nonatomic, readwrite) uint16_t secondVideoPort;
@property (nonatomic, readwrite) BOOL videoIsHDR;
@property (nonatomic, readwrite) NSUInteger answerVideoLegs;
@property (nonatomic, readwrite) ARDMediaFailureReason failureReason;
@property (nonatomic, readwrite) uint32_t failureKind;
@property (nonatomic, readwrite) uint32_t failureSubCode;
@end

@implementation ARDMediaReply

+ (nullable instancetype)replyWithPayloadData:(NSData *)payload
{
    NSUInteger len = [payload length];
    if (len < 8) {
        return nil;
    }
    const uint8_t *b = (const uint8_t *)[payload bytes];
    uint16_t type = ARDMNReadU16BE(b);
    // bytes 2..7: version + flags

    ARDMediaReply *reply = [[ARDMediaReply alloc] init];
    reply.rawType = type;

    switch (type) {
        case 1: {
            if (len < 8 + 28) return nil;
            reply.kind = ARDMediaReplyKindPorts;
            reply.audioPort = ARDMNReadU16BE(b + 8);
            // bytes 10..13: audio flags
            reply.videoPort = ARDMNReadU16BE(b + 14);
            uint32_t videoFlags = ARDMNReadU32BE(b + 16);
            reply.videoIsHDR = ((videoFlags & 2u) != 0);
            uint16_t secondPort = ARDMNReadU16BE(b + 20);
            uint32_t secondFlags = ARDMNReadU32BE(b + 22);
            reply.hasSecondVideoPort = ((secondFlags & 1u) != 0);
            reply.secondVideoPort = reply.hasSecondVideoPort ? secondPort : 0;
            return reply;
        }
        case 2: {
            if (len < 8 + 10) return nil;
            uint16_t audioLen = ARDMNReadU16BE(b + 8);
            uint16_t videoLen = ARDMNReadU16BE(b + 10);
            uint16_t secondLen = ARDMNReadU16BE(b + 12);
            if (len < (NSUInteger)(18 + audioLen + videoLen + secondLen)) {
                return nil;
            }
            reply.kind = ARDMediaReplyKindAnswer;
            reply.answerVideoLegs = (secondLen == 0) ? 1 : 2;
            return reply;
        }
        case 3: {
            if (len < 8 + 8) return nil;
            uint32_t fKind = ARDMNReadU32BE(b + 8);
            uint32_t fSub = ARDMNReadU32BE(b + 12);
            reply.kind = ARDMediaReplyKindFailure;
            reply.failureKind = fKind;
            reply.failureSubCode = fSub;
            if (fKind == 1 && fSub == 1) {
                reply.failureReason = ARDMediaFailureReasonHeldByAnotherViewer;
            } else if (fKind == 2) {
                reply.failureReason = ARDMediaFailureReasonNoConfiguration;
            } else {
                reply.failureReason = ARDMediaFailureReasonOther;
            }
            return reply;
        }
        default:
            reply.kind = ARDMediaReplyKindUnknown;
            return reply;
    }
}

@end

#pragma mark - ARDMediaLegKeys

@implementation ARDMediaLegKeys

+ (nullable instancetype)randomLegKeys
{
    uint8_t v2s[46];
    uint8_t s2v[46];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(v2s), v2s) != errSecSuccess ||
        SecRandomCopyBytes(kSecRandomDefault, sizeof(s2v), s2v) != errSecSuccess) {
        return nil;
    }
    NSData *d1 = [NSData dataWithBytes:v2s length:sizeof(v2s)];
    NSData *d2 = [NSData dataWithBytes:s2v length:sizeof(s2v)];
    memset_s(v2s, sizeof(v2s), 0, sizeof(v2s));
    memset_s(s2v, sizeof(s2v), 0, sizeof(s2v));
    return [[self alloc] initWithViewerToServerKey:d1 serverToViewerKey:d2];
}

- (nullable instancetype)initWithViewerToServerKey:(NSData *)v2s serverToViewerKey:(NSData *)s2v
{
    if ([v2s length] != kARDMediaKeyLength || [s2v length] != kARDMediaKeyLength) {
        return nil;
    }
    self = [super init];
    if (self) {
        _viewerToServerKey = [v2s copy];
        _serverToViewerKey = [s2v copy];
    }
    return self;
}

@end

#pragma mark - ARDMediaOffer

typedef struct {
    uint64_t a;
    uint64_t b;
    BOOL     hasC;
    uint64_t c;
} ARDCodecRateEntry;

static const ARDCodecRateEntry kAudioRateEntries[10] = {
    {    1,         299, NO,          0 },
    { 4074,           0, YES,    16384 },
    {    0,  75000000ULL, YES,  524288 },
    {    0,  20000000ULL, YES,   98304 },
    {    0,  40000000ULL, YES,   12288 },
    {    0,  60000000ULL, YES,  262144 },
    {   16,        4100, NO,          0 },
    {    0, 100000000ULL, YES, 1048576 },
    {    4,        6500, NO,          0 },
    {    0,   6000000ULL, YES,  131072 },
};

static const ARDCodecRateEntry kVideoRateEntries[10] = {
    {    0,  40000000ULL, YES,   12288 }, // 40 Mbit/s first, matching Apple's viewer
    {    1,         299, NO,          0 },
    { 4074,           0, YES,    16384 },
    {    0,  75000000ULL, YES,  524288 },
    {    0,  20000000ULL, YES,   98304 },
    {    0,  60000000ULL, YES,  262144 },
    {   16,        4100, NO,          0 },
    {    0, 100000000ULL, YES, 1048576 },
    {    4,        6500, NO,          0 },
    {    0,   6000000ULL, YES,  131072 },
};

static NSData *ARDRemoteEndpointInfo(void)
{
    static NSData *cached = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableData *info = [NSMutableData data];
        ARDPBUint(info, 1, 0);
        ARDPBUint(info, 2, 1);
        ARDPBString(info, 3, @"VirtualMac2,1");
        ARDPBString(info, 4, @"2215.5.1");
        ARDPBString(info, 5, @"25G83");
        cached = [info copy];
    });
    return cached;
}

static void ARDAppendBlobTail(NSMutableData *blob, const ARDCodecRateEntry *entries, NSUInteger count, uint64_t field13)
{
    ARDPBString(blob, 6, @"Viceroy 1.7.0");
    ARDPBUint(blob, 8, 0);
    for (NSUInteger i = 0; i < count; i++) {
        ARDCodecRateEntry e = entries[i];
        ARDPBMessage(blob, 9, ^(NSMutableData *m) {
            ARDPBUint(m, 1, e.a);
            ARDPBUint(m, 2, e.b);
            if (e.hasC) {
                ARDPBUint(m, 3, e.c);
            }
        });
    }
    ARDPBUint(blob, 13, field13);
    ARDPBUint(blob, 14, 2);
    ARDPBUint(blob, 16, 0);
}

static void ARDAppendVideoCodec(NSMutableData *stream, uint64_t codecID, const uint64_t *levels, NSUInteger levelCount, NSString *features, uint64_t field4)
{
    ARDPBMessage(stream, 3, ^(NSMutableData *c) {
        ARDPBUint(c, 1, codecID);
        for (NSUInteger i = 0; i < levelCount; i++) {
            uint64_t lvl = levels[i];
            ARDPBMessage(c, 2, ^(NSMutableData *entry) {
                ARDPBUint(entry, 1, 1);
                ARDPBUint(entry, 2, lvl);
                ARDPBUint(entry, 3, 50115);
                ARDPBUint(entry, 4, 0);
            });
        }
        ARDPBString(c, 3, features);
        ARDPBUint(c, 4, field4);
    });
}

@implementation ARDMediaOffer

- (instancetype)init
{
    self = [super init];
    if (self) {
        _sessionID = [NSUUID UUID];
        _bandwidthProfile = ARDMediaBandwidthProfileFull;
        _flags = ARDMediaOfferFlagSixtyFPS;
        _videoCodec = ARDMediaVideoCodecHEVC;
        _tilesPerFrame = 1;
        _offersHDR = NO;
    }
    return self;
}

- (NSData *)_audioBlob
{
    uint32_t audioSSRC = _audioSSRC;
    NSMutableData *blob = [NSMutableData data];
    ARDPBUint(blob, 1, 1);
    ARDPBUint(blob, 2, 1);
    ARDPBMessage(blob, 3, ^(NSMutableData *s) {
        ARDPBUint(s, 1, (uint64_t)audioSSRC);
        ARDPBUint(s, 2, 0);
        ARDPBUint(s, 3, 0);
        ARDPBUint(s, 4, 0x5E7FULL); // RTP payload types bitmask including AAC-ELD PT 101
        ARDPBUint(s, 5, 0);
        ARDPBUint(s, 6, 0);
    });
    ARDAppendBlobTail(blob, kAudioRateEntries, 10, 17169649764059066368ULL);
    return blob;
}

- (NSData *)_videoBlob
{
    uint32_t videoSSRC = _videoSSRC;
    ARDMediaVideoCodec videoCodec = _videoCodec;
    uint16_t videoWidth = _videoWidth;
    uint16_t videoHeight = _videoHeight;
    NSUInteger tilesPerFrame = _tilesPerFrame;
    BOOL offersHDR = _offersHDR;
    NSMutableData *blob = [NSMutableData data];
    ARDPBUint(blob, 1, 1);
    ARDPBUint(blob, 2, 1);
    ARDPBMessage(blob, 5, ^(NSMutableData *s) {
        ARDPBUint(s, 1, (uint64_t)videoSSRC);
        ARDPBUint(s, 2, 0);
        const uint64_t h264Levels[4] = { 1, 2, 1, 2 };
        ARDAppendVideoCodec(s, 123, h264Levels, 4, @"FLS;MS:-1;LF:-1;LTR;CABAC;POS:0;EOD:1;HTS:2;RR:3;AR:4/3,5/8;XR:4/3,5/8;", 1);
        if (videoCodec == ARDMediaVideoCodecHEVC) {
            const uint64_t hevcLevels[2] = { 1, 2 };
            ARDAppendVideoCodec(s, 100, hevcLevels, 2, @"FLS;LF:-1;POS:5;EOD:1;HTS:2;RR:3;POSE:4;AR:4/3,5/8;XR:4/3,5/8;", 14);
        }
        ARDPBUint(s, 4, (uint64_t)videoWidth);
        ARDPBUint(s, 5, (uint64_t)videoHeight);
        ARDPBUint(s, 6, (uint64_t)MAX(tilesPerFrame, (NSUInteger)1));
        ARDPBUint(s, 7, 1);
        ARDPBUint(s, 8, 63);
        ARDPBUint(s, 9, offersHDR ? 0x9ULL : 0x1ULL);
        ARDPBUint(s, 12, 1);
    });
    ARDAppendBlobTail(blob, kVideoRateEntries, 10, 17169649764516085760ULL);
    return blob;
}

- (nullable NSData *)_wrapMode:(uint8_t)mode blob:(NSData *)blob
{
    NSData *deflated = ARDZlibDeflate(blob);
    if (!deflated) return nil;
    NSDictionary *dict = @{
        @"avcMediaStreamOptionRemoteEndpointInfo": ARDRemoteEndpointInfo(),
        @"avcMediaStreamNegotiatorMode": @(mode),
        @"avcMediaStreamNegotiatorMediaBlob": deflated,
        @"avcMediaStreamOptionCallID": [[_sessionID UUIDString] uppercaseString],
    };
    return [NSPropertyListSerialization dataWithPropertyList:dict
                                                      format:NSPropertyListBinaryFormat_v1_0
                                                     options:0
                                                       error:nil];
}

- (nullable NSData *)encodedMessage
{
    if (!_sessionID || !_audioKeys || !_videoKeys || _videoWidth == 0 || _videoHeight == 0) {
        return nil;
    }

    NSData *audioPlist = [self _wrapMode:8 blob:[self _audioBlob]];
    NSData *videoPlist = [self _wrapMode:(uint8_t)_bandwidthProfile blob:[self _videoBlob]];
    if (!audioPlist || !videoPlist) {
        return nil;
    }

    NSMutableData *msg = [NSMutableData dataWithCapacity:0x80 + [audioPlist length] + (kARDMediaKeyLength * 2) + [videoPlist length]];
    ARDMNAppendU8(msg, rfbAppleMediaOffer);
    ARDMNAppendU8(msg, 0);
    ARDMNAppendU16BE(msg, 0); // placeholder for body length
    ARDMNAppendU16BE(msg, 3); // version 3
    ARDMNAppendU32BE(msg, (uint32_t)_flags);
    ARDMNAppendU16BE(msg, (uint16_t)[audioPlist length]);
    ARDMNAppendU16BE(msg, (uint16_t)[videoPlist length]);
    ARDMNAppendU16BE(msg, 0); // second video length (0 = 1 display)
    ARDMNAppendU32BE(msg, 0);

    uuid_t uuidBytes;
    [_sessionID getUUIDBytes:uuidBytes];
    [msg appendBytes:uuidBytes length:16];
    [msg appendData:_audioKeys.viewerToServerKey];
    [msg appendData:_audioKeys.serverToViewerKey];
    // Header is now exactly 0x80 (128) bytes
    [msg appendData:audioPlist];
    [msg appendData:_videoKeys.viewerToServerKey];
    [msg appendData:_videoKeys.serverToViewerKey];
    [msg appendData:videoPlist];

    NSUInteger bodyLen = [msg length] - 4;
    if (bodyLen > UINT16_MAX) {
        return nil;
    }
    uint8_t *raw = (uint8_t *)[msg mutableBytes];
    raw[2] = (uint8_t)((bodyLen >> 8) & 0xFF);
    raw[3] = (uint8_t)(bodyLen & 0xFF);
    return msg;
}

@end
