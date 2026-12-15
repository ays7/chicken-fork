//
//  ARDMediaNegotiation.h
//  Chicken Fork
//
//  Apple RFB 003.889 High Performance media-stream negotiation:
//  0x3f2 MediaReply parser (ports, answer, failure) and 0x1c MediaOffer builder.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXPORT const NSUInteger kARDMediaKeyLength; // 46 bytes (32B AES-256 key + 14B salt)

typedef NS_ENUM(uint8_t, ARDMediaVideoCodec) {
    ARDMediaVideoCodecHEVC = 100,
    ARDMediaVideoCodecH264 = 123,
};

typedef NS_ENUM(uint8_t, ARDMediaBandwidthProfile) {
    ARDMediaBandwidthProfileConstrained = 5, // 0.33 - 6 Mbit/s
    ARDMediaBandwidthProfileFull        = 7, // 20 - 60 Mbit/s
};

typedef NS_OPTIONS(uint32_t, ARDMediaOfferFlags) {
    ARDMediaOfferFlagSixtyFPS             = 0x01,
    ARDMediaOfferFlagSixtyFPSSecondStream = 0x02,
    ARDMediaOfferFlagOmitCursor           = 0x04,
};

typedef NS_ENUM(NSInteger, ARDMediaReplyKind) {
    ARDMediaReplyKindUnknown = 0,
    ARDMediaReplyKindPorts   = 1,
    ARDMediaReplyKindAnswer  = 2,
    ARDMediaReplyKindFailure = 3,
};

typedef NS_ENUM(NSInteger, ARDMediaFailureReason) {
    ARDMediaFailureReasonOther               = 0,
    ARDMediaFailureReasonHeldByAnotherViewer = 1,
    ARDMediaFailureReasonNoConfiguration     = 2,
};

@interface ARDMediaReply : NSObject

@property (nonatomic, readonly) ARDMediaReplyKind kind;
@property (nonatomic, readonly) uint16_t rawType;

// Valid when kind == ARDMediaReplyKindPorts
@property (nonatomic, readonly) uint16_t audioPort;
@property (nonatomic, readonly) uint16_t videoPort;
@property (nonatomic, readonly) BOOL hasSecondVideoPort;
@property (nonatomic, readonly) uint16_t secondVideoPort;
@property (nonatomic, readonly) BOOL videoIsHDR;

// Valid when kind == ARDMediaReplyKindAnswer
@property (nonatomic, readonly) NSUInteger answerVideoLegs;

// Valid when kind == ARDMediaReplyKindFailure
@property (nonatomic, readonly) ARDMediaFailureReason failureReason;
@property (nonatomic, readonly) uint32_t failureKind;
@property (nonatomic, readonly) uint32_t failureSubCode;

+ (nullable instancetype)replyWithPayloadData:(NSData *)payload;

@end

@interface ARDMediaLegKeys : NSObject

@property (nonatomic, readonly, copy) NSData *viewerToServerKey; // 46 bytes
@property (nonatomic, readonly, copy) NSData *serverToViewerKey; // 46 bytes

+ (nullable instancetype)randomLegKeys;
- (nullable instancetype)initWithViewerToServerKey:(NSData *)v2s
                                 serverToViewerKey:(NSData *)s2v;

@end

@interface ARDMediaOffer : NSObject

@property (nonatomic, strong) NSUUID *sessionID;
@property (nonatomic, assign) ARDMediaBandwidthProfile bandwidthProfile;
@property (nonatomic, assign) ARDMediaOfferFlags flags;
@property (nonatomic, assign) uint32_t audioSSRC;
@property (nonatomic, strong) ARDMediaLegKeys *audioKeys;
@property (nonatomic, assign) uint32_t videoSSRC;
@property (nonatomic, strong) ARDMediaLegKeys *videoKeys;
@property (nonatomic, assign) uint16_t videoWidth;
@property (nonatomic, assign) uint16_t videoHeight;
@property (nonatomic, assign) ARDMediaVideoCodec videoCodec;
@property (nonatomic, assign) NSUInteger tilesPerFrame;
@property (nonatomic, assign) BOOL offersHDR;

/// Builds the complete client message 0x1c (framed with type, pad, u16 body length).
- (nullable NSData *)encodedMessage;

@end

NS_ASSUME_NONNULL_END
