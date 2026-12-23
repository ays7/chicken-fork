//
//  RFBMetalRenderer.h
//  Chicken
//

#import <AppKit/AppKit.h>
#import <CoreVideo/CoreVideo.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import "FrameBuffer.h"

NS_ASSUME_NONNULL_BEGIN

@interface RFBMetalContext : NSObject

+ (nullable instancetype)sharedContext;

@property (nonatomic, readonly) id<MTLDevice> device;
@property (nonatomic, readonly) id<MTLCommandQueue> commandQueue;
@property (nonatomic, readonly) id<MTLRenderPipelineState> floatPipelineState;
@property (nonatomic, readonly) id<MTLRenderPipelineState> uintPipelineState;
@property (nonatomic, readonly, nullable) CVMetalTextureCacheRef cvTextureCache;

@end

@interface RFBMetalTextureCache : NSObject

- (instancetype)initWithDevice:(id<MTLDevice>)device;
- (void)markDirtyRect:(NSRect)fbRect;
- (void)markAllDirty;
- (nullable id<MTLTexture>)updatedTextureForFrameBuffer:(FrameBuffer *)frameBuffer;

@end

@interface RFBMetalRenderer : NSObject

+ (BOOL)renderFrameBuffer:(FrameBuffer *)frameBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
            monitorOrigin:(NSPoint)monitorOrigin
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint;

+ (BOOL)renderFrameBuffer:(FrameBuffer *)frameBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
            monitorOrigin:(NSPoint)monitorOrigin
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint
                 lowPower:(BOOL)lowPower;

+ (BOOL)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint;

+ (BOOL)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint
                 lowPower:(BOOL)lowPower;

@end

NS_ASSUME_NONNULL_END
