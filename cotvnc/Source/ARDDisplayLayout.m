//
//  ARDDisplayLayout.m
//  Chicken Fork
//
//  Parser for Apple RFB 003.889 DisplayLayout (0x451) pseudo-encoding.
//

#import "ARDDisplayLayout.h"
#import <math.h>

static const NSUInteger kARDDisplayLayoutHeaderLen = 0x14;
static const NSUInteger kARDDisplayLayoutRecordLen = 0x38;
static const NSUInteger kARDDisplayLayoutMaxScreens = 25;
static const uint64_t kARDDisplayLayoutMaxPixels = (1ULL << 26); // 64M pixels

static inline uint16_t ARDReadU16BE(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline int16_t ARDReadI16BE(const uint8_t *p)
{
    return (int16_t)ARDReadU16BE(p);
}

static inline uint32_t ARDReadU32BE(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static inline double ARDReadF64BE(const uint8_t *p)
{
    uint64_t bits = ((uint64_t)ARDReadU32BE(p) << 32) | (uint64_t)ARDReadU32BE(p + 4);
    double val = 0.0;
    memcpy(&val, &bits, sizeof(val));
    return val;
}

/// Normalizes DisplayLayout session flags across macOS releases that emitted them
/// in either big-endian or little-endian byte order (all defined bits live in the low byte).
static inline uint32_t ARDPlausibleFlags(uint32_t rawBE)
{
    uint32_t swapped = CFSwapInt32(rawBE);
    return ((rawBE & ~0xFFu) != 0 && (swapped & ~0xFFu) == 0) ? swapped : rawBE;
}

@interface ARDDisplayScreen ()
@property (nonatomic, readwrite) uint32_t displayID;
@property (nonatomic, readwrite) double density;
@property (nonatomic, readwrite) double serverScale;
@property (nonatomic, readwrite) NSInteger pointLeft;
@property (nonatomic, readwrite) NSInteger pointTop;
@property (nonatomic, readwrite) NSInteger pointWidth;
@property (nonatomic, readwrite) NSInteger pointHeight;
@property (nonatomic, readwrite) NSInteger pixelLeft;
@property (nonatomic, readwrite) NSInteger pixelTop;
@property (nonatomic, readwrite) NSInteger pixelWidth;
@property (nonatomic, readwrite) NSInteger pixelHeight;
@property (nonatomic, readwrite) ARDScreenFlags flags;
@end

@implementation ARDDisplayScreen
@end

@interface ARDDisplayLayout ()
@property (nonatomic, readwrite) uint16_t version;
@property (nonatomic, readwrite) NSInteger desktopPointWidth;
@property (nonatomic, readwrite) NSInteger desktopPointHeight;
@property (nonatomic, readwrite) NSInteger framebufferWidth;
@property (nonatomic, readwrite) NSInteger framebufferHeight;
@property (nonatomic, readwrite) BOOL hasCurrentScreen;
@property (nonatomic, readwrite) uint32_t currentScreenID;
@property (nonatomic, readwrite) ARDDisplayLayoutFlags flags;
@property (nonatomic, readwrite) NSArray<ARDDisplayScreen *> *screens;
@end

@implementation ARDDisplayLayout

+ (nullable instancetype)layoutWithPayloadData:(NSData *)payload
{
    NSUInteger len = [payload length];
    if (len < kARDDisplayLayoutHeaderLen) {
        return nil;
    }

    const uint8_t *b = (const uint8_t *)[payload bytes];
    uint16_t version = ARDReadU16BE(b + 0);
    NSInteger desktopW = (NSInteger)ARDReadU16BE(b + 2);
    NSInteger desktopH = (NSInteger)ARDReadU16BE(b + 4);
    NSInteger fbW = (NSInteger)ARDReadU16BE(b + 6);
    NSInteger fbH = (NSInteger)ARDReadU16BE(b + 8);
    uint32_t current = ARDReadU32BE(b + 10);
    uint32_t rawFlags = ARDReadU32BE(b + 14);
    ARDDisplayLayoutFlags flags = (ARDDisplayLayoutFlags)ARDPlausibleFlags(rawFlags);
    NSUInteger count = (NSUInteger)ARDReadU16BE(b + 18);

    if (count < 1 || count > kARDDisplayLayoutMaxScreens) {
        return nil;
    }
    if (len < kARDDisplayLayoutHeaderLen + count * kARDDisplayLayoutRecordLen) {
        return nil;
    }
    if (fbW <= 0 || fbH <= 0 || ((uint64_t)fbW * (uint64_t)fbH) > kARDDisplayLayoutMaxPixels) {
        return nil;
    }

    NSMutableArray<ARDDisplayScreen *> *screens = [NSMutableArray arrayWithCapacity:count];
    NSMutableSet<NSString *> *mirrorOrigins = [NSMutableSet set];

    for (NSUInteger i = 0; i < count; i++) {
        const uint8_t *rec = b + kARDDisplayLayoutHeaderLen + (i * kARDDisplayLayoutRecordLen);
        double statedDensity = ARDReadF64BE(rec + 0);
        double serverScale = ARDReadF64BE(rec + 8);
        uint32_t displayID = ARDReadU32BE(rec + 16);

        NSInteger ptTop = ARDReadI16BE(rec + 20);
        NSInteger ptLeft = ARDReadI16BE(rec + 22);
        NSInteger ptBottom = ARDReadI16BE(rec + 24);
        NSInteger ptRight = ARDReadI16BE(rec + 26);

        NSInteger pxTop = ARDReadI16BE(rec + 28);
        NSInteger pxLeft = ARDReadI16BE(rec + 30);
        NSInteger pxBottom = ARDReadI16BE(rec + 32);
        NSInteger pxRight = ARDReadI16BE(rec + 34);

        ARDScreenFlags screenFlags = (ARDScreenFlags)ARDReadU32BE(rec + 36);

        NSInteger ptW = ptRight - ptLeft;
        NSInteger ptH = ptBottom - ptTop;
        NSInteger pxW = pxRight - pxLeft;
        NSInteger pxH = pxBottom - pxTop;
        if (ptW <= 0 || ptH <= 0 || pxW <= 0 || pxH <= 0) {
            continue;
        }

        if ((screenFlags & ARDScreenFlagInMirrorSet) != 0) {
            NSString *originKey = [NSString stringWithFormat:@"%ld,%ld", (long)ptLeft, (long)ptTop];
            if ([mirrorOrigins containsObject:originKey]) {
                continue;
            }
            [mirrorOrigins addObject:originKey];
        }

        if (!isfinite(serverScale) || serverScale <= 0.0 || serverScale > 1.0) {
            serverScale = 1.0;
        }

        double density = statedDensity;
        if (!isfinite(density) || density < 1.0 || density > 4.0) {
            density = round(((double)pxW / (double)ptW) / serverScale);
            if (!isfinite(density) || density < 1.0 || density > 4.0) {
                continue;
            }
        }

        ARDDisplayScreen *screen = [[ARDDisplayScreen alloc] init];
        screen.displayID = displayID;
        screen.density = density;
        screen.serverScale = serverScale;
        screen.pointLeft = ptLeft;
        screen.pointTop = ptTop;
        screen.pointWidth = ptW;
        screen.pointHeight = ptH;
        screen.pixelLeft = pxLeft;
        screen.pixelTop = pxTop;
        screen.pixelWidth = pxW;
        screen.pixelHeight = pxH;
        screen.flags = screenFlags;
        [screens addObject:screen];
    }

    if ([screens count] == 0) {
        return nil;
    }

    ARDDisplayLayout *layout = [[ARDDisplayLayout alloc] init];
    layout.version = version;
    layout.desktopPointWidth = desktopW;
    layout.desktopPointHeight = desktopH;
    layout.framebufferWidth = fbW;
    layout.framebufferHeight = fbH;
    layout.hasCurrentScreen = (current != UINT32_MAX);
    layout.currentScreenID = current;
    layout.flags = flags;
    layout.screens = [screens copy];
    return layout;
}

- (CGFloat)effectiveBackingScale
{
    if (_hasCurrentScreen) {
        for (ARDDisplayScreen *s in _screens) {
            if (s.displayID == _currentScreenID) {
                return (CGFloat)s.density;
            }
        }
    }
    for (ARDDisplayScreen *s in _screens) {
        if ((s.flags & ARDScreenFlagMain) != 0) {
            return (CGFloat)s.density;
        }
    }
    ARDDisplayScreen *first = [_screens firstObject];
    return first ? (CGFloat)first.density : 1.0;
}

- (BOOL)isOnVirtualDisplay
{
    return (_flags & ARDDisplayLayoutFlagOnVirtualDisplay) != 0;
}

- (BOOL)isOnConsole
{
    return (_flags & ARDDisplayLayoutFlagOnConsole) != 0;
}

- (BOOL)isLockScreen
{
    return (_flags & ARDDisplayLayoutFlagLockScreen) != 0;
}

- (BOOL)isLoginWindow
{
    return (_flags & ARDDisplayLayoutFlagLoginWindow) != 0;
}

@end
