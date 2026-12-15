//
//  ARDPseudoEncodingReader.h
//  Chicken Fork
//
//  EncodingReader handling Apple RFB 003.889 pseudo-encodings:
//  0x44d (DisplayInfo), 0x44e (UserInfo), 0x44f (Rekey), 0x450 (CursorImage),
//  0x451 (DisplayLayout), 0x453 (VendorKeysyms), 0x455 (KeyboardSource),
//  0x456 (DeviceInfo), and 0x3f2 (MediaStream).
//

#import "EncodingReader.h"
#import "rfbproto.h"

NS_ASSUME_NONNULL_BEGIN

@interface ARDPseudoEncodingReader : EncodingReader

@property (nonatomic, assign) CARD32 appleEncoding;

@end

NS_ASSUME_NONNULL_END
