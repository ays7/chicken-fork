/* RFBServerInitReader.m created by helmut on Tue 16-Jun-1998 */

/* Copyright (C) 1998-2000  Helmut Maierhofer <helmut.maierhofer@chello.at>
 *
 * This program is free software; you can redistribute it and/or modify
 * it under the terms of the GNU General Public License as published by
 * the Free Software Foundation; either version 2 of the License, or
 * (at your option) any later version.
 *
 * This program is distributed in the hope that it will be useful,
 * but WITHOUT ANY WARRANTY; without even the implied warranty of
 * MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
 * GNU General Public License for more details.
 *
 * You should have received a copy of the GNU General Public License
 * along with this program; if not, write to the Free Software
 * Foundation, Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA
 *
 */

#import "RFBServerInitReader.h"
#import "ByteBlockReader.h"
#import "RFBConnection.h"
#import "RFBHandshaker.h"
#import "RFBStringReader.h"
#import "debug.h"

@implementation ServerInitMessage

- (void)setFixed:(NSData*)data
{
    memcpy(&fixed, [data bytes], MIN([data length], sizeof(fixed)));
    fixed.framebufferWidth = ntohs(fixed.framebufferWidth);
    fixed.framebufferHeight = ntohs(fixed.framebufferHeight);
    fixed.format.redMax = ntohs(fixed.format.redMax);
    fixed.format.greenMax = ntohs(fixed.format.greenMax);
    fixed.format.blueMax = ntohs(fixed.format.blueMax);
}

- (rfbPixelFormat *)pixelFormatData
{
    return &fixed.format;
}

- (void)setName:(NSString*)aName
{
    name = aName;
}

- (NSString*)name
{
    return name;
}

- (NSSize)size
{
    NSSize s;

    s.width = fixed.framebufferWidth;
    s.height = fixed.framebufferHeight;
    return s;
}

- (void)setAppleExtendedFlags:(uint32_t)flags acceptedMessages:(const uint8_t *)bitmap
{
    hasAppleExtendedInit = YES;
    appleServerFlags = flags;
    if (bitmap) {
        memcpy(appleAcceptedMessages, bitmap, sizeof(appleAcceptedMessages));
    } else {
        memset(appleAcceptedMessages, 0, sizeof(appleAcceptedMessages));
    }
}

- (BOOL)hasAppleExtendedInit
{
    return hasAppleExtendedInit;
}

- (uint32_t)appleServerFlags
{
    return appleServerFlags;
}

- (BOOL)supportsAppleMessageType:(uint8_t)msgType
{
    if (!hasAppleExtendedInit) {
        return NO;
    }
    unsigned int byteIndex = msgType / 8;
    unsigned int bitIndex = msgType % 8;
    if (byteIndex >= sizeof(appleAcceptedMessages)) {
        return NO;
    }
    return (appleAcceptedMessages[byteIndex] & (uint8_t)(0x80u >> bitIndex)) != 0;
}

@end

@implementation RFBServerInitReader

- (id)initWithConnection: (RFBConnection *)aConnection
          andHandshaker: (RFBHandshaker *)aHandshaker
{
    if (self = [super init]) {
        connection = aConnection;
        handshaker = aHandshaker;
        nameReader = [[RFBStringReader alloc] initTarget:self
                action:@selector(setName:) connection: connection];
        msg = [[ServerInitMessage alloc] init];
        pendingNameLength = 0;
    }
    return self;
}

- (void)readServerInit
{
    ByteBlockReader *blockReader;

    blockReader = [[ByteBlockReader alloc] initTarget:self
            action:@selector(setBlock:) size:24];
    [connection setReader:blockReader];
}

- (void)setBlock:(NSData*)theBlock
{
    [msg setFixed:theBlock];
    const uint8_t *bytes = (const uint8_t *)[theBlock bytes];
    uint32_t rawNameLen = 0;
    memcpy(&rawNameLen, bytes + 20, sizeof(rawNameLen));
    pendingNameLength = ntohl(rawNameLen);

    if (pendingNameLength == 0) {
        [self setName:@""];
        return;
    }

    ByteBlockReader *rawNameReader = [[ByteBlockReader alloc] initTarget:self
                                                                  action:@selector(setRawNameData:)
                                                                    size:pendingNameLength];
    [connection setReader:rawNameReader];
}

- (void)setRawNameData:(NSData *)nameData
{
    NSData *displayNameData = nameData;
    const uint8_t *bytes = (const uint8_t *)[nameData bytes];
    NSUInteger len = [nameData length];

    // Apple Extended ServerInit packs: 00 00 | u32 flags | 16-byte accepted-messages bitmap | UTF-8 desktop name
    // inside the single ServerInit nameLength payload.
    if ([connection negotiatedApple889] && len >= 22 && bytes[0] == 0x00 && bytes[1] == 0x00) {
        uint32_t rawFlags = 0;
        memcpy(&rawFlags, bytes + 2, sizeof(rawFlags));
        uint32_t flags = ntohl(rawFlags);
        const uint8_t *bitmap = bytes + 6;
        [msg setAppleExtendedFlags:flags acceptedMessages:bitmap];

        DiagnosticLog(DiagnosticLogLevelBasic,
                      @"Apple Extended ServerInit: flags=0x%08X, bitmap=%02X %02X %02X %02X %02X..., encryption=%@, virtualDisplay=%@",
                      flags, bitmap[0], bitmap[1], bitmap[2], bitmap[3], bitmap[4],
                      [msg supportsAppleMessageType:rfbAppleSetEncryption] ? @"YES" : @"NO",
                      [msg supportsAppleMessageType:rfbAppleSetDisplayConfiguration] ? @"YES" : @"NO");

        NSUInteger nameOffset = 22;
        NSUInteger nameLen = len - nameOffset;
        while (nameLen > 0 && bytes[nameOffset + nameLen - 1] == 0x00) {
            nameLen--;
        }
        displayNameData = [NSData dataWithBytes:(bytes + nameOffset) length:nameLen];
    }

    NSString *decoded = [[NSString alloc] initWithData:displayNameData encoding:NSUTF8StringEncoding];
    if (!decoded) {
        decoded = [[NSString alloc] initWithData:displayNameData encoding:NSISOLatin1StringEncoding];
    }
    [self setName:decoded ?: @""];
}

- (void)setName:(NSString*)aName
{
    [msg setName:aName];
    [handshaker setServerInit: msg];
}

@end
