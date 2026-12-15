//
//  ARDVideoDepacketizer.h
//  Chicken Fork
//
//  RTP packet parser (with Apple 0x9301 MediaControlInfo extension) and
//  RFC 7798 HEVC / RFC 6184 H.264 video depacketizer.
//

#import <Foundation/Foundation.h>
#import "ARDMediaNegotiation.h"

NS_ASSUME_NONNULL_BEGIN

@interface ARDRTPPacket : NSObject

@property (nonatomic, readonly) uint8_t payloadType;
@property (nonatomic, readonly) BOOL marker;
@property (nonatomic, readonly) uint16_t sequence;
@property (nonatomic, readonly) uint32_t timestamp;
@property (nonatomic, readonly) uint32_t ssrc;
@property (nonatomic, readonly) BOOL wantsAcknowledgement;
@property (nonatomic, readonly) BOOL isRefresh;
@property (nonatomic, readonly) BOOL hasFramePacketCount;
@property (nonatomic, readonly) uint16_t framePacketCount;
@property (nonatomic, readonly, copy) NSData *payload;

+ (nullable instancetype)packetWithData:(NSData *)rtpData;

@end

@interface ARDAccessUnit : NSObject

@property (nonatomic, readonly) ARDMediaVideoCodec codec;
@property (nonatomic, readonly) uint32_t timestamp;
@property (nonatomic, readonly) uint32_t ssrc;
@property (nonatomic, readonly, copy) NSArray<NSData *> *nalUnits;
@property (nonatomic, readonly) BOOL isKeyframe;
@property (nonatomic, readonly) BOOL isRefresh;
@property (nonatomic, readonly) BOOL wantsAcknowledgement;

@end

typedef NS_ENUM(NSInteger, ARDDepacketizerResult) {
    ARDDepacketizerResultNone    = 0,
    ARDDepacketizerResultPicture = 1,
    ARDDepacketizerResultLoss    = 2,
};

@interface ARDVideoDepacketizer : NSObject

@property (nonatomic, readonly) ARDMediaVideoCodec codec;
@property (nonatomic, readonly) BOOL isWaitingForRestart;
@property (nonatomic, assign) BOOL acceptsRefresh;

- (instancetype)initWithCodec:(ARDMediaVideoCodec)codec;
- (void)reset;
- (void)requireKeyframe;
- (void)requireRestart;

/// Feeds an in-order RTP packet. If result == ARDDepacketizerResultPicture, *outUnit is populated.
- (ARDDepacketizerResult)pushPacket:(ARDRTPPacket *)packet
                         accessUnit:(ARDAccessUnit * _Nullable * _Nullable)outUnit;

@end

NS_ASSUME_NONNULL_END
