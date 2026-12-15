//
//  ARDVideoDepacketizer.m
//  Chicken Fork
//
//  RTP packet parser + RFC 7798 HEVC / RFC 6184 H.264 video depacketizer.
//

#import "ARDVideoDepacketizer.h"

static const NSUInteger kARDMaxPictureBytes = (32u << 20);
static const NSUInteger kARDMaxPictureUnits = 1024u;
static const int32_t kARDMaxLateness = 2048;

static inline uint16_t ARDVReadU16BE(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t ARDVReadU32BE(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

#pragma mark - ARDRTPPacket

@interface ARDRTPPacket ()
@property (nonatomic, readwrite) uint8_t payloadType;
@property (nonatomic, readwrite) BOOL marker;
@property (nonatomic, readwrite) uint16_t sequence;
@property (nonatomic, readwrite) uint32_t timestamp;
@property (nonatomic, readwrite) uint32_t ssrc;
@property (nonatomic, readwrite) BOOL wantsAcknowledgement;
@property (nonatomic, readwrite) BOOL isRefresh;
@property (nonatomic, readwrite) BOOL hasFramePacketCount;
@property (nonatomic, readwrite) uint16_t framePacketCount;
@property (nonatomic, readwrite, copy) NSData *payload;
@end

@implementation ARDRTPPacket

+ (nullable instancetype)packetWithData:(NSData *)rtpData
{
    NSUInteger len = [rtpData length];
    if (len < 12) return nil;
    const uint8_t *b = (const uint8_t *)[rtpData bytes];
    uint8_t first = b[0];
    if ((first >> 6) != 2) return nil;

    uint8_t second = b[1];
    NSUInteger csrcCount = first & 0x0Fu;
    NSUInteger off = 12 + csrcCount * 4;
    if (off > len) return nil;

    BOOL wantsAck = NO;
    BOOL isRefresh = NO;
    BOOL hasCount = NO;
    uint16_t pktCount = 0;

    if ((first & 0x10u) != 0) {
        if (off + 4 > len) return nil;
        uint16_t profile = ARDVReadU16BE(b + off);
        NSUInteger extLen = (NSUInteger)ARDVReadU16BE(b + off + 2) * 4;
        off += 4;
        if (off + extLen > len) return nil;

        uint8_t ver = (uint8_t)(profile >> 14);
        if (ver >= 1 && ver <= 3 && profile != 0xBEDEu) {
            uint8_t ltr = (uint8_t)((profile >> 4) & 0x0Fu);
            wantsAck = ((ltr & 0x01u) != 0);
            isRefresh = ((ltr & 0x02u) != 0);

            NSUInteger eOff = off;
            NSUInteger eEnd = off + extLen;
            if ((profile & 0x02u) != 0 && eOff + 4 <= eEnd) {
                eOff += 4; // LTR timestamp
            }
            if ((profile & 0x01u) != 0 && ver == 2 && eOff + 4 <= eEnd) {
                pktCount = ARDVReadU16BE(b + eOff);
                hasCount = YES;
            }
        }
        off += extLen;
    }

    NSUInteger end = len;
    if ((first & 0x20u) != 0) {
        if (end <= off) return nil;
        uint8_t pad = b[end - 1];
        if (pad == 0 || pad > (end - off)) return nil;
        end -= pad;
    }

    ARDRTPPacket *pkt = [[ARDRTPPacket alloc] init];
    pkt.payloadType = second & 0x7Fu;
    pkt.marker = ((second & 0x80u) != 0);
    pkt.sequence = ARDVReadU16BE(b + 2);
    pkt.timestamp = ARDVReadU32BE(b + 4);
    pkt.ssrc = ARDVReadU32BE(b + 8);
    pkt.wantsAcknowledgement = wantsAck;
    pkt.isRefresh = isRefresh;
    pkt.hasFramePacketCount = hasCount;
    pkt.framePacketCount = pktCount;
    pkt.payload = [NSData dataWithBytes:(b + off) length:(end - off)];
    return pkt;
}

@end

#pragma mark - ARDAccessUnit

@interface ARDAccessUnit ()
@property (nonatomic, readwrite) ARDMediaVideoCodec codec;
@property (nonatomic, readwrite) uint32_t timestamp;
@property (nonatomic, readwrite) uint32_t ssrc;
@property (nonatomic, readwrite, copy) NSArray<NSData *> *nalUnits;
@property (nonatomic, readwrite) BOOL isKeyframe;
@property (nonatomic, readwrite) BOOL isRefresh;
@property (nonatomic, readwrite) BOOL wantsAcknowledgement;
@end

@implementation ARDAccessUnit
@end

#pragma mark - ARDVideoDepacketizer

static NSArray<NSData *> *ARDExtractH264AvcCParameterSets(NSData *data)
{
    NSUInteger len = [data length];
    if (len < 12) return nil;
    const uint8_t *b = (const uint8_t *)[data bytes];

    NSUInteger at = NSNotFound;
    for (NSUInteger i = 4; i + 4 <= len; i++) {
        if (b[i] == 'a' && b[i + 1] == 'v' && b[i + 2] == 'c' && b[i + 3] == 'C') {
            at = i;
            break;
        }
    }
    if (at == NSNotFound) return nil;

    uint32_t boxSize = ARDVReadU32BE(b + at - 4);
    NSUInteger end = MIN(len, (at - 4) + (NSUInteger)boxSize);
    NSUInteger off = at + 4 + 5; // skip version, profile, compat, level, lenSizeMinusOne
    if (off >= end) return nil;

    NSMutableArray<NSData *> *units = [NSMutableArray array];
    NSUInteger spsCount = b[off++] & 0x1Fu;
    for (NSUInteger i = 0; i < spsCount; i++) {
        if (off + 2 > end) return nil;
        uint16_t nLen = ARDVReadU16BE(b + off);
        off += 2;
        if (nLen == 0 || off + nLen > end) return nil;
        [units addObject:[NSData dataWithBytes:(b + off) length:nLen]];
        off += nLen;
    }
    if (off >= end) return nil;
    NSUInteger ppsCount = b[off++];
    for (NSUInteger i = 0; i < ppsCount; i++) {
        if (off + 2 > end) return nil;
        uint16_t nLen = ARDVReadU16BE(b + off);
        off += 2;
        if (nLen == 0 || off + nLen > end) return nil;
        [units addObject:[NSData dataWithBytes:(b + off) length:nLen]];
        off += nLen;
    }
    return ([units count] >= 2) ? units : nil;
}

@implementation ARDVideoDepacketizer {
    BOOL _hasSSRC;
    uint32_t _ssrc;
    BOOL _hasNextSeq;
    uint16_t _nextSeq;
    NSArray<NSData *> *_h264ParamSets;

    BOOL _hasTimestamp;
    uint32_t _timestamp;
    NSMutableArray<NSData *> *_units;
    NSMutableData *_fragment;
    NSUInteger _gatheredBytes;
    BOOL _pictureSpoiled;
    BOOL _pictureFollowsGap;
    NSUInteger _picturePackets;
    BOOL _hasFramePacketCount;
    uint16_t _framePacketCount;
    BOOL _isRefresh;
    BOOL _wantsAck;
}

- (instancetype)initWithCodec:(ARDMediaVideoCodec)codec
{
    self = [super init];
    if (self) {
        _codec = codec;
        _units = [NSMutableArray array];
        _isWaitingForRestart = YES;
    }
    return self;
}

- (void)reset
{
    _hasSSRC = NO;
    _hasNextSeq = NO;
    _h264ParamSets = nil;
    _isWaitingForRestart = YES;
    _acceptsRefresh = NO;
    [self _beginPictureWithTimestamp:0 hasTimestamp:NO];
}

- (void)requireKeyframe
{
    _isWaitingForRestart = YES;
    _acceptsRefresh = NO;
}

- (void)requireRestart
{
    _isWaitingForRestart = YES;
}

- (void)_beginPictureWithTimestamp:(uint32_t)ts hasTimestamp:(BOOL)hasTS
{
    _hasTimestamp = hasTS;
    _timestamp = ts;
    [_units removeAllObjects];
    _fragment = nil;
    _gatheredBytes = 0;
    _pictureSpoiled = NO;
    _pictureFollowsGap = NO;
    _picturePackets = 0;
    _hasFramePacketCount = NO;
    _framePacketCount = 0;
    _isRefresh = NO;
    _wantsAck = NO;
}

- (BOOL)_appendUnit:(NSData *)unit
{
    if ([unit length] == 0) return NO;
    if ([_units count] >= kARDMaxPictureUnits || _gatheredBytes + [unit length] > kARDMaxPictureBytes) {
        return NO;
    }
    [_units addObject:unit];
    _gatheredBytes += [unit length];
    return YES;
}

- (BOOL)_takeHEVCPayload:(NSData *)payload
{
    NSUInteger len = [payload length];
    if (len < 2) return NO;
    const uint8_t *b = (const uint8_t *)[payload bytes];
    uint8_t nalType = (b[0] >> 1) & 0x3Fu;

    if (nalType == 48) { // Aggregation Packet (AP)
        if (_fragment != nil) return NO;
        NSUInteger off = 2;
        while (off + 2 <= len) {
            uint16_t nLen = ARDVReadU16BE(b + off);
            off += 2;
            if (nLen == 0 || off + nLen > len) return NO;
            if (![self _appendUnit:[NSData dataWithBytes:(b + off) length:nLen]]) return NO;
            off += nLen;
        }
        return (off == len);
    }
    if (nalType == 49) { // Fragmentation Unit (FU)
        if (len < 3) return NO;
        BOOL isStart = ((b[2] & 0x80u) != 0);
        BOOL isEnd   = ((b[2] & 0x40u) != 0);
        uint8_t fuType = b[2] & 0x3Fu;

        if (isStart) {
            if (_fragment != nil) return NO;
            uint8_t hdr[2];
            hdr[0] = (uint8_t)((b[0] & 0x81u) | (fuType << 1));
            hdr[1] = b[1];
            _fragment = [NSMutableData dataWithCapacity:(2 + len - 3)];
            [_fragment appendBytes:hdr length:2];
            if (len > 3) [_fragment appendBytes:(b + 3) length:(len - 3)];
            _gatheredBytes += [_fragment length];
        } else {
            if (_fragment == nil) return NO;
            if (_gatheredBytes + (len - 3) > kARDMaxPictureBytes) return NO;
            if (len > 3) [_fragment appendBytes:(b + 3) length:(len - 3)];
            _gatheredBytes += (len - 3);
        }
        if (isEnd) {
            NSData *finished = [_fragment copy];
            _fragment = nil;
            if ([_units count] >= kARDMaxPictureUnits) return NO;
            [_units addObject:finished];
        }
        return YES;
    }
    if (nalType >= 50) return NO; // PACI / reserved
    if (_fragment != nil) return NO;
    return [self _appendUnit:payload];
}

- (BOOL)_takeH264Payload:(NSData *)payload
{
    NSUInteger len = [payload length];
    if (len < 1) return NO;
    const uint8_t *b = (const uint8_t *)[payload bytes];
    uint8_t nalType = b[0] & 0x1Fu;

    if (nalType == 18 && (b[0] & 0x80u) != 0) {
        // Apple H.264 sample description (avc1/avcC)
        NSArray<NSData *> *ps = ARDExtractH264AvcCParameterSets(payload);
        if (ps) {
            _h264ParamSets = ps;
            for (NSData *u in ps) {
                [self _appendUnit:u];
            }
        }
        return YES;
    }
    if (nalType == 24) { // STAP-A
        if (_fragment != nil) return NO;
        NSUInteger off = 1;
        while (off + 2 <= len) {
            uint16_t nLen = ARDVReadU16BE(b + off);
            off += 2;
            if (nLen == 0 || off + nLen > len) return NO;
            if (![self _appendUnit:[NSData dataWithBytes:(b + off) length:nLen]]) return NO;
            off += nLen;
        }
        return (off == len);
    }
    if (nalType == 28) { // FU-A
        if (len < 2) return NO;
        BOOL isStart = ((b[1] & 0x80u) != 0);
        BOOL isEnd   = ((b[1] & 0x40u) != 0);
        uint8_t fuType = b[1] & 0x1Fu;
        if (isStart) {
            if (_fragment != nil) return NO;
            uint8_t hdr = (uint8_t)((b[0] & 0xE0u) | fuType);
            _fragment = [NSMutableData dataWithCapacity:(1 + len - 2)];
            [_fragment appendBytes:&hdr length:1];
            if (len > 2) [_fragment appendBytes:(b + 2) length:(len - 2)];
            _gatheredBytes += [_fragment length];
        } else {
            if (_fragment == nil) return NO;
            if (_gatheredBytes + (len - 2) > kARDMaxPictureBytes) return NO;
            if (len > 2) [_fragment appendBytes:(b + 2) length:(len - 2)];
            _gatheredBytes += (len - 2);
        }
        if (isEnd) {
            NSData *finished = [_fragment copy];
            _fragment = nil;
            if ([_units count] >= kARDMaxPictureUnits) return NO;
            [_units addObject:finished];
        }
        return YES;
    }
    if (nalType >= 25) return NO;
    if (_fragment != nil) return NO;
    return [self _appendUnit:payload];
}

- (BOOL)_unitsAreKeyframe:(NSArray<NSData *> *)units
{
    if (_codec == ARDMediaVideoCodecHEVC) {
        BOOL hasVPS = NO, hasSPS = NO, hasPPS = NO, hasIRAP = NO;
        for (NSData *u in units) {
            if ([u length] < 2) continue;
            uint8_t t = (((const uint8_t *)[u bytes])[0] >> 1) & 0x3Fu;
            if (t == 32) hasVPS = YES;
            else if (t == 33) hasSPS = YES;
            else if (t == 34) hasPPS = YES;
            else if (t == 19 || t == 20 || t == 21) hasIRAP = YES;
        }
        return hasVPS && hasSPS && hasPPS && hasIRAP;
    } else {
        BOOL hasSPS = NO, hasPPS = NO, hasIDR = NO;
        for (NSData *u in units) {
            if ([u length] < 1) continue;
            uint8_t t = ((const uint8_t *)[u bytes])[0] & 0x1Fu;
            if (t == 7) hasSPS = YES;
            else if (t == 8) hasPPS = YES;
            else if (t == 5) hasIDR = YES;
        }
        return hasSPS && hasPPS && hasIDR;
    }
}

- (ARDDepacketizerResult)pushPacket:(ARDRTPPacket *)packet
                         accessUnit:(ARDAccessUnit * _Nullable * _Nullable)outUnit
{
    ARDDepacketizerResult result = ARDDepacketizerResultNone;
    BOOL followsGap = NO;

    if (!_hasSSRC || packet.ssrc != _ssrc) {
        if (_hasSSRC) {
            [self reset];
        }
        _hasSSRC = YES;
        _ssrc = packet.ssrc;
    } else if (_hasNextSeq && packet.sequence != _nextSeq) {
        int32_t dist = (int16_t)(packet.sequence - _nextSeq);
        if (dist < 0 && dist >= -kARDMaxLateness) {
            return ARDDepacketizerResultNone; // straggler / duplicate
        }
        followsGap = YES;
        if (!_isWaitingForRestart) {
            _isWaitingForRestart = YES;
            result = ARDDepacketizerResultLoss;
        }
    }
    _hasNextSeq = YES;
    _nextSeq = (uint16_t)(packet.sequence + 1u);

    if (!_hasTimestamp || packet.timestamp != _timestamp) {
        [self _beginPictureWithTimestamp:packet.timestamp hasTimestamp:YES];
        _pictureFollowsGap = followsGap;
    } else if (followsGap) {
        _pictureSpoiled = YES;
        _fragment = nil;
    }

    _isRefresh = _isRefresh || packet.isRefresh;
    _wantsAck = _wantsAck || packet.wantsAcknowledgement;
    _picturePackets += 1;
    if (packet.hasFramePacketCount) {
        _hasFramePacketCount = YES;
        _framePacketCount = packet.framePacketCount;
    }

    if (!_pictureSpoiled) {
        BOOL ok = (_codec == ARDMediaVideoCodecHEVC)
            ? [self _takeHEVCPayload:packet.payload]
            : [self _takeH264Payload:packet.payload];
        if (!ok) {
            _pictureSpoiled = YES;
            _fragment = nil;
        }
    }

    if (!packet.marker) {
        return result;
    }

    // Complete picture boundary
    BOOL spoiled = _pictureSpoiled || (_fragment != nil) || ([_units count] == 0);
    if (_pictureFollowsGap && (!_hasFramePacketCount || _framePacketCount != _picturePackets)) {
        spoiled = YES;
    }

    NSArray<NSData *> *assembledUnits = [_units copy];
    uint32_t picTS = _timestamp;
    uint32_t picSSRC = _ssrc;
    BOOL picRefresh = _isRefresh;
    BOOL picWantsAck = _wantsAck;
    [self _beginPictureWithTimestamp:0 hasTimestamp:NO];

    if (spoiled) {
        if (!_isWaitingForRestart) {
            _isWaitingForRestart = YES;
            return ARDDepacketizerResultLoss;
        }
        return result;
    }

    // For H.264, if IDR arrived without inline SPS/PPS but we cached them, prepend them
    if (_codec == ARDMediaVideoCodecH264 && _h264ParamSets != nil) {
        BOOL hasIDR = NO, hasSPS = NO;
        for (NSData *u in assembledUnits) {
            uint8_t t = ((const uint8_t *)[u bytes])[0] & 0x1Fu;
            if (t == 5) hasIDR = YES;
            if (t == 7) hasSPS = YES;
        }
        if (hasIDR && !hasSPS) {
            assembledUnits = [_h264ParamSets arrayByAddingObjectsFromArray:assembledUnits];
        }
    }

    BOOL isKey = [self _unitsAreKeyframe:assembledUnits];
    if (_isWaitingForRestart) {
        BOOL canRestart = isKey || (_acceptsRefresh && picRefresh);
        if (!canRestart) {
            return result;
        }
        _isWaitingForRestart = NO;
    }

    ARDAccessUnit *au = [[ARDAccessUnit alloc] init];
    au.codec = _codec;
    au.timestamp = picTS;
    au.ssrc = picSSRC;
    au.nalUnits = assembledUnits;
    au.isKeyframe = isKey;
    au.isRefresh = picRefresh;
    au.wantsAcknowledgement = picWantsAck;
    if (outUnit) {
        *outUnit = au;
    }
    return ARDDepacketizerResultPicture;
}

@end
