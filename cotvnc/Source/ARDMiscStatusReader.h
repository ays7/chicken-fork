//
//  ARDMiscStatusReader.h
//  Chicken Fork
//
//  Reads Apple RFB 003.889 MiscStatus (server message type 0x14).
//

#import <Foundation/Foundation.h>

@class RFBConnection;
@class RFBProtocol;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint16_t, ARDMiscStatusCommand) {
    ARDMiscStatusSessionEndedByUser   = 1,
    ARDMiscStatusPasteboardChanged    = 2,
    ARDMiscStatusPasteboardDataNeeded = 3,
    ARDMiscStatusHeartbeat            = 4,
    ARDMiscStatusDisplaysAsleep       = 5,
    ARDMiscStatusDisplaysAwake        = 6,
    ARDMiscStatusControlAllowed       = 9,
    ARDMiscStatusObserveOnly          = 10,
    ARDMiscStatusPointerHidden        = 11,
    ARDMiscStatusPointerShown         = 12,
    ARDMiscStatusUserSessionChanged   = 17,
};

@interface ARDMiscStatusReader : NSObject

- (instancetype)initWithProtocol:(RFBProtocol *)protocol connection:(RFBConnection *)connection;
- (void)readMessage;

@end

NS_ASSUME_NONNULL_END
