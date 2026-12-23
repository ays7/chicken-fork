//
//  ProtectedSecret.h
//  Chicken Fork
//
//  In-memory AES-256-CTR obfuscated secret container using a per-process random
//  key and per-instance random IV, with scoped just-in-time de-obfuscation and
//  immediate memset_s() scrubbing.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ProtectedSecret : NSObject <NSCopying>

+ (nullable instancetype)secretWithString:(nullable NSString *)plaintext;
+ (nullable instancetype)secretWithUTF8Bytes:(nullable const char *)bytes length:(size_t)length;
+ (nullable instancetype)secretWithData:(nullable NSData *)data;
+ (instancetype)emptySecret;

@property (nonatomic, readonly, getter=isEmpty) BOOL empty;

/// Decrypts into a NUL-terminated UTF-8 buffer, invokes block, and immediately
/// scrubs the temporary buffer with memset_s().
- (void)withUTF8Bytes:(void (^)(const char *utf8String, size_t length))block;

/// Decrypts into raw bytes, invokes block, and immediately scrubs the temporary
/// buffer with memset_s().
- (void)withBytes:(void (^)(const uint8_t *bytes, size_t length))block;

/// Decrypts into a temporary NSString inside an @autoreleasepool, invokes block,
/// and scrubs the backing UTF-8 buffer immediately on return.
- (void)withString:(void (^)(NSString *plaintext))block;

/// Immediately scrubs ciphertext and IV in place.
- (void)clear;

@end

NS_ASSUME_NONNULL_END
