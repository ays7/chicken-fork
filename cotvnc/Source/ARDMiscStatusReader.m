//
//  ARDMiscStatusReader.m
//  Chicken Fork
//
//  Reads Apple RFB 003.889 MiscStatus (server message type 0x14):
//    u8 type (0x14, already consumed) | u8 pad | u16 bodyLen | body (u16 version, u16 command, ...)
//

#import "ARDMiscStatusReader.h"
#import "ByteBlockReader.h"
#import "RFBConnection.h"
#import "RFBProtocol.h"
#import "debug.h"

@implementation ARDMiscStatusReader {
    __weak RFBProtocol *_protocol;
    __weak RFBConnection *_connection;
    ByteBlockReader *_headerReader;
}

- (instancetype)initWithProtocol:(RFBProtocol *)protocol connection:(RFBConnection *)connection
{
    self = [super init];
    if (self) {
        _protocol = protocol;
        _connection = connection;
        _headerReader = [[ByteBlockReader alloc] initTarget:self action:@selector(_gotHeader:) size:3];
    }
    return self;
}

- (void)readMessage
{
    [_connection setReader:_headerReader];
}

- (void)_gotHeader:(NSData *)header
{
    const uint8_t *b = (const uint8_t *)[header bytes];
    // byte 0 = pad, bytes 1..2 = big-endian body length
    uint16_t bodyLen = (uint16_t)(((uint16_t)b[1] << 8) | (uint16_t)b[2]);
    if (bodyLen == 0) {
        [_protocol messageReaderDone];
        return;
    }
    ByteBlockReader *bodyReader = [[ByteBlockReader alloc] initTarget:self action:@selector(_gotBody:) size:bodyLen];
    [_connection setReader:bodyReader];
}

- (void)_gotBody:(NSData *)body
{
    if ([body length] >= 4) {
        const uint8_t *b = (const uint8_t *)[body bytes];
        uint16_t cmd = (uint16_t)(((uint16_t)b[2] << 8) | (uint16_t)b[3]);
        [_connection handleAppleMiscStatus:cmd];
    }
    [_protocol messageReaderDone];
}

@end
