//
//  ProtectedSecret.m
//  Chicken Fork
//
//  In-memory AES-256-CTR obfuscated secret container.
//

#import "ProtectedSecret.h"
#import <CommonCrypto/CommonCryptor.h>
#import <Security/SecRandom.h>
#import <stdlib.h>
#import <string.h>

static const uint8_t *ProtectedSecretProcessKey(void)
{
    static uint8_t sProcessKey[kCCKeySizeAES256];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        int rc = SecRandomCopyBytes(kSecRandomDefault, sizeof(sProcessKey), sProcessKey);
        if (rc != errSecSuccess) {
            arc4random_buf(sProcessKey, sizeof(sProcessKey));
        }
    });
    return sProcessKey;
}

static BOOL ProtectedSecretApplyCTR(const uint8_t *input,
                                    uint8_t *output,
                                    size_t length,
                                    const uint8_t *iv,
                                    CCOperation op)
{
    if (length == 0) {
        return YES;
    }

    CCCryptorRef cryptor = NULL;
    CCCryptorStatus status = CCCryptorCreateWithMode(op,
                                                     kCCModeCTR,
                                                     kCCAlgorithmAES,
                                                     ccNoPadding,
                                                     iv,
                                                     ProtectedSecretProcessKey(),
                                                     kCCKeySizeAES256,
                                                     NULL,
                                                     0,
                                                     0,
                                                     kCCModeOptionCTR_BE,
                                                     &cryptor);
    if (status != kCCSuccess || cryptor == NULL) {
        return NO;
    }

    size_t moved = 0;
    status = CCCryptorUpdate(cryptor, input, length, output, length, &moved);
    CCCryptorRelease(cryptor);
    return (status == kCCSuccess && moved == length);
}

@implementation ProtectedSecret {
    NSMutableData *_iv;
    NSMutableData *_ciphertext;
}

- (instancetype)initWithRawBytes:(nullable const uint8_t *)bytes length:(size_t)length
{
    self = [super init];
    if (!self) {
        return nil;
    }

    _iv = [NSMutableData dataWithLength:kCCBlockSizeAES128];
    if (SecRandomCopyBytes(kSecRandomDefault, kCCBlockSizeAES128, [_iv mutableBytes]) != errSecSuccess) {
        arc4random_buf([_iv mutableBytes], kCCBlockSizeAES128);
    }

    if (length > 0 && bytes != NULL) {
        _ciphertext = [NSMutableData dataWithLength:length];
        if (!ProtectedSecretApplyCTR(bytes, [_ciphertext mutableBytes], length, [_iv bytes], kCCEncrypt)) {
            [self clear];
            return nil;
        }
    } else {
        _ciphertext = [NSMutableData data];
    }

    return self;
}

+ (nullable instancetype)secretWithString:(nullable NSString *)plaintext
{
    if (plaintext == nil) {
        return nil;
    }
    NSUInteger utf8Len = [plaintext lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
    if (utf8Len == 0) {
        return [[self alloc] initWithRawBytes:NULL length:0];
    }

    size_t bufSize = (size_t)utf8Len + 1;
    char *buf = (char *)malloc(bufSize);
    if (buf == NULL) {
        return nil;
    }

    NSUInteger usedLen = 0;
    BOOL ok = [plaintext getBytes:buf
                        maxLength:utf8Len
                       usedLength:&usedLen
                         encoding:NSUTF8StringEncoding
                          options:0
                            range:NSMakeRange(0, [plaintext length])
                   remainingRange:NULL];
    ProtectedSecret *secret = nil;
    if (ok) {
        secret = [[self alloc] initWithRawBytes:(const uint8_t *)buf length:(size_t)usedLen];
    }
    memset_s(buf, bufSize, 0, bufSize);
    free(buf);
    return secret;
}

+ (nullable instancetype)secretWithUTF8Bytes:(nullable const char *)bytes length:(size_t)length
{
    if (bytes == NULL && length > 0) {
        return nil;
    }
    return [[self alloc] initWithRawBytes:(const uint8_t *)bytes length:length];
}

+ (nullable instancetype)secretWithData:(nullable NSData *)data
{
    if (data == nil) {
        return nil;
    }
    return [[self alloc] initWithRawBytes:(const uint8_t *)[data bytes] length:(size_t)[data length]];
}

+ (instancetype)emptySecret
{
    return [[self alloc] initWithRawBytes:NULL length:0];
}

- (BOOL)isEmpty
{
    @synchronized(self) {
        return (_ciphertext == nil || [_ciphertext length] == 0);
    }
}

- (void)withBytes:(void (^)(const uint8_t *bytes, size_t length))block
{
    if (!block) {
        return;
    }

    size_t length = 0;
    uint8_t ivCopy[kCCBlockSizeAES128];
    uint8_t *plaintext = NULL;

    @synchronized(self) {
        length = (size_t)[_ciphertext length];
        if (length == 0 || [_iv length] != kCCBlockSizeAES128) {
            uint8_t emptyByte = 0;
            block(&emptyByte, 0);
            return;
        }

        memcpy(ivCopy, [_iv bytes], kCCBlockSizeAES128);
        plaintext = (uint8_t *)malloc(length);
        if (plaintext == NULL) {
            memset_s(ivCopy, sizeof(ivCopy), 0, sizeof(ivCopy));
            uint8_t emptyByte = 0;
            block(&emptyByte, 0);
            return;
        }

        if (!ProtectedSecretApplyCTR([_ciphertext bytes], plaintext, length, ivCopy, kCCDecrypt)) {
            memset_s(plaintext, length, 0, length);
            free(plaintext);
            memset_s(ivCopy, sizeof(ivCopy), 0, sizeof(ivCopy));
            uint8_t emptyByte = 0;
            block(&emptyByte, 0);
            return;
        }
    }

    memset_s(ivCopy, sizeof(ivCopy), 0, sizeof(ivCopy));
    block(plaintext, length);
    memset_s(plaintext, length, 0, length);
    free(plaintext);
}

- (void)withUTF8Bytes:(void (^)(const char *utf8String, size_t length))block
{
    if (!block) {
        return;
    }

    size_t length = 0;
    uint8_t ivCopy[kCCBlockSizeAES128];
    char *plaintext = NULL;

    @synchronized(self) {
        length = (size_t)[_ciphertext length];
        if (length == 0 || [_iv length] != kCCBlockSizeAES128) {
            block("", 0);
            return;
        }

        memcpy(ivCopy, [_iv bytes], kCCBlockSizeAES128);
        plaintext = (char *)malloc(length + 1);
        if (plaintext == NULL) {
            memset_s(ivCopy, sizeof(ivCopy), 0, sizeof(ivCopy));
            block("", 0);
            return;
        }

        if (!ProtectedSecretApplyCTR([_ciphertext bytes], (uint8_t *)plaintext, length, ivCopy, kCCDecrypt)) {
            memset_s(plaintext, length + 1, 0, length + 1);
            free(plaintext);
            memset_s(ivCopy, sizeof(ivCopy), 0, sizeof(ivCopy));
            block("", 0);
            return;
        }
        plaintext[length] = '\0';
    }

    memset_s(ivCopy, sizeof(ivCopy), 0, sizeof(ivCopy));
    block(plaintext, length);
    memset_s(plaintext, length + 1, 0, length + 1);
    free(plaintext);
}

- (void)withString:(void (^)(NSString *plaintext))block
{
    if (!block) {
        return;
    }

    [self withUTF8Bytes:^(const char *utf8String, size_t length) {
        @autoreleasepool {
            NSString *str = (length > 0)
                ? [[NSString alloc] initWithBytes:utf8String length:length encoding:NSUTF8StringEncoding]
                : @"";
            block(str ?: @"");
        }
    }];
}

- (void)clear
{
    @synchronized(self) {
        if (_ciphertext && [_ciphertext length] > 0) {
            memset_s([_ciphertext mutableBytes], [_ciphertext length], 0, [_ciphertext length]);
            [_ciphertext setLength:0];
        }
        if (_iv && [_iv length] > 0) {
            memset_s([_iv mutableBytes], [_iv length], 0, [_iv length]);
            [_iv setLength:0];
        }
    }
}

- (void)dealloc
{
    [self clear];
}

- (id)copyWithZone:(nullable NSZone *)zone
{
    __block ProtectedSecret *copy = nil;
    [self withBytes:^(const uint8_t *bytes, size_t length) {
        copy = [[[self class] allocWithZone:zone] initWithRawBytes:bytes length:length];
    }];
    return copy ?: [[[self class] allocWithZone:zone] initWithRawBytes:NULL length:0];
}

- (NSString *)description
{
    return @"<ProtectedSecret: redacted>";
}

- (NSString *)debugDescription
{
    return @"<ProtectedSecret: redacted>";
}

@end
