//
//  RFBMetalRenderer.m
//  Chicken
//

#import "RFBMetalRenderer.h"
#import <simd/simd.h>

typedef struct {
    simd_float2 uvOrigin;
    simd_float2 uvSize;
    simd_float2 textureSize;
    simd_float2 texelsPerPixel;
    uint32_t pixelFormat;
    uint32_t mipLevelCount;
    uint32_t lowPowerFilter;
    uint32_t _padding1;
    simd_float4 tintColor;
} RFBUniforms;

#define kRFBMaxDirtyRects 8

static MTLPixelFormat MTLPixelFormatForFrameBufferFormat(FrameBufferMetalPixelFormat format, BOOL *isUintOut)
{
    switch (format) {
        case FrameBufferMetalPixelFormatBGRX8888:
            *isUintOut = NO;
            return MTLPixelFormatBGRA8Unorm;
        case FrameBufferMetalPixelFormatRGBX8888:
        case FrameBufferMetalPixelFormatXBGR8888:
            *isUintOut = NO;
            return MTLPixelFormatRGBA8Unorm;
        case FrameBufferMetalPixelFormatRGB444:
            *isUintOut = YES;
            return MTLPixelFormatR16Uint;
        case FrameBufferMetalPixelFormatRGB222:
            *isUintOut = YES;
            return MTLPixelFormatR8Uint;
        case FrameBufferMetalPixelFormatGray8:
            *isUintOut = NO;
            return MTLPixelFormatR8Unorm;
        case FrameBufferMetalPixelFormatUnsupported:
        default:
            *isUintOut = NO;
            return MTLPixelFormatInvalid;
    }
}

static size_t BytesPerPixelForFrameBufferFormat(FrameBufferMetalPixelFormat format)
{
    switch (format) {
        case FrameBufferMetalPixelFormatBGRX8888:
        case FrameBufferMetalPixelFormatRGBX8888:
        case FrameBufferMetalPixelFormatXBGR8888:
            return 4;
        case FrameBufferMetalPixelFormatRGB444:
            return 2;
        case FrameBufferMetalPixelFormatRGB222:
        case FrameBufferMetalPixelFormatGray8:
            return 1;
        case FrameBufferMetalPixelFormatUnsupported:
        default:
            return 0;
    }
}

static NSString *const kRFBMetalShaderSource = @
"#include <metal_stdlib>\n"
"using namespace metal;\n"
"\n"
"struct RFBUniforms {\n"
"    float2 uvOrigin;\n"
"    float2 uvSize;\n"
"    float2 textureSize;\n"
"    float2 texelsPerPixel;\n"
"    uint pixelFormat;\n"
"    uint mipLevelCount;\n"
"    uint lowPowerFilter;\n"
"    uint _padding1;\n"
"    float4 tintColor;\n"
"};\n"
"\n"
"struct RFBVertexOut {\n"
"    float4 position [[position]];\n"
"    float2 texCoord;\n"
"};\n"
"\n"
"#define kPixelFormatBGRX8888 1u\n"
"#define kPixelFormatRGBX8888 2u\n"
"#define kPixelFormatXBGR8888 3u\n"
"#define kPixelFormatRGB444   4u\n"
"#define kPixelFormatRGB222   5u\n"
"#define kPixelFormatGray8    6u\n"
"\n"
"vertex RFBVertexOut rfbVertexShader(uint vertexID [[vertex_id]],\n"
"                                    constant RFBUniforms &uniforms [[buffer(0)]])\n"
"{\n"
"    const float2 positions[4] = {\n"
"        float2(-1.0, -1.0),\n"
"        float2( 1.0, -1.0),\n"
"        float2(-1.0,  1.0),\n"
"        float2( 1.0,  1.0)\n"
"    };\n"
"    const float2 uvOffsets[4] = {\n"
"        float2(0.0, 1.0),\n"
"        float2(1.0, 1.0),\n"
"        float2(0.0, 0.0),\n"
"        float2(1.0, 0.0)\n"
"    };\n"
"\n"
"    RFBVertexOut out;\n"
"    out.position = float4(positions[vertexID], 0.0, 1.0);\n"
"    out.texCoord = uniforms.uvOrigin + uvOffsets[vertexID] * uniforms.uvSize;\n"
"    return out;\n"
"}\n"
"\n"
"static inline float3 extractFloatRGB(float4 s, uint pixelFormat)\n"
"{\n"
"    if (pixelFormat == kPixelFormatXBGR8888) {\n"
"        return s.abg;\n"
"    } else if (pixelFormat == kPixelFormatGray8) {\n"
"        return s.rrr;\n"
"    }\n"
"    return s.rgb;\n"
"}\n"
"\n"
"static inline float3 srgbToLinear(float3 c)\n"
"{\n"
"    c = clamp(c, 0.0, 1.0);\n"
"    return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= 0.04045);\n"
"}\n"
"\n"
"static inline float3 linearToSrgb(float3 c)\n"
"{\n"
"    c = clamp(c, 0.0, 1.0);\n"
"    return select(1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c * 12.92, c <= 0.0031308);\n"
"}\n"
"\n"
"static inline float lanczos2(float x)\n"
"{\n"
"    float ax = abs(x);\n"
"    if (ax < 1e-5) {\n"
"        return 1.0;\n"
"    }\n"
"    if (ax >= 2.0) {\n"
"        return 0.0;\n"
"    }\n"
"    const float kPi = 3.14159265358979323846;\n"
"    float pix = kPi * ax;\n"
"    float pixHalf = 0.5 * pix;\n"
"    return (sin(pix) / pix) * (sin(pixHalf) / pixHalf);\n"
"}\n"
"\n"
"static inline float4 applyTint(float3 rgb, float4 tintColor)\n"
"{\n"
"    float3 blended = mix(rgb, tintColor.rgb, tintColor.a);\n"
"    return float4(blended, 1.0);\n"
"}\n"
"\n"
"fragment float4 rfbFragmentFloat(RFBVertexOut in [[stage_in]],\n"
"                                 constant RFBUniforms &uniforms [[buffer(0)]],\n"
"                                 texture2d<float> tex [[texture(0)]])\n"
"{\n"
"    if (abs(uniforms.texelsPerPixel.x - 1.0) < 0.01 &&\n"
"        abs(uniforms.texelsPerPixel.y - 1.0) < 0.01) {\n"
"        constexpr sampler nearestSampler(coord::normalized,\n"
"                                         address::clamp_to_edge,\n"
"                                         filter::nearest,\n"
"                                         mip_filter::none);\n"
"        float4 s = tex.sample(nearestSampler, in.texCoord);\n"
"        return applyTint(extractFloatRGB(s, uniforms.pixelFormat), uniforms.tintColor);\n"
"    }\n"
"\n"
"    if (uniforms.lowPowerFilter != 0u) {\n"
"        constexpr sampler linearSampler(coord::normalized,\n"
"                                        address::clamp_to_edge,\n"
"                                        filter::linear,\n"
"                                        mip_filter::none);\n"
"        float4 s = tex.sample(linearSampler, in.texCoord);\n"
"        return applyTint(extractFloatRGB(s, uniforms.pixelFormat), uniforms.tintColor);\n"
"    }\n"
"\n"
"    float maxScale = max(uniforms.texelsPerPixel.x, uniforms.texelsPerPixel.y);\n"
"    uint lod = 0u;\n"
"    if (uniforms.mipLevelCount > 1u && maxScale > 2.05) {\n"
"        uint desiredLod = uint(floor(log2(maxScale) - 1.0));\n"
"        lod = min(desiredLod, uniforms.mipLevelCount - 1u);\n"
"    }\n"
"\n"
"    int mipW = int(tex.get_width(lod));\n"
"    int mipH = int(tex.get_height(lod));\n"
"    float2 mipSize = float2(float(mipW), float(mipH));\n"
"    float2 mipRatio = uniforms.textureSize / mipSize;\n"
"    float2 localScale = uniforms.texelsPerPixel / mipRatio;\n"
"    float2 filterScale = max(localScale, float2(1.0));\n"
"    float2 invFilterScale = 1.0 / filterScale;\n"
"\n"
"    float2 pos = in.texCoord * mipSize - 0.5;\n"
"    int2 center = int2(floor(pos));\n"
"\n"
"    int rx = min(int(ceil(2.0 * filterScale.x)), 5);\n"
"    int ry = min(int(ceil(2.0 * filterScale.y)), 5);\n"
"\n"
"    float wx[10];\n"
"    int xStart = 1 - rx;\n"
"    int xCount = 2 * rx;\n"
"    for (int i = 0; i < xCount; i++) {\n"
"        float dx = (float(center.x + xStart + i) - pos.x) * invFilterScale.x;\n"
"        wx[i] = lanczos2(dx);\n"
"    }\n"
"\n"
"    int maxX = mipW - 1;\n"
"    int maxY = mipH - 1;\n"
"    float3 accum = float3(0.0);\n"
"    float totalWeight = 0.0;\n"
"\n"
"    int yStart = 1 - ry;\n"
"    int yCount = 2 * ry;\n"
"    for (int j = 0; j < yCount; j++) {\n"
"        int sy = clamp(center.y + yStart + j, 0, maxY);\n"
"        float dy = (float(center.y + yStart + j) - pos.y) * invFilterScale.y;\n"
"        float wy = lanczos2(dy);\n"
"        if (wy == 0.0) {\n"
"            continue;\n"
"        }\n"
"        for (int i = 0; i < xCount; i++) {\n"
"            float w = wx[i] * wy;\n"
"            if (w == 0.0) {\n"
"                continue;\n"
"            }\n"
"            int sx = clamp(center.x + xStart + i, 0, maxX);\n"
"            float3 srgb = extractFloatRGB(tex.read(uint2(sx, sy), lod), uniforms.pixelFormat);\n"
"            accum += srgbToLinear(srgb) * w;\n"
"            totalWeight += w;\n"
"        }\n"
"    }\n"
"\n"
"    float3 rgb = (totalWeight > 1e-5) ? linearToSrgb(accum / totalWeight) : float3(0.0);\n"
"    return applyTint(rgb, uniforms.tintColor);\n"
"}\n"
"\n"
"fragment float4 rfbFragmentUint(RFBVertexOut in [[stage_in]],\n"
"                                constant RFBUniforms &uniforms [[buffer(0)]],\n"
"                                texture2d<uint> tex [[texture(0)]])\n"
"{\n"
"    float2 clampedUV = clamp(in.texCoord, float2(0.0), float2(0.999999));\n"
"    uint2 coord = uint2(clampedUV * uniforms.textureSize);\n"
"    uint val = tex.read(coord).r;\n"
"\n"
"    float3 rgb;\n"
"    if (uniforms.pixelFormat == kPixelFormatRGB444) {\n"
"        float r = float((val >> 4) & 0xFu) / 15.0;\n"
"        float g = float(val & 0xFu) / 15.0;\n"
"        float b = float((val >> 12) & 0xFu) / 15.0;\n"
"        rgb = float3(r, g, b);\n"
"    } else {\n"
"        float r = float((val >> 6) & 0x3u) / 3.0;\n"
"        float g = float((val >> 4) & 0x3u) / 3.0;\n"
"        float b = float((val >> 2) & 0x3u) / 3.0;\n"
"        rgb = float3(r, g, b);\n"
"    }\n"
"\n"
"    return applyTint(rgb, uniforms.tintColor);\n"
"}\n";

#pragma mark - RFBMetalContext

@implementation RFBMetalContext

+ (nullable instancetype)sharedContext
{
    static RFBMetalContext *sContext = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        id<MTLDevice> device = nil;
        NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
        for (id<MTLDevice> candidate in devices) {
            if ([candidate isLowPower] && ![candidate isHeadless]) {
                device = candidate;
                break;
            }
        }
        if (!device) {
            device = MTLCreateSystemDefaultDevice();
        }
        if (device) {
            sContext = [[RFBMetalContext alloc] initWithDevice:device];
        }
    });
    return sContext;
}

- (nullable instancetype)initWithDevice:(id<MTLDevice>)device
{
    self = [super init];
    if (!self)
        return nil;

    _device = device;
    _commandQueue = [device newCommandQueue];
    if (!_commandQueue)
        return nil;

    NSError *error = nil;
    id<MTLLibrary> library = [device newDefaultLibrary];
    if (!library) {
        library = [device newLibraryWithSource:kRFBMetalShaderSource options:nil error:&error];
    }
    if (!library) {
        NSLog(@"[RFBMetalContext] Failed to compile Metal shader library: %@", error);
        return nil;
    }

    id<MTLFunction> vertexFunc = [library newFunctionWithName:@"rfbVertexShader"];
    id<MTLFunction> floatFragFunc = [library newFunctionWithName:@"rfbFragmentFloat"];
    id<MTLFunction> uintFragFunc = [library newFunctionWithName:@"rfbFragmentUint"];
    if (!vertexFunc || !floatFragFunc || !uintFragFunc) {
        NSLog(@"[RFBMetalContext] Failed to load Metal shader functions");
        return nil;
    }

    MTLRenderPipelineDescriptor *desc = [[MTLRenderPipelineDescriptor alloc] init];
    desc.vertexFunction = vertexFunc;
    desc.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;

    desc.fragmentFunction = floatFragFunc;
    _floatPipelineState = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!_floatPipelineState) {
        NSLog(@"[RFBMetalContext] Failed to create float pipeline state: %@", error);
        return nil;
    }

    desc.fragmentFunction = uintFragFunc;
    _uintPipelineState = [device newRenderPipelineStateWithDescriptor:desc error:&error];
    if (!_uintPipelineState) {
        NSLog(@"[RFBMetalContext] Failed to create uint pipeline state: %@", error);
        return nil;
    }

    CVMetalTextureCacheCreate(kCFAllocatorDefault, NULL, _device, NULL, &_cvTextureCache);

    return self;
}

- (void)dealloc
{
    if (_cvTextureCache) {
        CFRelease(_cvTextureCache);
        _cvTextureCache = NULL;
    }
}

@end

#pragma mark - RFBMetalTextureCache

@interface RFBMetalTextureCache ()
{
    id<MTLDevice> _device;
    id<MTLTexture> _texture;
    FrameBufferMetalPixelFormat _currentFormat;
    NSRect _dirtyRects[kRFBMaxDirtyRects];
    NSUInteger _dirtyRectCount;
    BOOL _allDirty;
    BOOL _mipmapsDirty;
}
- (BOOL)mipmapsDirty;
- (void)clearMipmapsDirty;
@end

@implementation RFBMetalTextureCache

- (instancetype)initWithDevice:(id<MTLDevice>)device
{
    self = [super init];
    if (self) {
        _device = device;
        _allDirty = YES;
        _mipmapsDirty = YES;
        _dirtyRectCount = 0;
    }
    return self;
}

- (BOOL)mipmapsDirty
{
    return _mipmapsDirty;
}

- (void)clearMipmapsDirty
{
    _mipmapsDirty = NO;
}

- (void)markDirtyRect:(NSRect)fbRect
{
    if (_allDirty || fbRect.size.width <= 0 || fbRect.size.height <= 0)
        return;

    for (NSUInteger i = 0; i < _dirtyRectCount; i++) {
        if (NSContainsRect(_dirtyRects[i], fbRect)) {
            return;
        }
        if (NSIntersectsRect(_dirtyRects[i], fbRect)) {
            _dirtyRects[i] = NSUnionRect(_dirtyRects[i], fbRect);
            return;
        }
    }

    if (_dirtyRectCount < kRFBMaxDirtyRects) {
        _dirtyRects[_dirtyRectCount++] = fbRect;
        return;
    }

    NSUInteger bestIdx = 0;
    CGFloat bestAddedArea = CGFLOAT_MAX;
    for (NSUInteger i = 0; i < _dirtyRectCount; i++) {
        NSRect merged = NSUnionRect(_dirtyRects[i], fbRect);
        CGFloat oldArea = _dirtyRects[i].size.width * _dirtyRects[i].size.height;
        CGFloat addedArea = (merged.size.width * merged.size.height) - oldArea;
        if (addedArea < bestAddedArea) {
            bestAddedArea = addedArea;
            bestIdx = i;
        }
    }
    _dirtyRects[bestIdx] = NSUnionRect(_dirtyRects[bestIdx], fbRect);
}

- (void)markAllDirty
{
    _allDirty = YES;
    _dirtyRectCount = 0;
}

- (nullable id<MTLTexture>)updatedTextureForFrameBuffer:(FrameBuffer *)frameBuffer
{
    [frameBuffer lockPixelBuffer];
    const void *pixels = [frameBuffer pixelBuffer];
    size_t stride = [frameBuffer pixelBufferStride];
    NSSize fbSize = [frameBuffer size];
    FrameBufferMetalPixelFormat fbFormat = [frameBuffer metalPixelFormat];

    if (!pixels || stride == 0 || fbSize.width <= 0 || fbSize.height <= 0) {
        [frameBuffer unlockPixelBuffer];
        return nil;
    }

    BOOL isUint = NO;
    MTLPixelFormat mtlFormat = MTLPixelFormatForFrameBufferFormat(fbFormat, &isUint);
    size_t bpp = BytesPerPixelForFrameBufferFormat(fbFormat);
    if (mtlFormat == MTLPixelFormatInvalid || bpp == 0) {
        [frameBuffer unlockPixelBuffer];
        return nil;
    }

    NSUInteger width = (NSUInteger)fbSize.width;
    NSUInteger height = (NSUInteger)fbSize.height;

    if (!_texture || _texture.width != width || _texture.height != height || _currentFormat != fbFormat) {
        MTLTextureDescriptor *texDesc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:mtlFormat
                                                                                           width:width
                                                                                          height:height
                                                                                       mipmapped:(!isUint)];
        texDesc.usage = MTLTextureUsageShaderRead;
        texDesc.storageMode = MTLStorageModeManaged;
        if (@available(macOS 10.15, *)) {
            if ([_device hasUnifiedMemory] && [_device supportsFamily:MTLGPUFamilyApple1]) {
                texDesc.storageMode = MTLStorageModeShared;
            }
        }
        _texture = [_device newTextureWithDescriptor:texDesc];
        _currentFormat = fbFormat;
        _allDirty = YES;
        _mipmapsDirty = YES;
    }

    if (!_texture) {
        [frameBuffer unlockPixelBuffer];
        return nil;
    }

    if (_allDirty) {
        MTLRegion region = MTLRegionMake2D(0, 0, width, height);
        [_texture replaceRegion:region mipmapLevel:0 withBytes:pixels bytesPerRow:stride];
        _allDirty = NO;
        _dirtyRectCount = 0;
        _mipmapsDirty = YES;
    } else if (_dirtyRectCount > 0) {
        for (NSUInteger i = 0; i < _dirtyRectCount; i++) {
            NSRect dirty = _dirtyRects[i];
            NSInteger x0 = MAX((NSInteger)0, (NSInteger)floor(dirty.origin.x));
            NSInteger y0 = MAX((NSInteger)0, (NSInteger)floor(dirty.origin.y));
            NSInteger x1 = MIN((NSInteger)width, (NSInteger)ceil(NSMaxX(dirty)));
            NSInteger y1 = MIN((NSInteger)height, (NSInteger)ceil(NSMaxY(dirty)));
            if (x1 > x0 && y1 > y0) {
                const uint8_t *src = (const uint8_t *)pixels + (size_t)y0 * stride + (size_t)x0 * bpp;
                MTLRegion region = MTLRegionMake2D((NSUInteger)x0, (NSUInteger)y0, (NSUInteger)(x1 - x0), (NSUInteger)(y1 - y0));
                [_texture replaceRegion:region mipmapLevel:0 withBytes:src bytesPerRow:stride];
                _mipmapsDirty = YES;
            }
        }
        _dirtyRectCount = 0;
    }

    [frameBuffer unlockPixelBuffer];
    return _texture;
}

@end

#pragma mark - RFBMetalRenderer

@implementation RFBMetalRenderer

+ (BOOL)renderFrameBuffer:(FrameBuffer *)frameBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
            monitorOrigin:(NSPoint)monitorOrigin
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint
{
    return [self renderFrameBuffer:frameBuffer
                           inLayer:metalLayer
                        viewBounds:bounds
                     monitorOrigin:monitorOrigin
                      displayScale:displayScale
                              tint:tint
                          lowPower:NO];
}

+ (BOOL)renderFrameBuffer:(FrameBuffer *)frameBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
            monitorOrigin:(NSPoint)monitorOrigin
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint
                 lowPower:(BOOL)lowPower
{
    RFBMetalContext *ctx = [RFBMetalContext sharedContext];
    if (!ctx || !frameBuffer || !metalLayer)
        return NO;

    RFBMetalTextureCache *cache = [frameBuffer metalTextureCache];
    if (!cache) {
        cache = [[RFBMetalTextureCache alloc] initWithDevice:ctx.device];
        [frameBuffer setMetalTextureCache:cache];
    }

    id<MTLTexture> texture = [cache updatedTextureForFrameBuffer:frameBuffer];
    if (!texture)
        return NO;

    id<CAMetalDrawable> drawable = [metalLayer nextDrawable];
    if (!drawable)
        return NO;

    id<MTLCommandBuffer> commandBuffer = [ctx.commandQueue commandBuffer];
    if (!commandBuffer)
        return NO;

    FrameBufferMetalPixelFormat fbFormat = [frameBuffer metalPixelFormat];
    BOOL isUint = NO;
    MTLPixelFormatForFrameBufferFormat(fbFormat, &isUint);
    id<MTLRenderPipelineState> pipeline = isUint ? ctx.uintPipelineState : ctx.floatPipelineState;

    float texW = (float)texture.width;
    float texH = (float)texture.height;
    CGFloat effectiveScale = displayScale > 0.0 ? displayScale : ([frameBuffer displayScale] > 0.0 ? [frameBuffer displayScale] : 1.0);

    float srcW = (float)(bounds.size.width * effectiveScale);
    float srcH = (float)(bounds.size.height * effectiveScale);
    float drawW = (float)drawable.texture.width;
    float drawH = (float)drawable.texture.height;
    float tppX = (drawW > 0.0f) ? (srcW / drawW) : 1.0f;
    float tppY = (drawH > 0.0f) ? (srcH / drawH) : 1.0f;
    float maxTpp = fmaxf(tppX, tppY);

    if (!lowPower && !isUint && texture.mipmapLevelCount > 1 && [cache mipmapsDirty] && maxTpp > 2.05f) {
        id<MTLBlitCommandEncoder> blit = [commandBuffer blitCommandEncoder];
        if (blit) {
            [blit generateMipmapsForTexture:texture];
            [blit endEncoding];
            [cache clearMipmapsDirty];
        }
    }

    MTLRenderPassDescriptor *passDesc = [MTLRenderPassDescriptor renderPassDescriptor];
    passDesc.colorAttachments[0].texture = drawable.texture;
    passDesc.colorAttachments[0].loadAction = MTLLoadActionClear;
    passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    passDesc.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:passDesc];
    if (!encoder)
        return NO;

    RFBUniforms uniforms;
    uniforms.uvOrigin = simd_make_float2((float)monitorOrigin.x / texW, (float)monitorOrigin.y / texH);
    uniforms.uvSize = simd_make_float2(srcW / texW, srcH / texH);
    uniforms.textureSize = simd_make_float2(texW, texH);
    uniforms.texelsPerPixel = simd_make_float2(tppX, tppY);
    uniforms.pixelFormat = (uint32_t)fbFormat;
    uniforms.mipLevelCount = (uint32_t)texture.mipmapLevelCount;
    uniforms.lowPowerFilter = lowPower ? 1u : 0u;
    uniforms._padding1 = 0;

    if (tint && [tint alphaComponent] > 0.0) {
        NSColor *srgbTint = [tint colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        if (srgbTint) {
            uniforms.tintColor = simd_make_float4((float)[srgbTint redComponent],
                                                  (float)[srgbTint greenComponent],
                                                  (float)[srgbTint blueComponent],
                                                  (float)[srgbTint alphaComponent]);
        } else {
            uniforms.tintColor = simd_make_float4(0.0f, 0.0f, 0.0f, 0.0f);
        }
    } else {
        uniforms.tintColor = simd_make_float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    [encoder setRenderPipelineState:pipeline];
    [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder setFragmentTexture:texture atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];

    [commandBuffer presentDrawable:drawable];
    [commandBuffer commit];
    return YES;
}

+ (BOOL)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint
{
    return [self renderPixelBuffer:pixelBuffer
                           inLayer:metalLayer
                        viewBounds:bounds
                      displayScale:displayScale
                              tint:tint
                          lowPower:NO];
}

+ (BOOL)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer
                  inLayer:(CAMetalLayer *)metalLayer
               viewBounds:(NSRect)bounds
             displayScale:(CGFloat)displayScale
                     tint:(nullable NSColor *)tint
                 lowPower:(BOOL)lowPower
{
    RFBMetalContext *ctx = [RFBMetalContext sharedContext];
    if (!ctx || !pixelBuffer || !metalLayer || !ctx.cvTextureCache)
        return NO;

    size_t pxW = CVPixelBufferGetWidth(pixelBuffer);
    size_t pxH = CVPixelBufferGetHeight(pixelBuffer);
    if (pxW == 0 || pxH == 0)
        return NO;

    CVMetalTextureRef cvTex = NULL;
    CVReturn cvRes = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                               ctx.cvTextureCache,
                                                               pixelBuffer,
                                                               NULL,
                                                               MTLPixelFormatBGRA8Unorm,
                                                               pxW,
                                                               pxH,
                                                               0,
                                                               &cvTex);
    if (cvRes != kCVReturnSuccess || !cvTex)
        return NO;

    id<MTLTexture> texture = CVMetalTextureGetTexture(cvTex);
    if (!texture) {
        CFRelease(cvTex);
        return NO;
    }

    id<CAMetalDrawable> drawable = [metalLayer nextDrawable];
    if (!drawable) {
        CFRelease(cvTex);
        return NO;
    }

    id<MTLCommandBuffer> commandBuffer = [ctx.commandQueue commandBuffer];
    if (!commandBuffer) {
        CFRelease(cvTex);
        return NO;
    }

    float texW = (float)pxW;
    float texH = (float)pxH;
    CGFloat effectiveScale = displayScale > 0.0 ? displayScale : 1.0;
    float srcW = (float)(bounds.size.width * effectiveScale);
    float srcH = (float)(bounds.size.height * effectiveScale);
    float drawW = (float)drawable.texture.width;
    float drawH = (float)drawable.texture.height;
    float tppX = (drawW > 0.0f) ? (srcW / drawW) : 1.0f;
    float tppY = (drawH > 0.0f) ? (srcH / drawH) : 1.0f;

    MTLRenderPassDescriptor *passDesc = [MTLRenderPassDescriptor renderPassDescriptor];
    passDesc.colorAttachments[0].texture = drawable.texture;
    passDesc.colorAttachments[0].loadAction = MTLLoadActionClear;
    passDesc.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    passDesc.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> encoder = [commandBuffer renderCommandEncoderWithDescriptor:passDesc];
    if (!encoder) {
        CFRelease(cvTex);
        return NO;
    }

    RFBUniforms uniforms;
    uniforms.uvOrigin = simd_make_float2(0.0f, 0.0f);
    uniforms.uvSize = simd_make_float2(srcW / texW, srcH / texH);
    uniforms.textureSize = simd_make_float2(texW, texH);
    uniforms.texelsPerPixel = simd_make_float2(tppX, tppY);
    uniforms.pixelFormat = (uint32_t)FrameBufferMetalPixelFormatBGRX8888;
    uniforms.mipLevelCount = 1;
    uniforms.lowPowerFilter = lowPower ? 1u : 0u;
    uniforms._padding1 = 0;

    if (tint && [tint alphaComponent] > 0.0) {
        NSColor *srgbTint = [tint colorUsingColorSpace:[NSColorSpace sRGBColorSpace]];
        uniforms.tintColor = srgbTint
            ? simd_make_float4((float)[srgbTint redComponent], (float)[srgbTint greenComponent], (float)[srgbTint blueComponent], (float)[srgbTint alphaComponent])
            : simd_make_float4(0.0f, 0.0f, 0.0f, 0.0f);
    } else {
        uniforms.tintColor = simd_make_float4(0.0f, 0.0f, 0.0f, 0.0f);
    }

    [encoder setRenderPipelineState:ctx.floatPipelineState];
    [encoder setVertexBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder setFragmentBytes:&uniforms length:sizeof(uniforms) atIndex:0];
    [encoder setFragmentTexture:texture atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];

    [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> cb) {
        (void)cb;
        CFRelease(cvTex);
    }];
    [commandBuffer presentDrawable:drawable];
    [commandBuffer commit];
    return YES;
}

@end
