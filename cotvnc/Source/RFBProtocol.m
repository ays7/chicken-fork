/* RFBProtocol.m created by helmut on Tue 16-Jun-1998 */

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

#import "RFBProtocol.h"
#import "ARDMiscStatusReader.h"
#import "CARD8Reader.h"
#import "debug.h"
#import "FrameBuffer.h"
#import "FrameBufferUpdateReader.h"
#import "IServerData.h"
#import "PrefController.h"
#import "Profile.h"
#import "RFBServerInitReader.h"
#import "RFBConnection.h"
#import "ServerCutTextReader.h"
#import "SetColorMapEntriesReader.h"

/* This class essentially handles all messages from the server once the initial
 * handshaking has been completed. It also sends the initial messages with the
 * supported encodings and the pixel format to the server. */
@implementation RFBProtocol

- (id)initWithConnection:(RFBConnection*)aConnection serverInfo:(id)info
{
    return [self initWithConnection:aConnection serverInfo:info deferInitialSetup:NO];
}

- (id)initWithConnection:(RFBConnection*)aConnection serverInfo:(id)info deferInitialSetup:(BOOL)deferSetup
{
    if (self = [super init]) {
        connection = aConnection;
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol: Initializing post-handshake RFB protocol handling (deferSetup=%@)...",
                      connection, [connection fileDescriptor], deferSetup ? @"YES" : @"NO");
       
        if (!deferSetup) {
            [self sendInitialSetupWithPixelFormat:[info pixelFormatData]];
        }
		typeReader = [[CARD8Reader alloc] initTarget:self action:@selector(receiveType:)];
        msgTypeReader[rfbFramebufferUpdate] = [[FrameBufferUpdateReader alloc]
                initWithProtocol:self connection:connection];
        msgTypeReader[rfbSetColourMapEntries] = [[SetColorMapEntriesReader alloc] initWithProtocol:self connection:connection];
        msgTypeReader[rfbBell] = nil;
        msgTypeReader[rfbServerCutText] = [[ServerCutTextReader alloc]
                initWithProtocol:self connection:connection];
        msgTypeReader[rfbAppleMiscStatus] = [[ARDMiscStatusReader alloc]
                initWithProtocol:self connection:connection];

        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol: Setting socket reader to typeReader (CARD8Reader)...", connection, [connection fileDescriptor]);
        [connection setReader: typeReader];

        [[NSNotificationCenter defaultCenter] addObserver:self
                 selector:@selector(encodingsChanged:)
                     name:ProfileEncodingsChangedMsg
                   object:[connection profile]];
	}
    return self;
}

- (void)sendInitialSetupWithPixelFormat:(rfbPixelFormat *)aFormat
{
    [self setPixelFormat:aFormat];
    [self setEncodings];
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (ARDQualityMode)effectiveArdQualityMode
{
    id<IServerData> server = [connection server];
    if (server &&
        ([server remoteProtocol] == RemoteProtocolARD ||
         [server remoteProtocol] == RemoteProtocolVNC) &&
        [server respondsToSelector:@selector(ardQualityMode)]) {
        return (ARDQualityMode)[server ardQualityMode];
    }
    return ARDQualityModeProfile;
}

/* Sends the list of supported encodings to the server. Note that it only
 * buffers the message, without actually writing it. It is assumed that a
 * subsequent message will be written without buffering. */
- (void)setEncodings
{
    Profile* profile = [connection profile];
    ARDQualityMode ardQuality = [self effectiveArdQualityMode];
    BOOL isApple889 = [connection negotiatedApple889];
    BOOL wantsMediaStream = isApple889 && [connection wantsAppleMediaStream];
    if (wantsMediaStream) {
        CARD32 encList[16];
        CARD16 count = 0;
        encList[count++] = rfbEncodingAppleMediaStream;
        encList[count++] = rfbEncodingRaw;
        encList[count++] = rfbEncodingAppleCursorPosition;
        encList[count++] = rfbEncodingAppleDisplayInfo;
        encList[count++] = rfbEncodingAppleRekey;
        encList[count++] = rfbEncodingAppleDisplayLayout;
        encList[count++] = rfbEncodingAppleVendorKeysyms;
        encList[count++] = rfbEncodingAppleKeyboardSource;
        encList[count++] = rfbEncodingDesktopSize;
        encList[count++] = rfbEncodingLastRect;
        encList[count++] = rfbEncodingZRLE;
        if (![connection viewOnly]) {
            encList[count++] = rfbEncodingPointerPos;
            encList[count++] = rfbEncodingRichCursor;
        }

        rfbSetEncodingsMsg msg;
        memset(&msg, 0, sizeof(msg));
        msg.type = rfbSetEncodings;
        msg.nEncodings = htons(count);
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol setEncodings (High Performance): sending %d encodings (0x3f2 first)...",
                      connection, [connection fileDescriptor], count);
        [connection writeBufferedBytes:(unsigned char *)&msg length:sizeof(msg)];
        for (CARD16 i = 0; i < count; i++) {
            CARD32 enc = htonl(encList[i]);
            [connection writeBufferedBytes:(unsigned char *)&enc length:sizeof(CARD32)];
        }
        return;
    }
    if (ardQuality != ARDQualityModeProfile) {
        CARD32 encList[32];
        CARD16 count = 0;

        encList[count++] = rfbEncodingCopyRect;
        if (ardQuality == ARDQualityModeHigh) {
            encList[count++] = rfbEncodingZRLE;
            encList[count++] = rfbEncodingZlib;
            encList[count++] = rfbEncodingHextile;
            encList[count++] = rfbEncodingRaw;
        } else if (ardQuality == ARDQualityModeBalanced) {
            encList[count++] = rfbEncodingTight;
            encList[count++] = rfbEncodingQualityLevel5;
            encList[count++] = rfbEncodingZRLE;
            encList[count++] = rfbEncodingZlib;
            encList[count++] = rfbEncodingHextile;
            encList[count++] = rfbEncodingRaw;
        } else { // ARDQualityModeFast
            encList[count++] = rfbEncodingTight;
            encList[count++] = rfbEncodingQualityLevel3;
            encList[count++] = rfbEncodingZRLE;
            encList[count++] = rfbEncodingZlib;
            encList[count++] = rfbEncodingHextile;
            encList[count++] = rfbEncodingRaw;
        }

        encList[count++] = rfbEncodingDesktopName;
        encList[count++] = rfbEncodingLastRect;
        encList[count++] = rfbEncodingDesktopSize;
        if (!isApple889) {
            encList[count++] = rfbEncodingExtendedClipboard;
        }
        if (![connection viewOnly]) {
            encList[count++] = rfbEncodingPointerPos;
            encList[count++] = rfbEncodingRichCursor;
        }
        if (isApple889) {
            encList[count++] = rfbEncodingAppleCursorPosition;
            encList[count++] = rfbEncodingAppleDisplayInfo;
            encList[count++] = rfbEncodingAppleRekey;
            encList[count++] = rfbEncodingAppleDisplayLayout;
            encList[count++] = rfbEncodingAppleVendorKeysyms;
            encList[count++] = rfbEncodingAppleKeyboardSource;
        }

        rfbSetEncodingsMsg msg;
        memset(&msg, 0, sizeof(msg));
        msg.type = rfbSetEncodings;
        msg.nEncodings = htons(count);
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol setEncodings (quality=%ld, apple889=%@): sending %d encodings...",
                      connection, [connection fileDescriptor], (long)ardQuality, isApple889 ? @"YES" : @"NO", count);
        [connection writeBufferedBytes:(unsigned char*)&msg length:sizeof(msg)];
        for (CARD16 i = 0; i < count; i++) {
            CARD32 enc = htonl(encList[i]);
            [connection writeBufferedBytes:(unsigned char*)&enc length:sizeof(CARD32)];
        }
        return;
    }

    CARD16 i;
    CARD16 baseCount = [profile numEnabledEncodingsIfViewOnly:[connection viewOnly]];
    static const CARD32 kAppleMetaEncodings[] = {
        rfbEncodingAppleCursorPosition,
        rfbEncodingAppleDisplayInfo,
        rfbEncodingAppleRekey,
        rfbEncodingAppleDisplayLayout,
        rfbEncodingAppleVendorKeysyms,
        rfbEncodingAppleKeyboardSource,
    };
    CARD16 appleCount = isApple889 ? (CARD16)(sizeof(kAppleMetaEncodings) / sizeof(kAppleMetaEncodings[0])) : 0;
    CARD16 totalCount = baseCount + appleCount;
    rfbSetEncodingsMsg msg;
    memset(&msg, 0, sizeof(msg));

    msg.type = rfbSetEncodings;
    msg.nEncodings = htons(totalCount);
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol sendType: sent client message type %u (rfbSetEncodings)", connection, [connection fileDescriptor], rfbSetEncodings);
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol setEncodings: sending %d encodings (apple889=%@)...", connection, [connection fileDescriptor], totalCount, isApple889 ? @"YES" : @"NO");
    [connection writeBufferedBytes:(unsigned char*)&msg length:sizeof(msg)];

    for(i=0; i<baseCount; i++) {
        CARD32  encVal = [profile encodingAtIndex:i];
        CARD32  enc = htonl(encVal);
        DiagnosticLog(DiagnosticLogLevelBasic, @"  Encoding #%d: %u (0x%X)", i, encVal, encVal);
        [connection writeBufferedBytes:(unsigned char*)&enc
                                length:sizeof(CARD32)];
    }
    for (i = 0; i < appleCount; i++) {
        CARD32 encVal = kAppleMetaEncodings[i];
        CARD32 enc = htonl(encVal);
        DiagnosticLog(DiagnosticLogLevelBasic, @"  Apple Encoding #%d: %u (0x%X)", baseCount + i, encVal, encVal);
        [connection writeBufferedBytes:(unsigned char*)&enc
                                length:sizeof(CARD32)];
    }
}

- (void)encodingsChanged:(NSNotification *)notif
{
    [self setEncodings];
    [connection writeBuffer];
}

/* Sends the pixel format to the server. Note that it buffers without writing.
 * It is assumed that a later message will do a non-buffered write. */
- (void)setPixelFormat:(rfbPixelFormat*)aFormat
{
    Profile* profile = [connection profile];
    rfbSetPixelFormatMsg	msg;
    memset(&msg, 0, sizeof(msg));

    msg.type = rfbSetPixelFormat;
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol sendType: sent client message type %u (rfbSetPixelFormat)", connection, [connection fileDescriptor], rfbSetPixelFormat);
    aFormat->trueColour = YES;
    ARDQualityMode ardQuality = [self effectiveArdQualityMode];
    if (ardQuality == ARDQualityModeFast) {
        // Apple Quartz 16-bit RGB555 (5-5-5) supported by screensharingd
        aFormat->bitsPerPixel = 16;
        aFormat->depth = 15;
        aFormat->bigEndian = [FrameBuffer bigEndian];
        aFormat->trueColour = YES;
        aFormat->redMax = 31;
        aFormat->greenMax = 31;
        aFormat->blueMax = 31;
        aFormat->redShift = 10;
        aFormat->greenShift = 5;
        aFormat->blueShift = 0;
    } else if (ardQuality == ARDQualityModeHigh || ardQuality == ARDQualityModeBalanced) {
        [[PrefController sharedController] getLocalPixelFormat:aFormat];
        aFormat->bigEndian = [FrameBuffer bigEndian];
        aFormat->trueColour = YES;
    } else if([profile useServerNativeFormat]) {
        if(!aFormat->redMax || !aFormat->bitsPerPixel) {
            NSLog(@"Server proposes invalid format: redMax = %d, bitsPerPixel = %d, using local format",
                  aFormat->redMax, aFormat->bitsPerPixel);
            [[PrefController sharedController] getLocalPixelFormat:aFormat];
            aFormat->bigEndian = [FrameBuffer bigEndian];
        }
    } else {
       	[profile getPixelFormat:aFormat];
        aFormat->bigEndian = [FrameBuffer bigEndian];
    }

    // macOS screensharingd only supports 16-bit or 32-bit true color pixel formats;
    // asking for 8-bit causes it to log "Only 16 or 32 bit pixels supported" and close.
    if ([connection isAppleServer] && aFormat->bitsPerPixel < 16) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Clamping %d-bit pixel format to 32-bit for Apple server.",
                      connection, [connection fileDescriptor], aFormat->bitsPerPixel);
        [[PrefController sharedController] getLocalPixelFormat:aFormat];
        aFormat->bigEndian = [FrameBuffer bigEndian];
        aFormat->trueColour = YES;
    }

    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBProtocol setPixelFormat: bpp=%d depth=%d bigEndian=%d trueColour=%d redMax=%d greenMax=%d blueMax=%d redShift=%d greenShift=%d blueShift=%d",
           connection, [connection fileDescriptor],
           aFormat->bitsPerPixel, aFormat->depth, aFormat->bigEndian, aFormat->trueColour,
           aFormat->redMax, aFormat->greenMax, aFormat->blueMax,
           aFormat->redShift, aFormat->greenShift, aFormat->blueShift);
    
    memcpy(&msg.format, aFormat, sizeof(rfbPixelFormat));
    msg.format.redMax = htons(msg.format.redMax);
    msg.format.greenMax = htons(msg.format.greenMax);
    msg.format.blueMax = htons(msg.format.blueMax);
    [connection writeBufferedBytes:(unsigned char*)&msg
                            length:sz_rfbSetPixelFormatMsg];
}

- (FrameBufferUpdateReader*)frameBufferUpdateReader
{
    return msgTypeReader[rfbFramebufferUpdate];
}

- (void)setFrameBuffer:(FrameBuffer *)aBuffer
{
    [msgTypeReader[rfbFramebufferUpdate] setFrameBuffer:aBuffer];
}

- (void)messageReaderDone
{
    [connection setReader:typeReader];
}

- (void)receiveType:(NSNumber*)type
{
    unsigned t = [type unsignedIntValue];
    DiagnosticLogLevel reqLevel = (t == 0 || t == rfbAppleMiscStatus) ? DiagnosticLogLevelVerbose : DiagnosticLogLevelBasic;
    if (IsDiagnosticLoggingEnabled(reqLevel)) {
        NSString *typeName = @"Unknown";
        switch (t) {
            case rfbFramebufferUpdate:   typeName = @"rfbFramebufferUpdate"; break;
            case rfbSetColourMapEntries: typeName = @"rfbSetColourMapEntries"; break;
            case rfbBell:                typeName = @"rfbBell"; break;
            case rfbServerCutText:       typeName = @"rfbServerCutText"; break;
            case rfbAppleMiscStatus:     typeName = @"rfbAppleMiscStatus"; break;
        }
        DiagnosticLog(reqLevel, @"[Conn %p fd=%d] RFBProtocol receiveType: received server message type %u (%@)", connection, [connection fileDescriptor], t, typeName);
    }

    if(t > MAX_MSGTYPE) {
        NSString    *lastEnc = nil;
        NSString    *errorStr;

        if (lastMessage == rfbFramebufferUpdate)
            lastEnc = [msgTypeReader[rfbFramebufferUpdate] lastEncodingName];

        if (lastEnc) {
            NSString    *fmt;
            
            fmt = NSLocalizedString(@"UnknownMessageTypeLastEncoding", nil);
            errorStr = [NSString stringWithFormat:fmt, type, lastEnc];
        } else {
            NSString    *fmt = NSLocalizedString(@"UnknownMessageType", nil);
            errorStr = [NSString stringWithFormat:fmt, type];
        }
        [connection terminateConnection:errorStr];
    } else if(t == rfbBell) {
        NSBeep();
        [connection setReader:typeReader];
    } else {
        [msgTypeReader[t] readMessage];
    }

    lastMessage = t;
}

@end
