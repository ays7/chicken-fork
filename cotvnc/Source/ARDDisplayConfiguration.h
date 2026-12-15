//
//  ARDDisplayConfiguration.h
//  Chicken Fork
//
//  Apple RFB 003.889 client control message builders:
//  ViewerInfo (0x21), SetMode (0x0a), SetEncryption (0x12),
//  AutoFrameBufferUpdate (0x09), and SetDisplayConfiguration (0x1d).
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint16_t, ARDViewerMode) {
    ARDViewerModeObserve          = 0,
    ARDViewerModeControl          = 1,
    ARDViewerModeExclusiveControl = 2,
};

typedef struct {
    uint32_t pixelWidth;
    uint32_t pixelHeight;
    uint32_t pointWidth;
    uint32_t pointHeight;
    double   refreshRate;
    BOOL     isHDR;
} ARDVirtualDisplayMode;

@interface ARDDisplayConfiguration : NSObject

/// Canonical opening mode (1920x1080 @2x = 3840x2160 pixels, 30 Hz, SDR).
+ (ARDVirtualDisplayMode)openingMode;

/// Computes a macOS-safe virtual display mode covering pointSize at integer scale (1 or 2),
/// clamped within [800x600 .. 3840x2160] backing pixels with even pixel dimensions.
+ (ARDVirtualDisplayMode)modeFittingPointSize:(NSSize)pointSize backingScale:(CGFloat)backingScale;

/// Extended variant supporting 60 Hz refresh rate (High Performance) and 16-point alignment (Mode 5 Constrained).
+ (ARDVirtualDisplayMode)modeFittingPointSize:(NSSize)pointSize
                                 backingScale:(CGFloat)backingScale
                                  refreshRate:(double)refreshRate
                              alignTo16Points:(BOOL)align16;

/// Builds SetDisplayConfiguration (0x1d) for a single virtual display.
+ (NSData *)setDisplayConfigurationMessageForMode:(ARDVirtualDisplayMode)mode dynamic:(BOOL)dynamic;

/// Builds ViewerInfo (0x21, 66 bytes) advertising server message types 0x00, 0x02, 0x03, and 0x14 (MiscStatus).
+ (NSData *)viewerInfoMessage;

/// Builds SetMode (0x0a, 4 bytes).
+ (NSData *)setModeMessage:(ARDViewerMode)mode;

/// Builds SetEncryption Cmd 1 (0x12, 12 bytes) requesting the server to draw a fresh key and send 0x44f rekey.
+ (NSData *)setEncryptionStartMessage;

/// Builds SetEncryption Cmd 2 (0x12, 8 bytes) instructing the server to decrypt subsequent client-to-server records.
+ (NSData *)setEncryptionEnableInboundMessage;

/// Builds AutoFrameBufferUpdate (0x09, 16 bytes). Pass intervalMicroseconds = 0 for immediate pushes,
/// or UINT32_MAX to disable pushes.
+ (NSData *)autoFramebufferUpdateMessageWithIntervalMicroseconds:(uint32_t)intervalMicroseconds
                                                           width:(uint16_t)width
                                                          height:(uint16_t)height;

@end

NS_ASSUME_NONNULL_END
