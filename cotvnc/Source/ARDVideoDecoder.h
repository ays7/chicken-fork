//
//  ARDVideoDecoder.h
//  Chicken Fork
//
//  VideoToolbox hardware decoder for Apple High Performance HEVC 4:4:4 and H.264 streams.
//

#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import "ARDVideoDepacketizer.h"

NS_ASSUME_NONNULL_BEGIN

@interface ARDVideoDecoder : NSObject

/// Called synchronously on the decode caller's queue with each decoded BGRA Metal-compatible pixel buffer.
@property (nonatomic, copy, nullable) void (^onDecodedFrame)(CVPixelBufferRef pixelBuffer, uint32_t rtpTimestamp);

/// Decodes one complete AccessUnit. Returns YES if a frame was decoded or queued cleanly, NO on decoder error.
- (BOOL)decodeAccessUnit:(ARDAccessUnit *)unit;

/// Tears down the active VTDecompressionSession and cached format description.
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
