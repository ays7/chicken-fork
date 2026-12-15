//
//  ARDPseudoEncodingReader.m
//  Chicken Fork
//
//  EncodingReader handling Apple RFB 003.889 pseudo-encodings.
//

#import "ARDPseudoEncodingReader.h"
#import "ARDDisplayLayout.h"
#import "ARDRecordLayer.h"
#import "ByteBlockReader.h"
#import "CARD16Reader.h"
#import "FrameBufferUpdateReader.h"
#import "RFBConnection.h"
#import "debug.h"

static const uint32_t kARDMaxCursorImagePayload = (1u << 20); // 1 MiB

@implementation ARDPseudoEncodingReader

- (void)readEncoding
{
    switch (_appleEncoding) {
        case rfbEncodingAppleRekey: {
            ByteBlockReader *r = [[ByteBlockReader alloc] initTarget:self
                                                              action:@selector(_gotRekeyBody:)
                                                                size:(unsigned int)kARDRecordRekeyBodyLength];
            [connection setReader:r];
            break;
        }
        case rfbEncodingAppleDisplayInfo: {
            // 10-byte header ending in u16 screen count, followed by count * 0x1c bytes
            ByteBlockReader *r = [[ByteBlockReader alloc] initTarget:self
                                                              action:@selector(_gotDisplayInfoHeader:)
                                                                size:10];
            [connection setReader:r];
            break;
        }
        case rfbEncodingAppleCursorImage: {
            // u32 cacheID + u32 deflatedLength + deflatedBytes
            ByteBlockReader *r = [[ByteBlockReader alloc] initTarget:self
                                                              action:@selector(_gotCursorImageHeader:)
                                                                size:8];
            [connection setReader:r];
            break;
        }
        case rfbEncodingAppleDisplayLayout:
        case rfbEncodingAppleUserInfo:
        case rfbEncodingAppleVendorKeysyms:
        case rfbEncodingAppleKeyboardSource:
        case rfbEncodingAppleDeviceInfo:
        case rfbEncodingAppleMediaStream:
        default: {
            CARD16Reader *lenReader = [[CARD16Reader alloc] initTarget:self action:@selector(_gotU16Length:)];
            [connection setReader:lenReader];
            break;
        }
    }
}

- (void)_gotRekeyBody:(NSData *)body
{
    [connection handleAppleRekeyData:body];
    [updater didRect:self];
}

- (void)_gotDisplayInfoHeader:(NSData *)header
{
    const uint8_t *b = (const uint8_t *)[header bytes];
    uint16_t count = (uint16_t)(((uint16_t)b[8] << 8) | (uint16_t)b[9]);
    unsigned int bodyLen = (unsigned int)count * 0x1cu;
    if (bodyLen == 0) {
        [updater didRect:self];
        return;
    }
    ByteBlockReader *r = [[ByteBlockReader alloc] initTarget:self action:@selector(_gotSkippedBody:) size:bodyLen];
    [connection setReader:r];
}

- (void)_gotCursorImageHeader:(NSData *)header
{
    const uint8_t *b = (const uint8_t *)[header bytes];
    uint32_t deflatedLen = ((uint32_t)b[4] << 24) | ((uint32_t)b[5] << 16) | ((uint32_t)b[6] << 8) | (uint32_t)b[7];
    if (deflatedLen == 0) {
        [updater didRect:self];
        return;
    }
    if (deflatedLen > kARDMaxCursorImagePayload) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDPseudoEncodingReader: Cursor image payload too large (%u bytes)", deflatedLen);
        [connection terminateConnection:NSLocalizedString(@"ProtocolError", nil)];
        return;
    }
    ByteBlockReader *r = [[ByteBlockReader alloc] initTarget:self action:@selector(_gotSkippedBody:) size:deflatedLen];
    [connection setReader:r];
}

- (void)_gotU16Length:(NSNumber *)lenNum
{
    unsigned int len = [lenNum unsignedIntValue];
    if (len == 0) {
        [updater didRect:self];
        return;
    }
    SEL action = @selector(_gotSkippedBody:);
    if (_appleEncoding == rfbEncodingAppleDisplayLayout) {
        action = @selector(_gotDisplayLayoutBody:);
    } else if (_appleEncoding == rfbEncodingAppleMediaStream) {
        action = @selector(_gotMediaStreamBody:);
    }
    ByteBlockReader *r = [[ByteBlockReader alloc] initTarget:self action:action size:len];
    [connection setReader:r];
}

- (void)_gotMediaStreamBody:(NSData *)body
{
    [connection handleAppleMediaStreamData:body];
    [updater didRect:self];
}

- (void)_gotDisplayLayoutBody:(NSData *)body
{
    ARDDisplayLayout *layout = [ARDDisplayLayout layoutWithPayloadData:body];
    if (layout) {
        [connection handleAppleDisplayLayout:layout];
    } else {
        DiagnosticLog(DiagnosticLogLevelBasic, @"ARDPseudoEncodingReader: Stepped over unusable 0x451 DisplayLayout (%lu bytes)", (unsigned long)[body length]);
    }
    [updater didRect:self];
}

- (void)_gotSkippedBody:(NSData *)body
{
    (void)body;
    [updater didRect:self];
}

@end
