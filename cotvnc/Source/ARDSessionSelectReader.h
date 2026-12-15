//
//  ARDSessionSelectReader.h
//  Chicken Fork
//
//  Handles Apple RFB 003.889 Session Select (ClientInit 0x40 / ServerInit flag 0x04).
//

#import <Foundation/Foundation.h>

@class RFBConnection;

NS_ASSUME_NONNULL_BEGIN

typedef NS_ENUM(uint8_t, ARDSessionSelectCommand) {
    ARDSessionSelectCommandAskConsoleUser   = 0,
    ARDSessionSelectCommandConnectToConsole = 1,
    ARDSessionSelectCommandLogInAsSelf      = 2,
};

typedef NS_OPTIONS(uint32_t, ARDSessionSelectCommands) {
    ARDSessionSelectCommandBitAskConsoleUser   = (1u << 0),
    ARDSessionSelectCommandBitConnectToConsole = (1u << 1),
    ARDSessionSelectCommandBitLogInAsSelf      = (1u << 2),
};

@interface ARDSessionSelectOffer : NSObject

@property (nonatomic, readonly) uint16_t version;
@property (nonatomic, readonly) ARDSessionSelectCommands commands;
@property (nonatomic, readonly, copy) NSString *consoleUser;

+ (nullable instancetype)offerWithBodyData:(NSData *)bodyData;

@end

@interface ARDSessionSelectReader : NSObject

- (instancetype)initWithConnection:(RFBConnection *)connection;

/// Reads an initial Session Select offer (u16 length + body) after ServerInit.
- (void)readOfferWithCompletion:(void (^)(ARDSessionSelectOffer * _Nullable offer))completion;

/// Reads a Session Select verdict (u16 length + body) after sending an answer.
/// If accepted == YES, session setup proceeds. If accepted == NO and declinedOffer != nil,
/// the server declined and re-sent the offer so the user can choose again.
- (void)readVerdictWithCompletion:(void (^)(BOOL accepted, ARDSessionSelectOffer * _Nullable declinedOffer))completion;

/// Encodes a Session Select reply for Command 0 (Ask Console User) or Command 2 (Log In As Self).
/// For Command 2, sealedCredentials must be the 128-byte AES-128-ECB encrypted credential block.
+ (NSData *)encodeAnswerWithCommand:(ARDSessionSelectCommand)command
                         viewerName:(NSString *)viewerName
                  sealedCredentials:(nullable NSData *)sealedCredentials;

@end

NS_ASSUME_NONNULL_END
