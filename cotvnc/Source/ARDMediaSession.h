//
//  ARDMediaSession.h
//  Chicken Fork
//
//  Coordinates UDP 5900 (audio) and UDP 5901 (video) SRTP/SRTCP streams,
//  VideoToolbox HEVC/H.264 decoding, AudioToolbox AAC-ELD playback,
//  1 Hz RTCP/RCTL feedback, PLI/LTR loss recovery, and UDP startup watchdog.
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "ARDMediaNegotiation.h"

NS_ASSUME_NONNULL_BEGIN

@interface ARDMediaSession : NSObject

@property (nonatomic, copy, nullable) void (^onVideoFrame)(CVPixelBufferRef pixelBuffer);
@property (nonatomic, copy, nullable) void (^onFirstVideoFrame)(void);
@property (nonatomic, copy, nullable) void (^onStartupTimeout)(void);

@property (nonatomic, assign, getter=isAudioMuted) BOOL audioMuted;
@property (nonatomic, assign) BOOL lowPowerMode;
@property (nonatomic, assign) double minPresentationInterval;
@property (nonatomic, assign, getter=isVideoPresentationPaused) BOOL videoPresentationPaused;
@property (nonatomic, readonly) BOOL hasReceivedVideoFrame;
@property (nonatomic, readonly, strong) NSUUID *sessionID;

- (instancetype)initWithSessionID:(NSUUID *)sessionID;

/// Prepares a new offer for the given peer TCP file descriptor, announced UDP ports,
/// display pixel dimensions, and bandwidth profile. Binds/connects UDP sockets and
/// returns the encoded 0x1c MediaOffer ready to send over the encrypted RFB channel.
- (nullable NSData *)prepareOfferForTCPFileDescriptor:(int)tcpFD
                                            audioPort:(uint16_t)audioPort
                                            videoPort:(uint16_t)videoPort
                                           videoWidth:(uint16_t)videoWidth
                                          videoHeight:(uint16_t)videoHeight
                                     bandwidthProfile:(ARDMediaBandwidthProfile)profile
                                       maxBitrateKbps:(uint16_t)maxBitrateKbps;

/// Called when the Mac sends MediaReply Type 2 (Answer). Starts RTCP timers and startup watchdog.
- (void)handleMediaAnswer;

/// Briefly boosts video presentation cap from 15 fps to 30 fps after local input in Low-Power Mode.
- (void)noteUserInput;

/// Tears down UDP sockets, timers, video decoder, and audio player.
- (void)stop;

@end

NS_ASSUME_NONNULL_END
