//
//  ARDAudioDecoder.h
//  Chicken Fork
//
//  AudioToolbox AAC-ELD (48 kHz, 480 samples/frame, no SBR) decoder and AVAudioEngine player
//  for Apple High Performance remote audio (UDP 5900, RTP PT 101).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ARDAudioDecoder : NSObject

@property (nonatomic, assign, getter=isMuted) BOOL muted;

/// Decodes and schedules one raw AAC-ELD RTP payload (PT 101, 480 samples at 48 kHz stereo).
- (void)enqueueAACELDPayload:(NSData *)payload;

/// Stops playback and tears down the audio engine and converter.
- (void)stop;

@end

NS_ASSUME_NONNULL_END
