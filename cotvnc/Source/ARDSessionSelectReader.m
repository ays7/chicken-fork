//
//  ARDSessionSelectReader.m
//  Chicken Fork
//
//  Handles Apple RFB 003.889 Session Select (ClientInit 0x40 / ServerInit flag 0x04).
//

#import "ARDSessionSelectReader.h"
#import "ByteBlockReader.h"
#import "CARD16Reader.h"
#import "RFBConnection.h"
#import "debug.h"

static const NSUInteger kARDSessionSelectNameLength = 64;
static const NSUInteger kARDSessionSelectMaxLength  = 1024;

static inline uint16_t ARDSSReadU16BE(const uint8_t *p)
{
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint32_t ARDSSReadU32BE(const uint8_t *p)
{
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | (uint32_t)p[3];
}

static NSString *ARDSSDecodeName(const uint8_t *bytes, NSUInteger maxLen)
{
    NSUInteger len = 0;
    while (len < maxLen && bytes[len] != 0) {
        len++;
    }
    NSString *s = [[NSString alloc] initWithBytes:bytes length:len encoding:NSUTF8StringEncoding];
    return s ?: @"";
}

static NSData *ARDSSEncodeName(NSString *name)
{
    NSMutableData *out = [NSMutableData dataWithCapacity:kARDSessionSelectNameLength];
    NSUInteger len = [name length];
    NSUInteger idx = 0;
    while (idx < len) {
        NSRange charRange = [name rangeOfComposedCharacterSequenceAtIndex:idx];
        NSString *sub = [name substringWithRange:charRange];
        NSData *utf8 = [sub dataUsingEncoding:NSUTF8StringEncoding];
        if (!utf8 || [out length] + [utf8 length] >= kARDSessionSelectNameLength) {
            break;
        }
        [out appendData:utf8];
        idx = NSMaxRange(charRange);
    }
    if ([out length] < kARDSessionSelectNameLength) {
        [out increaseLengthBy:(kARDSessionSelectNameLength - [out length])];
    }
    return out;
}

@interface ARDSessionSelectOffer ()
@property (nonatomic, readwrite) uint16_t version;
@property (nonatomic, readwrite) ARDSessionSelectCommands commands;
@property (nonatomic, readwrite, copy) NSString *consoleUser;
@end

@implementation ARDSessionSelectOffer

+ (nullable instancetype)offerWithBodyData:(NSData *)bodyData
{
    NSUInteger len = [bodyData length];
    // Minimum: u16 version (2) + u32 commands (4) + u32 zero (4) + >=1 byte name
    if (len < 11 || len > kARDSessionSelectMaxLength) {
        return nil;
    }
    const uint8_t *b = (const uint8_t *)[bodyData bytes];
    ARDSessionSelectOffer *offer = [[ARDSessionSelectOffer alloc] init];
    offer.version = ARDSSReadU16BE(b + 0);
    offer.commands = (ARDSessionSelectCommands)ARDSSReadU32BE(b + 2);
    NSUInteger nameAvail = MIN(kARDSessionSelectNameLength, len - 10);
    offer.consoleUser = ARDSSDecodeName(b + 10, nameAvail);
    return offer;
}

@end

@implementation ARDSessionSelectReader {
    __weak RFBConnection *_connection;
    void (^_offerCompletion)(ARDSessionSelectOffer * _Nullable offer);
    void (^_verdictCompletion)(BOOL accepted, ARDSessionSelectOffer * _Nullable declinedOffer);
}

- (instancetype)initWithConnection:(RFBConnection *)connection
{
    self = [super init];
    if (self) {
        _connection = connection;
    }
    return self;
}

- (void)readOfferWithCompletion:(void (^)(ARDSessionSelectOffer * _Nullable offer))completion
{
    _offerCompletion = [completion copy];
    CARD16Reader *lenReader = [[CARD16Reader alloc] initTarget:self action:@selector(_gotOfferLength:)];
    [_connection setReader:lenReader];
}

- (void)_gotOfferLength:(NSNumber *)lengthNum
{
    NSUInteger len = [lengthNum unsignedIntegerValue];
    if (len < 11 || len > kARDSessionSelectMaxLength) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDSessionSelectReader: Invalid offer length %lu", (unsigned long)len);
        void (^cb)(ARDSessionSelectOffer * _Nullable) = _offerCompletion;
        _offerCompletion = nil;
        if (cb) cb(nil);
        return;
    }
    ByteBlockReader *bodyReader = [[ByteBlockReader alloc] initTarget:self action:@selector(_gotOfferBody:) size:(unsigned int)len];
    [_connection setReader:bodyReader];
}

- (void)_gotOfferBody:(NSData *)bodyData
{
    ARDSessionSelectOffer *offer = [ARDSessionSelectOffer offerWithBodyData:bodyData];
    void (^cb)(ARDSessionSelectOffer * _Nullable) = _offerCompletion;
    _offerCompletion = nil;
    if (cb) cb(offer);
}

- (void)readVerdictWithCompletion:(void (^)(BOOL accepted, ARDSessionSelectOffer * _Nullable declinedOffer))completion
{
    _verdictCompletion = [completion copy];
    CARD16Reader *lenReader = [[CARD16Reader alloc] initTarget:self action:@selector(_gotVerdictLength:)];
    [_connection setReader:lenReader];
}

- (void)_gotVerdictLength:(NSNumber *)lengthNum
{
    NSUInteger len = [lengthNum unsignedIntegerValue];
    if (len < 4 || len > kARDSessionSelectMaxLength) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDSessionSelectReader: Invalid verdict length %lu", (unsigned long)len);
        void (^cb)(BOOL, ARDSessionSelectOffer * _Nullable) = _verdictCompletion;
        _verdictCompletion = nil;
        if (cb) cb(NO, nil);
        return;
    }
    ByteBlockReader *bodyReader = [[ByteBlockReader alloc] initTarget:self action:@selector(_gotVerdictBody:) size:(unsigned int)len];
    [_connection setReader:bodyReader];
}

- (void)_gotVerdictBody:(NSData *)bodyData
{
    const uint8_t *b = (const uint8_t *)[bodyData bytes];
    NSUInteger len = [bodyData length];
    uint8_t status = b[2];

    void (^cb)(BOOL, ARDSessionSelectOffer * _Nullable) = _verdictCompletion;
    _verdictCompletion = nil;

    if (status == 0) {
        if (cb) cb(YES, nil);
        return;
    }

    // Declined: remaining bytes after u16 version + u8 status + u8 pad hold an embedded length-prefixed offer.
    ARDSessionSelectOffer *declinedOffer = nil;
    if (len >= 6) {
        uint16_t offerLen = ARDSSReadU16BE(b + 4);
        if (6 + (NSUInteger)offerLen <= len) {
            NSData *sub = [NSData dataWithBytes:(b + 6) length:offerLen];
            declinedOffer = [ARDSessionSelectOffer offerWithBodyData:sub];
        }
    }
    if (cb) cb(NO, declinedOffer);
}

+ (NSData *)encodeAnswerWithCommand:(ARDSessionSelectCommand)command
                         viewerName:(NSString *)viewerName
                  sealedCredentials:(nullable NSData *)sealedCredentials
{
    BOOL hasCreds = (sealedCredentials != nil && [sealedCredentials length] == 128);
    uint16_t version = hasCreds ? 2u : 1u;

    NSMutableData *body = [NSMutableData dataWithCapacity:8 + kARDSessionSelectNameLength + (hasCreds ? 128 : 0)];
    uint16_t verBE = CFSwapInt16HostToBig(version);
    [body appendBytes:&verBE length:2];
    uint32_t zero32 = 0;
    [body appendBytes:&zero32 length:4];
    uint8_t cmdByte = (uint8_t)command;
    uint8_t padByte = 0;
    [body appendBytes:&cmdByte length:1];
    [body appendBytes:&padByte length:1];
    [body appendData:ARDSSEncodeName(viewerName ?: @"Chicken Fork")];
    if (hasCreds) {
        [body appendData:sealedCredentials];
    }

    NSMutableData *framed = [NSMutableData dataWithCapacity:2 + [body length]];
    uint16_t lenBE = CFSwapInt16HostToBig((uint16_t)[body length]);
    [framed appendBytes:&lenBE length:2];
    [framed appendData:body];
    return framed;
}

@end
