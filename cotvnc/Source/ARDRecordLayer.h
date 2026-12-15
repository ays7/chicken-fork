//
//  ARDRecordLayer.h
//  Chicken Fork
//
//  Apple RFB 003.889 encrypted record layer (AES-128-CBC + SHA-1 integrity).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const NSUInteger kARDRecordRekeyBodyLength;
FOUNDATION_EXPORT const NSUInteger kARDRecordMaxBodyLength;

@interface ARDRecordLayer : NSObject

@property (nonatomic, readonly, getter=isInboundActive) BOOL inboundActive;
@property (nonatomic, readonly, getter=isOutboundActive) BOOL outboundActive;
@property (nonatomic, readonly) uint32_t generation;

/// Unwraps the 36-byte 0x44f rekey payload using the 16-byte loginKey (MD5 of DH shared secret)
/// and installs fresh AES-128-CBC contexts for both directions. Does not flip inboundActive or
/// outboundActive until activateInbound / activateOutbound are called.
- (BOOL)installRekeyPayload:(NSData *)rekeyPayload
                   loginKey:(NSData *)loginKey
                      error:(NSError * _Nullable * _Nullable)error;

/// Activates inbound record decryption (call immediately upon completing the 0x44f rekey rect).
- (void)activateInbound;

/// Activates outbound record encryption (call immediately after writing SetEncryption Cmd 2).
- (void)activateOutbound;

/// Seals plaintext bytes into one or more framed records (max 65498 body bytes per record).
- (nullable NSData *)sealPlaintextBytes:(const uint8_t *)bytes
                                 length:(NSUInteger)length
                                  error:(NSError * _Nullable * _Nullable)error;

/// Feeds raw ciphertext bytes from the socket, returning all newly decrypted plaintext bytes.
/// Partial trailing records are buffered internally until the remaining bytes arrive.
/// Returns nil and sets *error on framing or SHA-1 integrity failure.
- (nullable NSData *)openCiphertextBytes:(const uint8_t *)bytes
                                  length:(NSUInteger)length
                                   error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
