//
//  ARDRecordLayer.m
//  Chicken Fork
//
//  Apple RFB 003.889 encrypted record layer (AES-128-CBC + SHA-1 integrity).
//
//  Record geometry:
//    u16_be ciphertext_len
//    AES-128-CBC( u16_be body_len || body || zero_filler || SHA1(u32_be seq || everything before it) )
//

#import "ARDRecordLayer.h"
#import <CommonCrypto/CommonCryptor.h>
#import <CommonCrypto/CommonDigest.h>
#import <openssl/crypto.h>

const NSUInteger kARDRecordRekeyBodyLength = 36;
static const NSUInteger kARDRecordBlockSize = kCCBlockSizeAES128; // 16
static const NSUInteger kARDRecordTrailerSize = CC_SHA1_DIGEST_LENGTH; // 20
static const NSUInteger kARDRecordBodyLenFieldSize = 2;
static const NSUInteger kARDRecordMaxCiphertext = (65535 / 16) * 16; // 65520
const NSUInteger kARDRecordMaxBodyLength = kARDRecordMaxCiphertext - kARDRecordBodyLenFieldSize - kARDRecordTrailerSize; // 65498
static const NSUInteger kARDRecordMinCiphertext = 32; // 2 + 10 filler + 20 trailer

static NSString * const kARDRecordLayerErrorDomain = @"ARDRecordLayerErrorDomain";

static inline NSUInteger ARDRecordFillerLength(NSUInteger bodyLength)
{
    return (kARDRecordBlockSize - ((kARDRecordBodyLenFieldSize + bodyLength + kARDRecordTrailerSize) % kARDRecordBlockSize)) % kARDRecordBlockSize;
}

static void ARDRecordComputeTrailer(uint32_t seq, const uint8_t *coveredBytes, NSUInteger coveredLength, uint8_t outDigest[CC_SHA1_DIGEST_LENGTH])
{
    uint32_t seqBE = CFSwapInt32HostToBig(seq);
    CC_SHA1_CTX ctx;
    CC_SHA1_Init(&ctx);
    CC_SHA1_Update(&ctx, &seqBE, (CC_LONG)sizeof(seqBE));
    CC_SHA1_Update(&ctx, coveredBytes, (CC_LONG)coveredLength);
    CC_SHA1_Final(outDigest, &ctx);
}

@implementation ARDRecordLayer {
    CCCryptorRef _txCryptor;
    CCCryptorRef _rxCryptor;
    uint32_t _txSeq;
    uint32_t _rxSeq;
    NSMutableData *_rxCipherBuffer;
    BOOL _keysInstalled;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _rxCipherBuffer = [[NSMutableData alloc] init];
    }
    return self;
}

- (void)dealloc
{
    [self _releaseCryptors];
}

- (void)_releaseCryptors
{
    if (_txCryptor) {
        CCCryptorRelease(_txCryptor);
        _txCryptor = NULL;
    }
    if (_rxCryptor) {
        CCCryptorRelease(_rxCryptor);
        _rxCryptor = NULL;
    }
    _keysInstalled = NO;
}

- (BOOL)installRekeyPayload:(NSData *)rekeyPayload
                   loginKey:(NSData *)loginKey
                      error:(NSError * _Nullable * _Nullable)error
{
    if ([rekeyPayload length] != kARDRecordRekeyBodyLength) {
        if (error) {
            *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                         code:1
                                     userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Invalid ARD rekey payload length: %lu", (unsigned long)[rekeyPayload length]]}];
        }
        return NO;
    }
    if ([loginKey length] != kCCKeySizeAES128) {
        if (error) {
            *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                         code:2
                                     userInfo:@{NSLocalizedDescriptionKey: @"Invalid ARD login key length"}];
        }
        return NO;
    }

    const uint8_t *bytes = (const uint8_t *)[rekeyPayload bytes];
    uint32_t rawGen = 0;
    memcpy(&rawGen, bytes, sizeof(rawGen));
    uint32_t generation = CFSwapInt32BigToHost(rawGen);

    uint8_t sessionKey[kCCKeySizeAES128];
    uint8_t initialIV[kCCBlockSizeAES128];
    size_t outLen = 0;

    CCCryptorStatus stKey = CCCrypt(kCCDecrypt,
                                    kCCAlgorithmAES,
                                    kCCOptionECBMode,
                                    [loginKey bytes],
                                    kCCKeySizeAES128,
                                    NULL,
                                    bytes + 4,
                                    kCCKeySizeAES128,
                                    sessionKey,
                                    sizeof(sessionKey),
                                    &outLen);
    CCCryptorStatus stIV = CCCrypt(kCCDecrypt,
                                   kCCAlgorithmAES,
                                   kCCOptionECBMode,
                                   [loginKey bytes],
                                   kCCKeySizeAES128,
                                   NULL,
                                   bytes + 20,
                                   kCCBlockSizeAES128,
                                   initialIV,
                                   sizeof(initialIV),
                                   &outLen);

    if (stKey != kCCSuccess || stIV != kCCSuccess) {
        OPENSSL_cleanse(sessionKey, sizeof(sessionKey));
        OPENSSL_cleanse(initialIV, sizeof(initialIV));
        if (error) {
            *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                         code:3
                                     userInfo:@{NSLocalizedDescriptionKey: @"Failed to unwrap ARD rekey material"}];
        }
        return NO;
    }

    [self _releaseCryptors];

    CCCryptorStatus stTx = CCCryptorCreate(kCCEncrypt, kCCAlgorithmAES, 0, sessionKey, sizeof(sessionKey), initialIV, &_txCryptor);
    CCCryptorStatus stRx = CCCryptorCreate(kCCDecrypt, kCCAlgorithmAES, 0, sessionKey, sizeof(sessionKey), initialIV, &_rxCryptor);

    OPENSSL_cleanse(sessionKey, sizeof(sessionKey));
    OPENSSL_cleanse(initialIV, sizeof(initialIV));

    if (stTx != kCCSuccess || stRx != kCCSuccess) {
        [self _releaseCryptors];
        if (error) {
            *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                         code:4
                                     userInfo:@{NSLocalizedDescriptionKey: @"Failed to create ARD AES-128-CBC stream cryptors"}];
        }
        return NO;
    }

    _generation = generation;
    _txSeq = 0;
    _rxSeq = 0;
    _keysInstalled = YES;
    return YES;
}

- (void)activateInbound
{
    if (_keysInstalled) {
        _inboundActive = YES;
    }
}

- (void)activateOutbound
{
    if (_keysInstalled) {
        _outboundActive = YES;
    }
}

- (nullable NSData *)sealPlaintextBytes:(const uint8_t *)bytes
                                 length:(NSUInteger)length
                                  error:(NSError * _Nullable * _Nullable)error
{
    if (!_keysInstalled || !_txCryptor) {
        if (error) {
            *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                         code:5
                                     userInfo:@{NSLocalizedDescriptionKey: @"ARDRecordLayer outbound cipher not initialized"}];
        }
        return nil;
    }

    NSMutableData *output = [NSMutableData dataWithCapacity:length + 64];
    NSUInteger offset = 0;

    do {
        NSUInteger chunkLen = MIN(kARDRecordMaxBodyLength, length - offset);
        NSUInteger fillerLen = ARDRecordFillerLength(chunkLen);
        NSUInteger coveredLen = kARDRecordBodyLenFieldSize + chunkLen + fillerLen;
        NSUInteger plainLen = coveredLen + kARDRecordTrailerSize;

        NSMutableData *plain = [NSMutableData dataWithLength:plainLen];
        uint8_t *p = (uint8_t *)[plain mutableBytes];
        p[0] = (uint8_t)((chunkLen >> 8) & 0xFF);
        p[1] = (uint8_t)(chunkLen & 0xFF);
        if (chunkLen > 0) {
            memcpy(p + 2, bytes + offset, chunkLen);
        }
        // filler bytes are already zeroed by dataWithLength:
        ARDRecordComputeTrailer(_txSeq, p, coveredLen, p + coveredLen);
        _txSeq += 1;

        NSMutableData *cipher = [NSMutableData dataWithLength:plainLen];
        size_t outMoved = 0;
        CCCryptorStatus st = CCCryptorUpdate(_txCryptor, p, plainLen, [cipher mutableBytes], plainLen, &outMoved);
        OPENSSL_cleanse(p, plainLen);

        if (st != kCCSuccess || outMoved != plainLen) {
            if (error) {
                *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                             code:6
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"ARDRecordLayer encrypt failed (%d)", (int)st]}];
            }
            return nil;
        }

        uint8_t lenPrefix[2];
        lenPrefix[0] = (uint8_t)((plainLen >> 8) & 0xFF);
        lenPrefix[1] = (uint8_t)(plainLen & 0xFF);
        [output appendBytes:lenPrefix length:2];
        [output appendData:cipher];

        offset += chunkLen;
    } while (offset < length);

    return output;
}

- (nullable NSData *)openCiphertextBytes:(const uint8_t *)bytes
                                  length:(NSUInteger)length
                                   error:(NSError * _Nullable * _Nullable)error
{
    if (!_keysInstalled || !_rxCryptor) {
        if (error) {
            *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                         code:7
                                     userInfo:@{NSLocalizedDescriptionKey: @"ARDRecordLayer inbound cipher not initialized"}];
        }
        return nil;
    }

    if (length > 0) {
        [_rxCipherBuffer appendBytes:bytes length:length];
    }

    NSMutableData *plaintextOut = [NSMutableData data];
    NSUInteger consumed = 0;
    const uint8_t *buf = (const uint8_t *)[_rxCipherBuffer bytes];
    NSUInteger avail = [_rxCipherBuffer length];

    while (avail - consumed >= 2) {
        NSUInteger cipherLen = ((NSUInteger)buf[consumed] << 8) | (NSUInteger)buf[consumed + 1];
        if ((cipherLen % kARDRecordBlockSize) != 0 || cipherLen < kARDRecordMinCiphertext) {
            if (error) {
                *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                             code:8
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"Misframed ARD record length: %lu", (unsigned long)cipherLen]}];
            }
            return nil;
        }
        if (avail - consumed < 2 + cipherLen) {
            break; // Wait for rest of record
        }

        const uint8_t *cipherPtr = buf + consumed + 2;
        NSMutableData *clear = [NSMutableData dataWithLength:cipherLen];
        uint8_t *c = (uint8_t *)[clear mutableBytes];
        size_t outMoved = 0;
        CCCryptorStatus st = CCCryptorUpdate(_rxCryptor, cipherPtr, cipherLen, c, cipherLen, &outMoved);
        if (st != kCCSuccess || outMoved != cipherLen) {
            OPENSSL_cleanse(c, cipherLen);
            if (error) {
                *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                             code:9
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"ARDRecordLayer decrypt failed (%d)", (int)st]}];
            }
            return nil;
        }

        uint32_t currentSeq = _rxSeq;
        _rxSeq += 1;

        NSUInteger coveredLen = cipherLen - kARDRecordTrailerSize;
        NSUInteger bodyLen = ((NSUInteger)c[0] << 8) | (NSUInteger)c[1];
        if (bodyLen > coveredLen - kARDRecordBodyLenFieldSize) {
            OPENSSL_cleanse(c, cipherLen);
            if (error) {
                *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                             code:10
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"ARD record body length out of range at seq %u", currentSeq]}];
            }
            return nil;
        }

        uint8_t expected[CC_SHA1_DIGEST_LENGTH];
        ARDRecordComputeTrailer(currentSeq, c, coveredLen, expected);
        uint8_t diff = 0;
        for (NSUInteger i = 0; i < CC_SHA1_DIGEST_LENGTH; i++) {
            diff |= (uint8_t)(expected[i] ^ c[coveredLen + i]);
        }
        if (diff != 0) {
            OPENSSL_cleanse(c, cipherLen);
            if (error) {
                *error = [NSError errorWithDomain:kARDRecordLayerErrorDomain
                                             code:11
                                         userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"ARD record integrity failure at seq %u", currentSeq]}];
            }
            return nil;
        }

        if (bodyLen > 0) {
            [plaintextOut appendBytes:(c + 2) length:bodyLen];
        }
        OPENSSL_cleanse(c, cipherLen);
        consumed += 2 + cipherLen;
    }

    if (consumed > 0) {
        [_rxCipherBuffer replaceBytesInRange:NSMakeRange(0, consumed) withBytes:NULL length:0];
    }

    return plaintextOut;
}

@end
