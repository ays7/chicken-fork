//
//  ARDSRTPContext.h
//  Chicken Fork
//
//  RFC 3711 SRTP / SRTCP context implementing AES_CM_256_HMAC_SHA1_80.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ARDSRTPContext : NSObject

/// Initializes with a 46-byte master key material (32-byte AES-256 key || 14-byte salt).
- (nullable instancetype)initWithMasterKeyAndSalt:(NSData *)keyMaterial;

/// Verifies HMAC-SHA1-80 and decrypts an incoming SRTP packet, returning the plaintext RTP packet.
- (nullable NSData *)unprotectRTPPacket:(NSData *)srtpPacket
                                  error:(NSError * _Nullable * _Nullable)error;

/// Verifies HMAC-SHA1-80 and decrypts an incoming SRTCP packet, returning the plaintext RTCP packet.
- (nullable NSData *)unprotectRTCPPacket:(NSData *)srtcpPacket
                                   error:(NSError * _Nullable * _Nullable)error;

/// Encrypts and authenticates an outgoing RTCP packet into an SRTCP datagram.
- (nullable NSData *)protectRTCPPacket:(NSData *)rtcpPacket
                                 error:(NSError * _Nullable * _Nullable)error;

/// Encrypts and authenticates an outgoing RTP packet (primarily for unit tests).
- (nullable NSData *)protectRTPPacket:(NSData *)rtpPacket
                                error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
