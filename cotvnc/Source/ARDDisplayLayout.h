//
//  ARDDisplayLayout.h
//  Chicken Fork
//
//  Parser for Apple RFB 003.889 DisplayLayout (0x451) pseudo-encoding.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_OPTIONS(uint32_t, ARDDisplayLayoutFlags) {
    ARDDisplayLayoutFlagOnVirtualDisplay = 0x01,
    ARDDisplayLayoutFlagCurtain          = 0x02,
    ARDDisplayLayoutFlagOnConsole        = 0x04,
    ARDDisplayLayoutFlagLockScreen       = 0x08,
    ARDDisplayLayoutFlagLoginWindow      = 0x10,
};

typedef NS_OPTIONS(uint32_t, ARDScreenFlags) {
    ARDScreenFlagMain           = 0x01,
    ARDScreenFlagInMirrorSet    = 0x02,
    ARDScreenFlagDynamicVirtual = 0x04,
};

@interface ARDDisplayScreen : NSObject

@property (nonatomic, readonly) uint32_t displayID;
@property (nonatomic, readonly) double density;
@property (nonatomic, readonly) double serverScale;
@property (nonatomic, readonly) NSInteger pointLeft;
@property (nonatomic, readonly) NSInteger pointTop;
@property (nonatomic, readonly) NSInteger pointWidth;
@property (nonatomic, readonly) NSInteger pointHeight;
@property (nonatomic, readonly) NSInteger pixelLeft;
@property (nonatomic, readonly) NSInteger pixelTop;
@property (nonatomic, readonly) NSInteger pixelWidth;
@property (nonatomic, readonly) NSInteger pixelHeight;
@property (nonatomic, readonly) ARDScreenFlags flags;

@end

@interface ARDDisplayLayout : NSObject

@property (nonatomic, readonly) uint16_t version;
@property (nonatomic, readonly) NSInteger desktopPointWidth;
@property (nonatomic, readonly) NSInteger desktopPointHeight;
@property (nonatomic, readonly) NSInteger framebufferWidth;
@property (nonatomic, readonly) NSInteger framebufferHeight;
@property (nonatomic, readonly) BOOL hasCurrentScreen;
@property (nonatomic, readonly) uint32_t currentScreenID;
@property (nonatomic, readonly) ARDDisplayLayoutFlags flags;
@property (nonatomic, readonly) NSArray<ARDDisplayScreen *> *screens;

/// Effective backing scale (1.0 or 2.0) derived from the primary / active screen density.
@property (nonatomic, readonly) CGFloat effectiveBackingScale;
@property (nonatomic, readonly) BOOL isOnVirtualDisplay;
@property (nonatomic, readonly) BOOL isOnConsole;
@property (nonatomic, readonly) BOOL isLockScreen;
@property (nonatomic, readonly) BOOL isLoginWindow;

/// Parses the body following the u16 length prefix of an AppleDisplayLayout (0x451) rectangle.
/// Returns nil if the payload is malformed or contains no usable screens.
+ (nullable instancetype)layoutWithPayloadData:(NSData *)payload;

@end

NS_ASSUME_NONNULL_END
