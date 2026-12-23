#include <metal_stdlib>
using namespace metal;

struct RFBUniforms {
    float2 uvOrigin;
    float2 uvSize;
    float2 textureSize;
    float2 texelsPerPixel;
    uint pixelFormat;
    uint mipLevelCount;
    uint lowPowerFilter;
    uint _padding1;
    float4 tintColor;
};

struct RFBVertexOut {
    float4 position [[position]];
    float2 texCoord;
};

// Pixel format constants matching FrameBufferMetalPixelFormat
#define kPixelFormatBGRX8888 1u
#define kPixelFormatRGBX8888 2u
#define kPixelFormatXBGR8888 3u
#define kPixelFormatRGB444   4u
#define kPixelFormatRGB222   5u
#define kPixelFormatGray8    6u

vertex RFBVertexOut rfbVertexShader(uint vertexID [[vertex_id]],
                                    constant RFBUniforms &uniforms [[buffer(0)]])
{
    // Triangle strip covering NDC [-1, 1] x [-1, 1]
    // 0: bottom-left, 1: bottom-right, 2: top-left, 3: top-right
    const float2 positions[4] = {
        float2(-1.0, -1.0),
        float2( 1.0, -1.0),
        float2(-1.0,  1.0),
        float2( 1.0,  1.0)
    };
    const float2 uvOffsets[4] = {
        float2(0.0, 1.0),
        float2(1.0, 1.0),
        float2(0.0, 0.0),
        float2(1.0, 0.0)
    };

    RFBVertexOut out;
    out.position = float4(positions[vertexID], 0.0, 1.0);
    out.texCoord = uniforms.uvOrigin + uvOffsets[vertexID] * uniforms.uvSize;
    return out;
}

static inline float3 extractFloatRGB(float4 s, uint pixelFormat)
{
    if (pixelFormat == kPixelFormatXBGR8888) {
        return s.abg;
    } else if (pixelFormat == kPixelFormatGray8) {
        return s.rrr;
    }
    // BGRX8888 (via BGRA8Unorm) and RGBX8888 (via RGBA8Unorm) both map to .rgb
    return s.rgb;
}

static inline float3 srgbToLinear(float3 c)
{
    c = clamp(c, 0.0, 1.0);
    return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= 0.04045);
}

static inline float3 linearToSrgb(float3 c)
{
    c = clamp(c, 0.0, 1.0);
    return select(1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, c * 12.92, c <= 0.0031308);
}

static inline float lanczos2(float x)
{
    float ax = abs(x);
    if (ax < 1e-5) {
        return 1.0;
    }
    if (ax >= 2.0) {
        return 0.0;
    }
    const float kPi = 3.14159265358979323846;
    float pix = kPi * ax;
    float pixHalf = 0.5 * pix;
    return (sin(pix) / pix) * (sin(pixHalf) / pixHalf);
}

static inline float4 applyTint(float3 rgb, float4 tintColor)
{
    float3 blended = mix(rgb, tintColor.rgb, tintColor.a);
    return float4(blended, 1.0);
}

fragment float4 rfbFragmentFloat(RFBVertexOut in [[stage_in]],
                                 constant RFBUniforms &uniforms [[buffer(0)]],
                                 texture2d<float> tex [[texture(0)]])
{
    // Fast exact 1:1 physical pixel path (zero blur for Retina-on-Retina 2x->2x, 1x->1x, Pixels mode)
    if (abs(uniforms.texelsPerPixel.x - 1.0) < 0.01 &&
        abs(uniforms.texelsPerPixel.y - 1.0) < 0.01) {
        constexpr sampler nearestSampler(coord::normalized,
                                         address::clamp_to_edge,
                                         filter::nearest,
                                         mip_filter::none);
        float4 s = tex.sample(nearestSampler, in.texCoord);
        return applyTint(extractFloatRGB(s, uniforms.pixelFormat), uniforms.tintColor);
    }

    if (uniforms.lowPowerFilter != 0u) {
        constexpr sampler linearSampler(coord::normalized,
                                        address::clamp_to_edge,
                                        filter::linear,
                                        mip_filter::none);
        float4 s = tex.sample(linearSampler, in.texCoord);
        return applyTint(extractFloatRGB(s, uniforms.pixelFormat), uniforms.tintColor);
    }

    float maxScale = max(uniforms.texelsPerPixel.x, uniforms.texelsPerPixel.y);
    uint lod = 0u;
    if (uniforms.mipLevelCount > 1u && maxScale > 2.05) {
        uint desiredLod = uint(floor(log2(maxScale) - 1.0));
        lod = min(desiredLod, uniforms.mipLevelCount - 1u);
    }

    int mipW = int(tex.get_width(lod));
    int mipH = int(tex.get_height(lod));
    float2 mipSize = float2(float(mipW), float(mipH));
    float2 mipRatio = uniforms.textureSize / mipSize;
    float2 localScale = uniforms.texelsPerPixel / mipRatio;
    float2 filterScale = max(localScale, float2(1.0));
    float2 invFilterScale = 1.0 / filterScale;

    float2 pos = in.texCoord * mipSize - 0.5;
    int2 center = int2(floor(pos));

    int rx = min(int(ceil(2.0 * filterScale.x)), 5);
    int ry = min(int(ceil(2.0 * filterScale.y)), 5);

    float wx[10];
    int xStart = 1 - rx;
    int xCount = 2 * rx;
    for (int i = 0; i < xCount; i++) {
        float dx = (float(center.x + xStart + i) - pos.x) * invFilterScale.x;
        wx[i] = lanczos2(dx);
    }

    int maxX = mipW - 1;
    int maxY = mipH - 1;
    float3 accum = float3(0.0);
    float totalWeight = 0.0;

    int yStart = 1 - ry;
    int yCount = 2 * ry;
    for (int j = 0; j < yCount; j++) {
        int sy = clamp(center.y + yStart + j, 0, maxY);
        float dy = (float(center.y + yStart + j) - pos.y) * invFilterScale.y;
        float wy = lanczos2(dy);
        if (wy == 0.0) {
            continue;
        }
        for (int i = 0; i < xCount; i++) {
            float w = wx[i] * wy;
            if (w == 0.0) {
                continue;
            }
            int sx = clamp(center.x + xStart + i, 0, maxX);
            float3 srgb = extractFloatRGB(tex.read(uint2(sx, sy), lod), uniforms.pixelFormat);
            accum += srgbToLinear(srgb) * w;
            totalWeight += w;
        }
    }

    float3 rgb = (totalWeight > 1e-5) ? linearToSrgb(accum / totalWeight) : float3(0.0);
    return applyTint(rgb, uniforms.tintColor);
}

fragment float4 rfbFragmentUint(RFBVertexOut in [[stage_in]],
                                constant RFBUniforms &uniforms [[buffer(0)]],
                                texture2d<uint> tex [[texture(0)]])
{
    float2 clampedUV = clamp(in.texCoord, float2(0.0), float2(0.999999));
    uint2 coord = uint2(clampedUV * uniforms.textureSize);
    uint val = tex.read(coord).r;

    float3 rgb;
    if (uniforms.pixelFormat == kPixelFormatRGB444) {
        // HighColorFrameBuffer little-endian: rshift=4, gshift=0, bshift=12
        float r = float((val >> 4) & 0xFu) / 15.0;
        float g = float(val & 0xFu) / 15.0;
        float b = float((val >> 12) & 0xFu) / 15.0;
        rgb = float3(r, g, b);
    } else {
        // LowColorFrameBuffer: rshift=6, gshift=4, bshift=2
        float r = float((val >> 6) & 0x3u) / 3.0;
        float g = float((val >> 4) & 0x3u) / 3.0;
        float b = float((val >> 2) & 0x3u) / 3.0;
        rgb = float3(r, g, b);
    }

    return applyTint(rgb, uniforms.tintColor);
}
