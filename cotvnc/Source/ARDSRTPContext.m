//
//  ARDSRTPContext.m
//  Chicken Fork
//
//  RFC 3711 SRTP / SRTCP context implementing AES_CM_256_HMAC_SHA1_80.
//

#import "ARDSRTPContext.h"
#import <CommonCrypto/CommonHMAC.h>
#import <openssl/crypto.h>
#import <openssl/evp.h>

enum {
    kSRTPMasterKeyLen  = 32,
    kSRTPMasterSaltLen = 14,
    kSRTPAuthKeyLen    = 20,
    kSRTPAuthTagLen    = 10,
};

static NSString * const kARDSRTPErrorDomain = @"ARDSRTPErrorDomain";

static BOOL ARDSRTPAES256CTR(const uint8_t key[32], const uint8_t iv[16],
                             const uint8_t *inBytes, NSUInteger len, uint8_t *outBytes)
{
    if (len == 0) return YES;
    EVP_CIPHER_CTX *ctx = EVP_CIPHER_CTX_new();
    if (!ctx) return NO;
    int outLen = 0, finalLen = 0;
    BOOL ok = (EVP_EncryptInit_ex(ctx, EVP_aes_256_ctr(), NULL, key, iv) == 1) &&
              (EVP_EncryptUpdate(ctx, outBytes, &outLen, inBytes, (int)len) == 1) &&
              (EVP_EncryptFinal_ex(ctx, outBytes + outLen, &finalLen) == 1);
    EVP_CIPHER_CTX_free(ctx);
    return ok && ((NSUInteger)(outLen + finalLen) == len);
}

static BOOL ARDSRTPDeriveKey(const uint8_t masterKey[32], const uint8_t masterSalt[14],
                             uint8_t label, uint8_t *outKey, NSUInteger outLen)
{
    uint8_t iv[16];
    memcpy(iv, masterSalt, 14);
    iv[7] ^= label;
    iv[14] = 0;
    iv[15] = 0;

    uint8_t zeros[32];
    memset(zeros, 0, sizeof(zeros));
    return ARDSRTPAES256CTR(masterKey, iv, zeros, outLen, outKey);
}

static NSUInteger ARDRTPHeaderLength(const uint8_t *b, NSUInteger len)
{
    if (len < 12) return NSNotFound;
    NSUInteger csrcCount = b[0] & 0x0Fu;
    NSUInteger off = 12 + csrcCount * 4;
    if (off > len) return NSNotFound;
    if ((b[0] & 0x10u) != 0) {
        if (off + 4 > len) return NSNotFound;
        NSUInteger extWords = ((NSUInteger)b[off + 2] << 8) | (NSUInteger)b[off + 3];
        off += 4 + extWords * 4;
        if (off > len) return NSNotFound;
    }
    return off;
}

@implementation ARDSRTPContext {
    uint8_t _rtpEncKey[32];
    uint8_t _rtpAuthKey[20];
    uint8_t _rtpSalt[14];

    uint8_t _rtcpEncKey[32];
    uint8_t _rtcpAuthKey[20];
    uint8_t _rtcpSalt[14];

    BOOL _hasInboundRTP;
    uint32_t _inboundROC;
    uint16_t _inboundHighestSeq;

    BOOL _hasOutboundRTP;
    uint32_t _outboundROC;
    uint16_t _outboundHighestSeq;

    uint32_t _outboundSRTCPIndex;
}

- (nullable instancetype)initWithMasterKeyAndSalt:(NSData *)keyMaterial
{
    if ([keyMaterial length] != kSRTPMasterKeyLen + kSRTPMasterSaltLen) {
        return nil;
    }
    self = [super init];
    if (self) {
        const uint8_t *mKey = (const uint8_t *)[keyMaterial bytes];
        const uint8_t *mSalt = mKey + kSRTPMasterKeyLen;

        BOOL ok = ARDSRTPDeriveKey(mKey, mSalt, 0x00, _rtpEncKey, sizeof(_rtpEncKey)) &&
                  ARDSRTPDeriveKey(mKey, mSalt, 0x01, _rtpAuthKey, sizeof(_rtpAuthKey)) &&
                  ARDSRTPDeriveKey(mKey, mSalt, 0x02, _rtpSalt, sizeof(_rtpSalt)) &&
                  ARDSRTPDeriveKey(mKey, mSalt, 0x03, _rtcpEncKey, sizeof(_rtcpEncKey)) &&
                  ARDSRTPDeriveKey(mKey, mSalt, 0x04, _rtcpAuthKey, sizeof(_rtcpAuthKey)) &&
                  ARDSRTPDeriveKey(mKey, mSalt, 0x05, _rtcpSalt, sizeof(_rtcpSalt));
        if (!ok) {
            return nil;
        }
    }
    return self;
}

- (void)dealloc
{
    OPENSSL_cleanse(_rtpEncKey, sizeof(_rtpEncKey));
    OPENSSL_cleanse(_rtpAuthKey, sizeof(_rtpAuthKey));
    OPENSSL_cleanse(_rtpSalt, sizeof(_rtpSalt));
    OPENSSL_cleanse(_rtcpEncKey, sizeof(_rtcpEncKey));
    OPENSSL_cleanse(_rtcpAuthKey, sizeof(_rtcpAuthKey));
    OPENSSL_cleanse(_rtcpSalt, sizeof(_rtcpSalt));
}

- (uint32_t)_estimateROCForSeq:(uint16_t)seq hasState:(BOOL)hasState highestSeq:(uint16_t)sL roc:(uint32_t)roc
{
    if (!hasState) return 0;
    if (sL < 32768) {
        if ((int32_t)seq - (int32_t)sL > 32768) {
            return (roc > 0) ? (roc - 1) : 0;
        }
        return roc;
    } else {
        if ((int32_t)sL - (int32_t)seq > 32768) {
            return roc + 1;
        }
        return roc;
    }
}

- (void)_updateROCStateForSeq:(uint16_t)seq usedROC:(uint32_t)v
                     hasState:(BOOL *)hasState highestSeq:(uint16_t *)sL roc:(uint32_t *)roc
{
    if (!*hasState) {
        *hasState = YES;
        *sL = seq;
        *roc = v;
        return;
    }
    if (v == *roc) {
        if (seq > *sL) *sL = seq;
    } else if (v == *roc + 1) {
        *roc = v;
        *sL = seq;
    }
}

- (void)_buildRTPIV:(uint8_t[16])iv ssrc:(const uint8_t[4])ssrcBE roc:(uint32_t)roc seq:(uint16_t)seq
{
    memcpy(iv, _rtpSalt, 14);
    iv[4] ^= ssrcBE[0];
    iv[5] ^= ssrcBE[1];
    iv[6] ^= ssrcBE[2];
    iv[7] ^= ssrcBE[3];
    iv[8]  ^= (uint8_t)((roc >> 24) & 0xFF);
    iv[9]  ^= (uint8_t)((roc >> 16) & 0xFF);
    iv[10] ^= (uint8_t)((roc >> 8) & 0xFF);
    iv[11] ^= (uint8_t)(roc & 0xFF);
    iv[12] ^= (uint8_t)((seq >> 8) & 0xFF);
    iv[13] ^= (uint8_t)(seq & 0xFF);
    iv[14] = 0;
    iv[15] = 0;
}

- (void)_buildRTCPIV:(uint8_t[16])iv ssrc:(const uint8_t[4])ssrcBE index:(uint32_t)idx31
{
    memcpy(iv, _rtcpSalt, 14);
    iv[4]  ^= ssrcBE[0];
    iv[5]  ^= ssrcBE[1];
    iv[6]  ^= ssrcBE[2];
    iv[7]  ^= ssrcBE[3];
    iv[10] ^= (uint8_t)((idx31 >> 24) & 0xFF);
    iv[11] ^= (uint8_t)((idx31 >> 16) & 0xFF);
    iv[12] ^= (uint8_t)((idx31 >> 8) & 0xFF);
    iv[13] ^= (uint8_t)(idx31 & 0xFF);
    iv[14] = 0;
    iv[15] = 0;
}

- (BOOL)_computeRTPAuthTag:(uint8_t[10])outTag packet:(const uint8_t *)pkt len:(NSUInteger)len roc:(uint32_t)roc
{
    uint32_t rocBE = CFSwapInt32HostToBig(roc);
    uint8_t full[CC_SHA1_DIGEST_LENGTH];
    CCHmacContext hctx;
    CCHmacInit(&hctx, kCCHmacAlgSHA1, _rtpAuthKey, kSRTPAuthKeyLen);
    CCHmacUpdate(&hctx, pkt, len);
    CCHmacUpdate(&hctx, &rocBE, 4);
    CCHmacFinal(&hctx, full);
    memcpy(outTag, full, kSRTPAuthTagLen);
    return YES;
}

- (BOOL)_computeRTCPAuthTag:(uint8_t[10])outTag data:(const uint8_t *)data len:(NSUInteger)len
{
    uint8_t full[CC_SHA1_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA1, _rtcpAuthKey, kSRTPAuthKeyLen, data, len, full);
    memcpy(outTag, full, kSRTPAuthTagLen);
    return YES;
}

- (nullable NSData *)unprotectRTPPacket:(NSData *)srtpPacket error:(NSError * _Nullable * _Nullable)error
{
    NSUInteger totalLen = [srtpPacket length];
    if (totalLen < 12 + kSRTPAuthTagLen) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:1 userInfo:@{NSLocalizedDescriptionKey: @"SRTP packet too short"}];
        return nil;
    }
    const uint8_t *b = (const uint8_t *)[srtpPacket bytes];
    NSUInteger rtpLen = totalLen - kSRTPAuthTagLen;
    NSUInteger hdrLen = ARDRTPHeaderLength(b, rtpLen);
    if (hdrLen == NSNotFound) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:2 userInfo:@{NSLocalizedDescriptionKey: @"Malformed RTP header"}];
        return nil;
    }

    uint16_t seq = (uint16_t)(((uint16_t)b[2] << 8) | (uint16_t)b[3]);
    uint32_t roc = [self _estimateROCForSeq:seq hasState:_hasInboundRTP highestSeq:_inboundHighestSeq roc:_inboundROC];

    uint8_t expectedTag[kSRTPAuthTagLen];
    if (![self _computeRTPAuthTag:expectedTag packet:b len:rtpLen roc:roc] ||
        CRYPTO_memcmp(expectedTag, b + rtpLen, kSRTPAuthTagLen) != 0) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:3 userInfo:@{NSLocalizedDescriptionKey: @"SRTP authentication failed"}];
        return nil;
    }

    NSMutableData *out = [NSMutableData dataWithLength:rtpLen];
    uint8_t *dst = (uint8_t *)[out mutableBytes];
    memcpy(dst, b, hdrLen);

    NSUInteger payloadLen = rtpLen - hdrLen;
    if (payloadLen > 0) {
        uint8_t iv[16];
        [self _buildRTPIV:iv ssrc:(b + 8) roc:roc seq:seq];
        if (!ARDSRTPAES256CTR(_rtpEncKey, iv, b + hdrLen, payloadLen, dst + hdrLen)) {
            if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:4 userInfo:@{NSLocalizedDescriptionKey: @"SRTP decrypt failed"}];
            return nil;
        }
    }

    [self _updateROCStateForSeq:seq usedROC:roc hasState:&_hasInboundRTP highestSeq:&_inboundHighestSeq roc:&_inboundROC];
    return out;
}

- (nullable NSData *)protectRTPPacket:(NSData *)rtpPacket error:(NSError * _Nullable * _Nullable)error
{
    NSUInteger rtpLen = [rtpPacket length];
    const uint8_t *b = (const uint8_t *)[rtpPacket bytes];
    NSUInteger hdrLen = ARDRTPHeaderLength(b, rtpLen);
    if (hdrLen == NSNotFound) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:5 userInfo:@{NSLocalizedDescriptionKey: @"Malformed RTP packet"}];
        return nil;
    }

    uint16_t seq = (uint16_t)(((uint16_t)b[2] << 8) | (uint16_t)b[3]);
    uint32_t roc = [self _estimateROCForSeq:seq hasState:_hasOutboundRTP highestSeq:_outboundHighestSeq roc:_outboundROC];

    NSMutableData *out = [NSMutableData dataWithLength:rtpLen + kSRTPAuthTagLen];
    uint8_t *dst = (uint8_t *)[out mutableBytes];
    memcpy(dst, b, hdrLen);

    NSUInteger payloadLen = rtpLen - hdrLen;
    if (payloadLen > 0) {
        uint8_t iv[16];
        [self _buildRTPIV:iv ssrc:(b + 8) roc:roc seq:seq];
        if (!ARDSRTPAES256CTR(_rtpEncKey, iv, b + hdrLen, payloadLen, dst + hdrLen)) {
            if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:6 userInfo:@{NSLocalizedDescriptionKey: @"SRTP encrypt failed"}];
            return nil;
        }
    }

    if (![self _computeRTPAuthTag:(dst + rtpLen) packet:dst len:rtpLen roc:roc]) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:7 userInfo:@{NSLocalizedDescriptionKey: @"SRTP HMAC failed"}];
        return nil;
    }

    [self _updateROCStateForSeq:seq usedROC:roc hasState:&_hasOutboundRTP highestSeq:&_outboundHighestSeq roc:&_outboundROC];
    return out;
}

- (nullable NSData *)unprotectRTCPPacket:(NSData *)srtcpPacket error:(NSError * _Nullable * _Nullable)error
{
    NSUInteger totalLen = [srtcpPacket length];
    if (totalLen < 8 + 4 + kSRTPAuthTagLen) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:8 userInfo:@{NSLocalizedDescriptionKey: @"SRTCP packet too short"}];
        return nil;
    }
    const uint8_t *b = (const uint8_t *)[srtcpPacket bytes];
    NSUInteger authPortionLen = totalLen - kSRTPAuthTagLen;
    NSUInteger rtcpLen = authPortionLen - 4;

    uint8_t expectedTag[kSRTPAuthTagLen];
    if (![self _computeRTCPAuthTag:expectedTag data:b len:authPortionLen] ||
        CRYPTO_memcmp(expectedTag, b + authPortionLen, kSRTPAuthTagLen) != 0) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:9 userInfo:@{NSLocalizedDescriptionKey: @"SRTCP authentication failed"}];
        return nil;
    }

    uint32_t rawIndex = 0;
    memcpy(&rawIndex, b + rtcpLen, 4);
    rawIndex = CFSwapInt32BigToHost(rawIndex);
    BOOL encrypted = (rawIndex & 0x80000000u) != 0;
    uint32_t idx31 = rawIndex & 0x7FFFFFFFu;

    NSMutableData *out = [NSMutableData dataWithLength:rtcpLen];
    uint8_t *dst = (uint8_t *)[out mutableBytes];
    memcpy(dst, b, 8);
    NSUInteger bodyLen = rtcpLen - 8;
    if (bodyLen > 0) {
        if (encrypted) {
            uint8_t iv[16];
            [self _buildRTCPIV:iv ssrc:(b + 4) index:idx31];
            if (!ARDSRTPAES256CTR(_rtcpEncKey, iv, b + 8, bodyLen, dst + 8)) {
                if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:10 userInfo:@{NSLocalizedDescriptionKey: @"SRTCP decrypt failed"}];
                return nil;
            }
        } else {
            memcpy(dst + 8, b + 8, bodyLen);
        }
    }
    return out;
}

- (nullable NSData *)protectRTCPPacket:(NSData *)rtcpPacket error:(NSError * _Nullable * _Nullable)error
{
    NSUInteger rtcpLen = [rtcpPacket length];
    if (rtcpLen < 8) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:11 userInfo:@{NSLocalizedDescriptionKey: @"RTCP packet too short"}];
        return nil;
    }
    const uint8_t *b = (const uint8_t *)[rtcpPacket bytes];
    uint32_t idx31 = _outboundSRTCPIndex & 0x7FFFFFFFu;
    _outboundSRTCPIndex = (idx31 + 1) & 0x7FFFFFFFu;

    NSMutableData *out = [NSMutableData dataWithLength:rtcpLen + 4 + kSRTPAuthTagLen];
    uint8_t *dst = (uint8_t *)[out mutableBytes];
    memcpy(dst, b, 8);

    NSUInteger bodyLen = rtcpLen - 8;
    if (bodyLen > 0) {
        uint8_t iv[16];
        [self _buildRTCPIV:iv ssrc:(b + 4) index:idx31];
        if (!ARDSRTPAES256CTR(_rtcpEncKey, iv, b + 8, bodyLen, dst + 8)) {
            if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:12 userInfo:@{NSLocalizedDescriptionKey: @"SRTCP encrypt failed"}];
            return nil;
        }
    }

    uint32_t eIndexBE = CFSwapInt32HostToBig(0x80000000u | idx31);
    memcpy(dst + rtcpLen, &eIndexBE, 4);

    if (![self _computeRTCPAuthTag:(dst + rtcpLen + 4) data:dst len:(rtcpLen + 4)]) {
        if (error) *error = [NSError errorWithDomain:kARDSRTPErrorDomain code:13 userInfo:@{NSLocalizedDescriptionKey: @"SRTCP HMAC failed"}];
        return nil;
    }
    return out;
}

@end
