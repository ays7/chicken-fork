//
//  ARDDisplayConfiguration.m
//  Chicken Fork
//
//  Apple RFB 003.889 client control message builders.
//

#import "ARDDisplayConfiguration.h"
#import "rfbproto.h"

static const uint32_t kARDMaxPixelWidth  = 3840;
static const uint32_t kARDMaxPixelHeight = 2160;
static const uint32_t kARDMinPointWidth2x  = 800;
static const uint32_t kARDMinPointHeight2x = 600;
static const uint32_t kARDMinPointSide1x   = 800;
static const uint32_t kARDMinPointHeight1x = 600;

static inline void ARDAppendU8(NSMutableData *data, uint8_t v)
{
    [data appendBytes:&v length:1];
}

static inline void ARDAppendU16BE(NSMutableData *data, uint16_t v)
{
    uint16_t be = CFSwapInt16HostToBig(v);
    [data appendBytes:&be length:2];
}

static inline void ARDAppendU32BE(NSMutableData *data, uint32_t v)
{
    uint32_t be = CFSwapInt32HostToBig(v);
    [data appendBytes:&be length:4];
}

static inline void ARDAppendF32BE(NSMutableData *data, float v)
{
    uint32_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    ARDAppendU32BE(data, bits);
}

static inline void ARDAppendF64BE(NSMutableData *data, double v)
{
    uint64_t bits = 0;
    memcpy(&bits, &v, sizeof(bits));
    uint64_t be = CFSwapInt64HostToBig(bits);
    [data appendBytes:&be length:8];
}

static inline void ARDAppendZeros(NSMutableData *data, NSUInteger count)
{
    if (count == 0) return;
    [data increaseLengthBy:count];
}

@implementation ARDDisplayConfiguration

+ (ARDVirtualDisplayMode)openingMode
{
    ARDVirtualDisplayMode m;
    m.pixelWidth  = 3840;
    m.pixelHeight = 2160;
    m.pointWidth  = 1920;
    m.pointHeight = 1080;
    m.refreshRate = 30.0;
    m.isHDR       = NO;
    return m;
}

+ (ARDVirtualDisplayMode)modeFittingPointSize:(NSSize)pointSize backingScale:(CGFloat)backingScale
{
    return [self modeFittingPointSize:pointSize backingScale:backingScale refreshRate:30.0 alignTo16Points:NO];
}

+ (ARDVirtualDisplayMode)modeFittingPointSize:(NSSize)pointSize
                                 backingScale:(CGFloat)backingScale
                                  refreshRate:(double)refreshRate
                              alignTo16Points:(BOOL)align16
{
    uint32_t scale = (backingScale >= 1.5) ? 2u : 1u;
    NSInteger wantedW = MAX((NSInteger)llround(pointSize.width), 1);
    NSInteger wantedH = MAX((NSInteger)llround(pointSize.height), 1);

    // macOS refuses 2x modes below ~800x600 points or above 3840x2160 pixels.
    // If requested 2x point size falls outside that range, serve at 1x at the same point size.
    if (scale == 2u) {
        if (wantedW < (NSInteger)kARDMinPointWidth2x || wantedH < (NSInteger)kARDMinPointHeight2x ||
            wantedW * 2 > (NSInteger)kARDMaxPixelWidth || wantedH * 2 > (NSInteger)kARDMaxPixelHeight) {
            scale = 1u;
        }
    }

    uint32_t minW = (scale == 2u) ? kARDMinPointWidth2x : kARDMinPointSide1x;
    uint32_t minH = (scale == 2u) ? kARDMinPointHeight2x : kARDMinPointHeight1x;

    uint32_t clampedPtW = (uint32_t)MAX(wantedW, (NSInteger)minW);
    uint32_t clampedPtH = (uint32_t)MAX(wantedH, (NSInteger)minH);

    if (align16) {
        clampedPtW = (clampedPtW + 8u) & ~15u;
        clampedPtH = (clampedPtH + 8u) & ~15u;
        if (clampedPtW < minW) clampedPtW = (minW + 15u) & ~15u;
        if (clampedPtH < minH) clampedPtH = (minH + 15u) & ~15u;
    }

    uint32_t pxW = MIN(clampedPtW * scale, kARDMaxPixelWidth) & ~1u;
    uint32_t pxH = MIN(clampedPtH * scale, kARDMaxPixelHeight) & ~1u;
    uint32_t ptW = pxW / scale;
    uint32_t ptH = pxH / scale;

    ARDVirtualDisplayMode m;
    m.pixelWidth  = pxW;
    m.pixelHeight = pxH;
    m.pointWidth  = ptW;
    m.pointHeight = ptH;
    m.refreshRate = (refreshRate > 0.0) ? refreshRate : 30.0;
    m.isHDR       = NO;
    return m;
}

+ (NSData *)_descriptorForMode:(ARDVirtualDisplayMode)mode index:(NSUInteger)index dynamic:(BOOL)dynamic
{
    const ARDVirtualDisplayMode presets[4] = {
        { 2880, 1800, 1440,  900, mode.refreshRate, mode.isHDR },
        { 3840, 2160, 1920, 1080, mode.refreshRate, mode.isHDR },
        { 2880, 1620, 1440,  810, mode.refreshRate, mode.isHDR },
        { 2624, 1696, 1312,  848, mode.refreshRate, mode.isHDR },
    };

    const uint16_t modeCount = 5;
    const NSUInteger headLength = 0x9c;
    const NSUInteger modeLength = 0x1c;
    const uint16_t totalLength = (uint16_t)(headLength + modeCount * modeLength); // 0x128 (296)

    uint32_t maxW = mode.pixelWidth;
    uint32_t maxH = mode.pixelHeight;
    for (int i = 0; i < 4; i++) {
        if (presets[i].pixelWidth > maxW) maxW = presets[i].pixelWidth;
        if (presets[i].pixelHeight > maxH) maxH = presets[i].pixelHeight;
    }

    // Millimetres per backing pixel at 264 dpi (matches Apple Screen Sharing.app).
    const double mmPerPixel = 25.4 / 264.0;
    float physW = (float)((double)maxW * mmPerPixel);
    float physH = (float)((double)maxH * mmPerPixel);

    NSMutableData *d = [NSMutableData dataWithCapacity:totalLength];
    ARDAppendU16BE(d, totalLength);

    NSString *nameStr = (index == 0)
        ? @"Screen Sharing Virtual Display"
        : [NSString stringWithFormat:@"Screen Sharing Virtual Display #%lu", (unsigned long)(index + 1)];
    NSData *nameUtf8 = [nameStr dataUsingEncoding:NSUTF8StringEncoding];
    NSUInteger nameLen = MIN([nameUtf8 length], (NSUInteger)119);
    if (nameLen > 0) {
        [d appendBytes:[nameUtf8 bytes] length:nameLen];
    }
    ARDAppendZeros(d, 120 - nameLen); // reaches offset 0x7a

    ARDAppendU32BE(d, dynamic ? 1u : 0u); // display flags: bit 0 = dynamic resolution
    ARDAppendU32BE(d, 0u);                // display type
    ARDAppendF32BE(d, physW);             // physical width (mm)
    ARDAppendF32BE(d, physH);             // physical height (mm)
    ARDAppendU32BE(d, maxW);              // max backing width
    ARDAppendU32BE(d, maxH);              // max backing height
    ARDAppendU16BE(d, 0u);                // current mode index
    ARDAppendU16BE(d, 0u);                // preferred mode index
    ARDAppendU32BE(d, 7u);                // rotations
    ARDAppendU16BE(d, modeCount);         // mode count (headLength == 0x9c)

    ARDVirtualDisplayMode allModes[5] = { mode, presets[0], presets[1], presets[2], presets[3] };
    for (int i = 0; i < 5; i++) {
        ARDAppendU32BE(d, allModes[i].pixelWidth);
        ARDAppendU32BE(d, allModes[i].pixelHeight);
        ARDAppendU32BE(d, allModes[i].pointWidth);
        ARDAppendU32BE(d, allModes[i].pointHeight);
        ARDAppendF64BE(d, allModes[i].refreshRate);
        ARDAppendU32BE(d, allModes[i].isHDR ? 1u : 0u);
    }

    return d;
}

+ (NSData *)setDisplayConfigurationMessageForMode:(ARDVirtualDisplayMode)mode dynamic:(BOOL)dynamic
{
    NSData *descriptor = [self _descriptorForMode:mode index:0 dynamic:dynamic];
    NSMutableData *body = [NSMutableData dataWithCapacity:8 + [descriptor length]];
    ARDAppendU16BE(body, 1u); // version
    ARDAppendU16BE(body, 1u); // display count
    ARDAppendU32BE(body, 0u); // flags
    [body appendData:descriptor];

    NSMutableData *msg = [NSMutableData dataWithCapacity:4 + [body length]];
    ARDAppendU8(msg, rfbAppleSetDisplayConfiguration);
    ARDAppendU8(msg, 0u);
    ARDAppendU16BE(msg, (uint16_t)[body length]);
    [msg appendData:body];
    return msg;
}

+ (NSData *)viewerInfoMessage
{
    // 66 bytes total: type (1) + pad (1) + bodyLen (2, = 62) + body (62)
    NSMutableData *msg = [NSMutableData dataWithCapacity:66];
    ARDAppendU8(msg, rfbAppleViewerInfo);
    ARDAppendU8(msg, 0u);
    ARDAppendU16BE(msg, 62u);
    ARDAppendU16BE(msg, 1u); // application class: generic viewer
    ARDAppendU32BE(msg, 2u); // application id: Screen Sharing
    // Application version: 6.1.0
    ARDAppendU32BE(msg, 6u);
    ARDAppendU32BE(msg, 1u);
    ARDAppendU32BE(msg, 0u);
    // OS version: 26.6.2
    ARDAppendU32BE(msg, 26u);
    ARDAppendU32BE(msg, 6u);
    ARDAppendU32BE(msg, 2u);
    // 32-byte server-message capability bitmap:
    //   0x00 (FramebufferUpdate), 0x02 (Bell), 0x03 (ServerCutText) -> byte 0 = 0xb0
    //   0x14 (MiscStatus, bit 20)                                   -> byte 2 = 0x08
    uint8_t bitmap[32];
    memset(bitmap, 0, sizeof(bitmap));
    bitmap[0] = 0xb0;
    bitmap[2] = 0x08;
    [msg appendBytes:bitmap length:sizeof(bitmap)];
    return msg;
}

+ (NSData *)setModeMessage:(ARDViewerMode)mode
{
    NSMutableData *msg = [NSMutableData dataWithCapacity:4];
    ARDAppendU8(msg, rfbAppleSetMode);
    ARDAppendU8(msg, 0u);
    ARDAppendU16BE(msg, (uint16_t)mode);
    return msg;
}

+ (NSData *)setEncryptionStartMessage
{
    static const uint8_t bytes[12] = {
        rfbAppleSetEncryption, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01
    };
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

+ (NSData *)setEncryptionEnableInboundMessage
{
    static const uint8_t bytes[8] = {
        rfbAppleSetEncryption, 0x00, 0x00, 0x02, 0x00, 0x01, 0x00, 0x00
    };
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

+ (NSData *)autoFramebufferUpdateMessageWithIntervalMicroseconds:(uint32_t)intervalMicroseconds
                                                           width:(uint16_t)width
                                                          height:(uint16_t)height
{
    NSMutableData *msg = [NSMutableData dataWithCapacity:16];
    ARDAppendU8(msg, rfbAppleAutoFramebufferUpdate);
    ARDAppendU8(msg, 0u);
    ARDAppendU16BE(msg, 1u); // version
    ARDAppendU32BE(msg, intervalMicroseconds);
    ARDAppendU16BE(msg, 0u); // x
    ARDAppendU16BE(msg, 0u); // y
    ARDAppendU16BE(msg, width);
    ARDAppendU16BE(msg, height);
    return msg;
}

@end
