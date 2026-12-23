//
//  ARDAuthHelper.m
//  Chicken Fork
//
//  Fast ARD (Security Type 30) Diffie-Hellman authentication using OpenSSL BIGNUM.
//

#import "ARDAuthHelper.h"
#import "ProtectedSecret.h"
#import "debug.h"
#import <CommonCrypto/CommonCryptor.h>
#import <Security/SecRandom.h>
#import <openssl/bn.h>
#import <openssl/evp.h>

@implementation ARDAuthResult {
    NSMutableData *_mutableLoginKey;
}

- (instancetype)initWithClientPublicKey:(NSData *)clientPublicKey
                   encryptedCredentials:(NSData *)encryptedCredentials
                               loginKey:(NSData *)loginKey
{
    self = [super init];
    if (self) {
        _clientPublicKey = [clientPublicKey copy];
        _encryptedCredentials = [encryptedCredentials copy];
        _mutableLoginKey = [loginKey mutableCopy];
    }
    return self;
}

- (NSData *)loginKey
{
    return _mutableLoginKey;
}

- (void)dealloc
{
    if (_mutableLoginKey && [_mutableLoginKey length] > 0) {
        OPENSSL_cleanse([_mutableLoginKey mutableBytes], [_mutableLoginKey length]);
    }
}

@end

@implementation ARDAuthHelper

+ (nullable ARDAuthResult *)performDiffieHellmanWithGenerator:(NSData *)generator
                                                        prime:(NSData *)prime
                                                      peerKey:(NSData *)peerKey
                                                     username:(NSString *)username
                                               passwordSecret:(ProtectedSecret *)passwordSecret
{
    int keyLength = (int)[prime length];
    if (keyLength <= 0 || [generator length] == 0 || [peerKey length] == 0) {
        return nil;
    }

    DiagnosticLog(DiagnosticLogLevelBasic, @"ARDAuthHelper: Starting OpenSSL DH exchange (keyLength=%d bytes)...", keyLength);

    BN_CTX *ctx = BN_CTX_new();
    BIGNUM *bnPrime = BN_bin2bn([prime bytes], keyLength, NULL);
    BIGNUM *bnGen = BN_bin2bn([generator bytes], (int)[generator length], NULL);
    BIGNUM *bnPeer = BN_bin2bn([peerKey bytes], (int)[peerKey length], NULL);
    BIGNUM *bnPriv = BN_new();
    BIGNUM *bnPub = BN_new();
    BIGNUM *bnSecret = BN_new();

    if (!ctx || !bnPrime || !bnGen || !bnPeer || !bnPriv || !bnPub || !bnSecret) {
        BN_free(bnSecret);
        BN_free(bnPub);
        BN_free(bnPriv);
        BN_free(bnPeer);
        BN_free(bnGen);
        BN_free(bnPrime);
        BN_CTX_free(ctx);
        return nil;
    }

    // Generate non-zero private exponent < prime
    BOOL ok = NO;
    for (int attempt = 0; attempt < 1000; attempt++) {
        if (BN_rand_range(bnPriv, bnPrime) == 1 && !BN_is_zero(bnPriv)) {
            ok = YES;
            break;
        }
    }

    if (ok) {
        ok = (BN_mod_exp(bnPub, bnGen, bnPriv, bnPrime, ctx) == 1) &&
             (BN_mod_exp(bnSecret, bnPeer, bnPriv, bnPrime, ctx) == 1);
    }

    NSMutableData *pubData = nil;
    NSMutableData *secretData = nil;
    if (ok) {
        pubData = [NSMutableData dataWithLength:keyLength];
        secretData = [NSMutableData dataWithLength:keyLength];
        if (BN_bn2binpad(bnPub, [pubData mutableBytes], keyLength) != keyLength ||
            BN_bn2binpad(bnSecret, [secretData mutableBytes], keyLength) != keyLength) {
            ok = NO;
        }
    }

    BN_clear_free(bnSecret);
    BN_clear_free(bnPriv);
    BN_free(bnPub);
    BN_free(bnPeer);
    BN_free(bnGen);
    BN_free(bnPrime);
    BN_CTX_free(ctx);

    if (!ok) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDAuthHelper: OpenSSL DH calculation failed.");
        return nil;
    }

    // AES-128 key = MD5(shared_secret)
    unsigned char aesKey[16];
    unsigned int mdLen = 0;
    if (EVP_Digest([secretData bytes], [secretData length], aesKey, &mdLen, EVP_md5(), NULL) != 1 || mdLen != 16) {
        OPENSSL_cleanse([secretData mutableBytes], [secretData length]);
        return nil;
    }
    OPENSSL_cleanse([secretData mutableBytes], [secretData length]);

    NSData *loginKeyData = [NSData dataWithBytes:aesKey length:sizeof(aesKey)];
    OPENSSL_cleanse(aesKey, sizeof(aesKey));

    NSData *ciphertextData = [self encryptCredentialsBlockWithUsername:username
                                                        passwordSecret:passwordSecret
                                                              loginKey:loginKeyData];
    if (!ciphertextData) {
        return nil;
    }

    DiagnosticLog(DiagnosticLogLevelBasic, @"ARDAuthHelper: OpenSSL DH exchange completed.");
    return [[ARDAuthResult alloc] initWithClientPublicKey:pubData
                                     encryptedCredentials:ciphertextData
                                                 loginKey:loginKeyData];
}

+ (nullable NSData *)encryptCredentialsBlockWithUsername:(NSString *)username
                                          passwordSecret:(ProtectedSecret *)passwordSecret
                                                loginKey:(NSData *)loginKey
{
    if ([loginKey length] != kCCKeySizeAES128) {
        return nil;
    }

    // 128-byte credentials block: 64-byte username + 64-byte password, NUL-terminated, random-padded
    uint8_t creds[128];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(creds), creds) != errSecSuccess) {
        return nil;
    }

    NSCharacterSet *ws = [NSCharacterSet whitespaceAndNewlineCharacterSet];
    NSString *cleanUser = [username stringByTrimmingCharactersInSet:ws];
    NSData *userUtf8 = [cleanUser dataUsingEncoding:NSUTF8StringEncoding];
    size_t userLen = MIN((size_t)[userUtf8 length], (size_t)63);
    if (userLen > 0) memcpy(creds, [userUtf8 bytes], userLen);
    creds[userLen] = 0;

    __block uint8_t *credsPtr = creds;
    if (passwordSecret && ![passwordSecret isEmpty]) {
        [passwordSecret withString:^(NSString *plaintext) {
            NSString *cleanPass = [plaintext stringByTrimmingCharactersInSet:ws];
            NSData *passUtf8 = [cleanPass dataUsingEncoding:NSUTF8StringEncoding];
            size_t passLen = MIN((size_t)[passUtf8 length], (size_t)63);
            if (passLen > 0) memcpy(credsPtr + 64, [passUtf8 bytes], passLen);
            credsPtr[64 + passLen] = 0;
        }];
    } else {
        creds[64] = 0;
    }

    uint8_t ciphertext[128];
    size_t outLen = 0;
    CCCryptorStatus ccStatus = CCCrypt(kCCEncrypt,
                                       kCCAlgorithmAES,
                                       kCCOptionECBMode,
                                       [loginKey bytes],
                                       kCCKeySizeAES128,
                                       NULL,
                                       creds,
                                       sizeof(creds),
                                       ciphertext,
                                       sizeof(ciphertext),
                                       &outLen);
    OPENSSL_cleanse(creds, sizeof(creds));

    if (ccStatus != kCCSuccess || outLen != sizeof(ciphertext)) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDAuthHelper: AES-128-ECB encryption failed (%d).", (int)ccStatus);
        return nil;
    }

    return [NSData dataWithBytes:ciphertext length:sizeof(ciphertext)];
}

@end
