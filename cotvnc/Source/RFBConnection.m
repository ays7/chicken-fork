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

#import "RFBConnection.h"
#import "ProtectedSecret.h"
#import "PowerPacingMath.h"
#import "ScrollWheelMath.h"
#import <zlib.h>
#import <openssl/crypto.h>
#import "AppDelegate.h"
#import "ARDDisplayConfiguration.h"
#import "ARDDisplayLayout.h"
#import "ARDMediaNegotiation.h"
#import "ARDMediaSession.h"
#import "ARDMiscStatusReader.h"
#import "ARDRecordLayer.h"
#import "ARDSessionSelectReader.h"
#import "ByteBlockReader.h"
#import "ClipboardCodec.h"
#import "ConnectionWaiter.h"
#define XK_MISCELLANY
#include "keysymdef.h"
#import "debug.h"
#import "EncodingReader.h"
#import "EventFilter.h"
#import "FrameBuffer.h"
#import "FrameBufferUpdateReader.h"

#import "IServerData.h"
#import "KeyEquivalent.h"
#import "KeyEquivalentManager.h"
#import "KeyEquivalentScenario.h"
#import "Keymap.h"
#import "PersistentServer.h"
#import "PrefController.h"
#import "Profile.h"
#import "ProfileDataManager.h"
#import "ProfileManager.h"
#import "RFBConnectionManager.h"
#import "RFBHandshaker.h"
#import "RFBProtocol.h"
#import "RFBServerInitReader.h"
#import "RFBView.h"
#import "Session.h"
#import "SshTunnel.h"
#define XK_MISCELLANY
#include "keysymdef.h"
#include <libc.h>
#include <netinet/ip.h>
#include <netinet/tcp.h>

// size of write buffer
#define BUFFER_SIZE 2048
#define READ_BUF_SIZE (1024*1024)

@interface RFBConnection (Private)

- (void)sendStringToServersClipboard:(const char *)cStr length:(unsigned)len;

@end

@implementation RFBConnection

// jason added for Jaguar check
+ (void)initialize {
    NSUserDefaults *standardUserDefaults = [NSUserDefaults standardUserDefaults];
	NSDictionary *dict = [NSDictionary dictionaryWithObjectsAndKeys: [NSNumber numberWithFloat: 0.0], @"FrameBufferUpdateSeconds", nil];
	
	[standardUserDefaults registerDefaults: dict];
}

- (id)initWithFileHandle:(NSFileHandle*)file server:(id<IServerData>)server
{
    if (self = [super init]) {
        ByteBlockReader *versionReader;

        _profile = [server profile];
        if (_profile == nil) {
            // Without a profile SetEncodings goes out empty, and a later
            // SetDesktopSize from a client that never announced DesktopSize
            // crashes TigerVNC's Xvnc.
            _profile = [[ProfileDataManager sharedInstance] defaultProfile];
        }

        currentReader = nil;

        server_ = server;
        _passwordSecret = [[server passwordSecret] copy];
        if ([server respondsToSelector:@selector(username)] && [[server username] length] > 0)
            username = [server username];
        
        _eventFilter = [[EventFilter alloc] init];
        [_eventFilter setConnection: self];

        versionReader = [[ByteBlockReader alloc] initTarget:self action:@selector(setServerVersion:)];
        [versionReader setBufferSize: 12];
        [self setReader:versionReader];

        socketHandler = file;
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(readData:) 	name:NSFileHandleDataAvailableNotification object:socketHandler];
        [socketHandler waitForDataInBackgroundAndNotify];

        serverSupportsExtendedClipboard = NO;
        serverClipboardFlags = 0;

        lastMouseX = -1;
        lastMouseY = -1;
        lastMouseMovement = [[NSDate alloc] init];

        _mouseMovedTrackingTag = 0;
        _lastUpdateRequestDate = nil;

        isReceivingUpdate = NO;
        bytesReceived = 0;

        lastDesktopSizeSent = NSZeroSize;
        lastDesktopSizeTime = nil;

        int     keepAliveTime = 5 * 60; // 5 minutes
        if (setsockopt([socketHandler fileDescriptor], IPPROTO_TCP,
                    TCP_KEEPALIVE, (char *)&keepAliveTime, sizeof(int)) < 0)
            NSLog(@"Error with setsockopt TCP_KEEPALIVE: %d", errno);

#if 1
        int     nodelay = 1;
        if (setsockopt([socketHandler fileDescriptor], IPPROTO_TCP, TCP_NODELAY,
                        (char *)&nodelay, sizeof(int)) < 0)
            NSLog(@"Error with setsockopt TCP_NODELAY: %d", errno);
#endif

        if (fcntl([socketHandler fileDescriptor], F_SETFL, O_NONBLOCK) == -1) {
            NSLog(@"Error setting non-blocking I/O: %d", errno);
            // :TODO: should bail here
        }

        writeBuffer = (unsigned char *)malloc(BUFFER_SIZE);
        bufferLen = 0;
        lastBufferedIsMouseMovement = NO;
	}
    return self;
}

- (void)dealloc
{
    [_passwordSecret clear];
    _passwordSecret = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];

    if (socketHandler) {
        [socketHandler closeFile]; // release is not sufficient because the
                                   // asynchronous reading seems to keep a retain
        socketHandler = nil;
    }
    free(writeBuffer);
}

- (int)fileDescriptor
{
    return socketHandler ? [socketHandler fileDescriptor] : -1;
}

- (void)closeConnection
{
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBConnection closeConnection called.", self, [self fileDescriptor]);
    [_frameUpdateTimer invalidate];
    _frameUpdateTimer = nil;
    [_mouseCoalesceTimer invalidate];
    _mouseCoalesceTimer = nil;
    _hasPendingMouseMove = NO;
    [autoPasteFallbackTimer invalidate];
    autoPasteFallbackTimer = nil;
    pendingAutoPaste = NO;

    if (socketHandler) {
        [[NSNotificationCenter defaultCenter] removeObserver:self
                                                        name:NSFileHandleDataAvailableNotification
                                                      object:socketHandler];
        [socketHandler closeFile];
        socketHandler = nil;
    }
    [_ardMediaSession stop];
    _ardMediaSession = nil;
    [rfbView clearVideoPixelBuffer];
    [_passwordSecret clear];
    _passwordSecret = nil;
    _ardRecordLayer = nil;
    _ardLoginKey = nil;
    _ardDisplayLayout = nil;
    _virtualDisplayActive = NO;
    _virtualDisplayOpening = NO;
    _highPerformanceMode = NO;
    _highPerformanceNeedsInitialResize = NO;
    _hasPendingMediaPorts = NO;
    _mediaOfferInFlight = NO;
    _awaitingAppleRekey = NO;
    _awaitingVirtualDisplayLayout = NO;
    _hasPendingVirtualDisplaySize = NO;
    _appleAutoUpdateArmed = NO;
    _hasSentAppleAutoInterval = NO;
    _lastSentAppleAutoIntervalUs = 0;

    [self removeMouseMovedTrackingRect];
    [rfbView setDelegate:nil];
    rfbView = nil;
    session = nil;
}

- (void)setRfbView:(RFBView *)view
{
    rfbView = view;
	[_eventFilter setView: rfbView];
    if (frameBuffer)
        [rfbView setFrameBuffer:frameBuffer];
}

- (void)setSession:(Session *)aSession
{
    session = aSession;
}

- (void)setPasswordSecret:(ProtectedSecret *)aPasswordSecret
{
    [_passwordSecret clear];
    _passwordSecret = [aPasswordSecret copy];
    
    [handshaker gotPassword];
}

- (void)setUsername:(NSString *)aUsername
{
    username = aUsername;
}

- (NSString *)username
{
    return username;
}

- (void)promptForUsernameAndPassword
{
    [session promptForUsernameAndPassword];
}

- (void)setSshTunnel:(SshTunnel *)tunnel
{
    sshTunnel = tunnel;
}

- (id<IServerData>)server
{
    return server_;
}

- (Profile*)profile
{
    return _profile;
}

- (int) protocolMajorVersion {
	return MIN(rfbProtocolMajorVersion, serverMajorVersion);
}

- (int) protocolMinorVersion {
    if (_negotiatedApple889)
        return rfbProtocolAppleMinorVersion;
    if (serverMajorVersion > rfbProtocolMajorVersion)
        return rfbProtocolMinorVersion;
    else
        return MIN(rfbProtocolMinorVersion, serverMinorVersion);
}

- (void)setReader:(ByteReader*)aReader
{
    currentReader = aReader;
    [aReader resetReader];
}

- (void)setServerVersion:(NSData*)aVersion
{
        // C-string version of server versions: 12 bytes + NULL
    char    cStr[13];

    [aVersion getBytes: cStr length: 12];
    cStr[12] = '\0';
	if (sscanf(cStr, rfbProtocolVersionFormat, &serverMajorVersion, &serverMinorVersion) < 2) {
        NSString *msg = ([server_ port] == 3389)
            ? NSLocalizedString(@"RFBProtocolMismatchRDP", nil)
            : NSLocalizedString(@"RFBProtocolMismatchGeneric", nil);
        [session terminateConnectionWithoutReconnect:msg];
        return;
    }
	
    // ARD/macOS Screen Sharing sends 889. Echo 3.889 when connecting in ARD mode
    // to opt into Apple extensions (Extended ServerInit capability bitmap & Curtain Mode);
    // downgrade to 3.8 in plain VNC mode.
	if (serverMajorVersion == 3 && serverMinorVersion == rfbProtocolAppleMinorVersion) {
        [self setIsAppleServer:YES];
        if ([server_ remoteProtocol] == RemoteProtocolARD) {
            _negotiatedApple889 = YES;
        } else {
            serverMinorVersion = 8;
        }
	}
	
	// Detect SetDesktopSize support (RFB 3.8+)
	_serverSupportsSetDesktopSize = (serverMajorVersion > 3 || (serverMajorVersion == 3 && serverMinorVersion >= 8));
	if (isAppleServer) {
		_serverSupportsSetDesktopSize = NO;
	}
	
    handshaker = [[RFBHandshaker alloc] initWithConnection: self];
	[handshaker handshake];
}

- (void)setCursor: (NSCursor *)aCursor
{
    if (![server_ viewOnly])
        [rfbView setServerCursorTo: aCursor];
}

- (BOOL)serverSupportsSetDesktopSize
{
    if (isAppleServer) {
        return (_virtualDisplayActive || (_virtualDisplayDesired && _serverSupportsVirtualDisplay)) && ![self viewOnly];
    }
    return _serverSupportsSetDesktopSize;
}

- (BOOL)receivedExternalResize
{
    return _receivedExternalResize;
}

- (void)terminateConnection:(NSString *)reason
{
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBConnection terminateConnection: %@", self, [self fileDescriptor], reason);
    [self setReader:nil]; // causes readData to stop
    [session terminateConnection:reason];
}

- (void)authenticationFailed:(NSString *)reason
{
    [session authenticationFailed:reason];
}

- (void)promptForPassword
{
    [session promptForPassword];
}

/* Creates a framebuffer and sets up rfbView for a given display size */
- (void)sizeDisplay:(NSSize)aSize withPixelFormat:(rfbPixelFormat *)pixf
{
    id frameBufferClass;

    frameBufferClass = [[PrefController sharedController] defaultFrameBufferClass];
    frameBuffer = [[frameBufferClass alloc] initWithSize:aSize andFormat:pixf];
	[frameBuffer setServerMajorVersion: serverMajorVersion minorVersion: serverMinorVersion];
	
    [rfbView setFrameBuffer:frameBuffer];
}

- (void)setDisplayName:(NSString*)aName
{
    [session setDisplayName:aName];
}

/* Handshaking has been completed */
- (void)start:(ServerInitMessage*)info
{
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBConnection start: Starting RFB session post-handshake...", self, [self fileDescriptor]);

    // Handshake and any ARD Session Select are complete; scrub connection-level password secret.
    [_passwordSecret clear];
    _passwordSecret = nil;

    _serverSupportsEncryption = _negotiatedApple889 &&
                                [info hasAppleExtendedInit] &&
                                [info supportsAppleMessageType:rfbAppleSetEncryption] &&
                                (_ardLoginKey != nil);
    _serverSupportsVirtualDisplay = _negotiatedApple889 &&
                                    [info hasAppleExtendedInit] &&
                                    [info supportsAppleMessageType:rfbAppleSetDisplayConfiguration];
    _serverSupportsMediaStream = _negotiatedApple889 &&
                                 [info hasAppleExtendedInit] &&
                                 [info supportsAppleMessageType:rfbAppleMediaOffer];

    ARDDisplayMode requestedDisplayMode = ARDDisplayModePhysical;
    if ([server_ respondsToSelector:@selector(ardDisplayMode)]) {
        requestedDisplayMode = (ARDDisplayMode)[server_ ardDisplayMode];
    }

    _virtualDisplayDesired = _negotiatedApple889 &&
                             ![self viewOnly] &&
                             (requestedDisplayMode == ARDDisplayModeVirtual ||
                              requestedDisplayMode == ARDDisplayModeHighPerformance);

    _highPerformanceMode = NO;
    _highPerformanceNeedsInitialResize = NO;
    _hasPendingMediaPorts = NO;
    _mediaOfferInFlight = NO;
    if (requestedDisplayMode == ARDDisplayModeHighPerformance && _negotiatedApple889 && ![self viewOnly]) {
        if (sshTunnel != nil) {
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] SSH tunnel active: falling back from High Performance (UDP) to Virtual Display (TCP RFB).", self, [self fileDescriptor]);
        } else if (_serverSupportsMediaStream && _serverSupportsVirtualDisplay) {
            _highPerformanceMode = YES;
            _highPerformanceNeedsInitialResize = YES;
        }
    }
    _virtualDisplayActive = NO;
    _virtualDisplayOpening = NO;
    _awaitingAppleRekey = NO;
    _awaitingVirtualDisplayLayout = NO;
    _hasPendingVirtualDisplaySize = NO;
    _appleAutoUpdateArmed = NO;
    _inputGatedForVirtualDisplayDecision = NO;

    if ([info pixelFormatData]) {
        _initialPixelFormat = *[info pixelFormatData];
    }

    rfbProtocol = [[RFBProtocol alloc] initWithConnection:self
                                               serverInfo:info
                                        deferInitialSetup:(_serverSupportsEncryption || _highPerformanceMode)];

    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBConnection start: Display size (%d x %d)", self, [self fileDescriptor], (int)[info size].width, (int)[info size].height);
    [self sizeDisplay:[info size] withPixelFormat:[info pixelFormatData]];
    [rfbProtocol setFrameBuffer:frameBuffer];
    [session setSize:[info size]];
    [rfbView setFrameBuffer:frameBuffer];
    [rfbView setDelegate:self];
    [session setupWindow];
    [session setDisplayName: [info name]];

    if (_virtualDisplayDesired && !_serverSupportsVirtualDisplay) {
        _inputGatedForVirtualDisplayDecision = YES;
        if ([session respondsToSelector:@selector(presentVirtualDisplayUnavailablePrompt)]) {
            [session presentVirtualDisplayUnavailablePrompt];
        }
    }

    handshaker = nil;
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBConnection start: Handshaker released.", self, [self fileDescriptor]);

    if (_negotiatedApple889) {
        NSData *viewerInfo = [ARDDisplayConfiguration viewerInfoMessage];
        NSData *setMode = [ARDDisplayConfiguration setModeMessage:[self viewOnly] ? ARDViewerModeObserve : ARDViewerModeControl];
        [self writeBufferedBytes:(unsigned char *)[viewerInfo bytes] length:(unsigned int)[viewerInfo length]];
        [self writeBufferedBytes:(unsigned char *)[setMode bytes] length:(unsigned int)[setMode length]];

        if (_serverSupportsEncryption) {
            _ardRecordLayer = [[ARDRecordLayer alloc] init];
            _awaitingAppleRekey = YES;
            NSData *encStart = [ARDDisplayConfiguration setEncryptionStartMessage];
            [self writeBufferedBytes:(unsigned char *)[encStart bytes] length:(unsigned int)[encStart length]];
            [self writeBuffer];
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Sent Apple prelude + SetEncryption Cmd 1; awaiting 0x44f rekey...", self, [self fileDescriptor]);
            return;
        }

        [self writeBuffer];
        if (_highPerformanceMode) {
            [rfbProtocol setPixelFormat:&_initialPixelFormat];
        }
        [self _completeApplePostEncryptionSetup];
        return;
    }

    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] RFBConnection start: Requesting initial non-incremental update...", self, [self fileDescriptor]);
    NSSize fbSize = [frameBuffer size];
    [self requestUpdate:NSMakeRect(0, 0, fbSize.width, fbSize.height) incremental:NO];
    if (_serverSupportsSetDesktopSize && ![self viewOnly] && [session window] && ![server_ fullscreen]) {
        [self writeSetDesktopSize:[[[session window] contentView] frame].size];
    }
}

- (void)_completeApplePostEncryptionSetup
{
    if (_virtualDisplayDesired && _serverSupportsVirtualDisplay) {
        _virtualDisplayOpening = YES;
        _awaitingVirtualDisplayLayout = YES;
        if (_highPerformanceMode) {
            NSWindow *win = [session window];
            CGFloat localScale = win ? [win backingScaleFactor] : 2.0;
            if (localScale < 1.0) localScale = 1.0;
            NSSize targetPt = win ? [[win contentView] frame].size : NSMakeSize(1920.0, 1080.0);
            BOOL align16 = ([self _effectiveBandwidthProfile] == ARDMediaBandwidthProfileConstrained);
            ARDVirtualDisplayMode mode = (targetPt.width >= 100.0 && targetPt.height >= 100.0)
                ? [ARDDisplayConfiguration modeFittingPointSize:targetPt backingScale:localScale refreshRate:60.0 alignTo16Points:align16]
                : [ARDDisplayConfiguration openingMode];
            NSData *cfg = [ARDDisplayConfiguration setDisplayConfigurationMessageForMode:mode dynamic:YES];
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] High Performance: sending SetDisplayConfiguration (%ux%u pt, %ux%u px, dynamic=YES) before SetEncodings (0x3f2)...",
                          self, [self fileDescriptor], mode.pointWidth, mode.pointHeight, mode.pixelWidth, mode.pixelHeight);
            _highPerformanceNeedsInitialResize = NO;
            [self writeBufferedBytes:(unsigned char *)[cfg bytes] length:(unsigned int)[cfg length]];
            [rfbProtocol setEncodings];
            [self writeBuffer];
            return;
        }
        ARDVirtualDisplayMode opening = [ARDDisplayConfiguration openingMode];
        NSData *cfg = [ARDDisplayConfiguration setDisplayConfigurationMessageForMode:opening dynamic:NO];
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Requesting canonical ARD Virtual Display (%ux%u @2x)...",
                      self, [self fileDescriptor], opening.pointWidth, opening.pointHeight);
        [self writeBufferedBytes:(unsigned char *)[cfg bytes] length:(unsigned int)[cfg length]];
        [self writeBuffer];
        return;
    }

    NSSize fbSize = [frameBuffer size];
    [self requestUpdate:NSMakeRect(0, 0, fbSize.width, fbSize.height) incremental:NO];
    [self _sendAppleAutoFramebufferUpdateForSize:fbSize];
}

- (void)_sendAppleAutoFramebufferUpdateForSize:(NSSize)fbSize
{
    if (!_negotiatedApple889 || fbSize.width <= 0 || fbSize.height <= 0) {
        return;
    }
    _hasSentAppleAutoInterval = NO;
    [self _syncAppleAutoFramebufferUpdateForSize:fbSize];
}

- (void)_syncAppleAutoFramebufferUpdate
{
    if (!frameBuffer) {
        return;
    }
    [self _syncAppleAutoFramebufferUpdateForSize:[frameBuffer size]];
}

- (void)_syncAppleAutoFramebufferUpdateForSize:(NSSize)fbSize
{
    if (!_negotiatedApple889 || _highPerformanceMode || _awaitingAppleRekey || _awaitingVirtualDisplayLayout) {
        return;
    }
    if (fbSize.width <= 0 || fbSize.height <= 0) {
        return;
    }

    uint32_t intervalUs = 0u;
    if (_displayPaused || _hasManualFrameBufferUpdates) {
        intervalUs = UINT32_MAX;
    } else if (_frameBufferUpdateSeconds > 0.0f) {
        double rawUs = (double)_frameBufferUpdateSeconds * 1000000.0;
        if (rawUs < 16667.0) {
            rawUs = 16667.0;
        } else if (rawUs > 5000000.0) {
            rawUs = 5000000.0;
        }
        intervalUs = (uint32_t)llround(rawUs);
    }

    if (_hasSentAppleAutoInterval && intervalUs == _lastSentAppleAutoIntervalUs) {
        return;
    }

    uint16_t w = (intervalUs == UINT32_MAX) ? 1 : (uint16_t)MIN((NSInteger)fbSize.width, 65535);
    uint16_t h = (intervalUs == UINT32_MAX) ? 1 : (uint16_t)MIN((NSInteger)fbSize.height, 65535);
    NSData *autoMsg = [ARDDisplayConfiguration autoFramebufferUpdateMessageWithIntervalMicroseconds:intervalUs width:w height:h];
    [self writeBytes:(unsigned char *)[autoMsg bytes] length:(unsigned int)[autoMsg length]];
    _hasSentAppleAutoInterval = YES;
    _lastSentAppleAutoIntervalUs = intervalUs;
    _appleAutoUpdateArmed = (intervalUs != UINT32_MAX);
}

- (void)_sendVirtualDisplaySizeForCurrentWindow
{
    if (!_virtualDisplayActive || [self viewOnly]) {
        return;
    }
    NSWindow *win = [session window];
    if (!win) {
        return;
    }
    NSSize targetPt = [[win contentView] frame].size;
    if (targetPt.width < 100.0 || targetPt.height < 100.0) {
        return;
    }
    [self writeSetDesktopSize:targetPt];
}

- (ProtectedSecret*)passwordSecret
{
    return _passwordSecret;
}

- (BOOL)connectShared
{
    return [server_ shared];
}

- (BOOL)viewOnly
{
	return [server_ viewOnly];
}

- (void)invalidateRect:(NSRect)aRect
{
    NSRect b = [rfbView bounds];
    NSSize s = [frameBuffer size];
    CGFloat scaleX = (s.width > 0.0) ? (b.size.width / s.width) : 1.0;
    CGFloat scaleY = (s.height > 0.0) ? (b.size.height / s.height) : 1.0;
    NSRect r;
    r.origin.x = aRect.origin.x * scaleX;
    r.origin.y = (s.height - NSMaxY(aRect)) * scaleY;
    r.size.width = aRect.size.width * scaleX;
    r.size.height = aRect.size.height * scaleY;
    [rfbView setNeedsDisplayInRect: r];
}

- (void)frameBufferUpdateBeginning
{
    isReceivingUpdate = YES;
}

- (void)frameBufferUpdateComplete {
	if (! _hasManualFrameBufferUpdates && !_appleAutoUpdateArmed && !_displayPaused)
		[self queueUpdateRequest];
    [self writeBuffer]; // flush buffered mouse movement, if any
    [session frameBufferUpdateComplete];
    isReceivingUpdate = NO;

    if (_serverSupportsSetDesktopSize && ![self viewOnly] && !_receivedExternalResize && [session window]) {
        NSWindow *win = [session window];
        if (![win inLiveResize] && (([win styleMask] & NSWindowStyleMaskFullScreen) != 0 || ![server_ fullscreen])) {
            NSSize winContentSize = [[win contentView] frame].size;
            if (!NSEqualSizes([frameBuffer size], winContentSize)) {
                NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
                if (!NSEqualSizes(lastDesktopSizeSent, winContentSize) ||
                    (now - lastDesktopSizeSentTimestamp >= 2.0 && desktopResizeAttempts < 3)) {
                    lastDesktopSizeSentTimestamp = now;
                    desktopResizeAttempts++;
                    [self writeSetDesktopSize:winContentSize];
                }
            }
        }
    }
}

/* Server has requested a resize. We process the update, then resize
 * here. */
- (void)frameBufferUpdateCompleteWithResize:(NSSize)newSize
{
    BOOL matchesRequested = (fabs(newSize.width - lastDesktopSizeSent.width) <= 1.0 &&
                             fabs(newSize.height - lastDesktopSizeSent.height) <= 1.0);
    if (matchesRequested) {
        desktopResizeAttempts = 0;
        _receivedExternalResize = NO;
    } else {
        // Server resized to a dimension we did not request (e.g. another client
        // resized a shared VNC session, or the remote OS changed resolution).
        // Yield to the server's new size and suppress passive mismatch retries
        // so multiple clients do not enter an infinite resize tug-of-war loop.
        _receivedExternalResize = YES;
        lastDesktopSizeSent = newSize;
        desktopResizeAttempts = 3;
    }

    if (NSEqualSizes([frameBuffer size], newSize)) {
        isReceivingUpdate = NO;
        [session frameBufferUpdateComplete];
        return;
    }

    [self sizeDisplay:newSize withPixelFormat:[frameBuffer pixelFormat]];
    [rfbProtocol setFrameBuffer:frameBuffer];
    NSSize fbSize = [frameBuffer size];
    [self requestUpdate:NSMakeRect(0, 0, fbSize.width, fbSize.height) incremental:NO];
    isReceivingUpdate = NO;
    [session frameBufferUpdateComplete];

    [session resize:newSize];
}

- (void)readData:(NSNotification*)aNotification
{
    unsigned char   *buf = malloc(READ_BUF_SIZE);
    NSDate          *startTime = [NSDate date];

    RFBConnection   *strongSelf = self;
    (void)strongSelf;
    @autoreleasepool { // if we process slower than our requests, we don't autorelease until we get a break, which could be never.
        do {
            unsigned char   *bytes = buf;
            unsigned        consumed;
            ssize_t         length;

            length = read([socketHandler fileDescriptor], buf, READ_BUF_SIZE);

            if (length == -1 && errno == EAGAIN)
                break; // no data

            if(length <= 0) {	// server closed socket
                DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Socket read returned %ld (errno %d: %s). Server closed socket during reader: %@", self, [self fileDescriptor], (long)length, errno, strerror(errno), NSStringFromClass([currentReader class]));
                NSString *reason = NSLocalizedString( @"ServerClosed", nil );
                [self terminateConnection:reason];
                free(buf);
                return;
            }

            if (IsDiagnosticLoggingEnabled(DiagnosticLogLevelVerbose)) {
                NSMutableString *hexStr = [NSMutableString string];
                NSUInteger dumpLen = length < 32 ? (NSUInteger)length : 32;
                for (NSUInteger i = 0; i < dumpLen; i++) {
                    [hexStr appendFormat:@"%02X ", bytes[i]];
                }
                if (length > 32) [hexStr appendString:@"..."];
                DiagnosticLog(DiagnosticLogLevelVerbose, @"Socket read received %ld bytes during reader %@: %@", (long)length, NSStringFromClass([currentReader class]), hexStr);
            }
            
            while(length) {
                if (_ardRecordLayer && [_ardRecordLayer isInboundActive]) {
                    NSError *recErr = nil;
                    NSData *plain = [_ardRecordLayer openCiphertextBytes:bytes length:(NSUInteger)length error:&recErr];
                    if (!plain) {
                        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] ARDRecordLayer inbound failure: %@", self, [self fileDescriptor], recErr);
                        [self terminateConnection:NSLocalizedString(@"ProtocolError", nil)];
                        free(buf);
                        return;
                    }
                    length = 0;
                    unsigned char *pBytes = (unsigned char *)[plain bytes];
                    NSUInteger pLen = [plain length];
                    while (pLen > 0) {
                        consumed = (unsigned int)[currentReader readBytes:pBytes length:(unsigned int)pLen];
                        if (consumed == 0) {
                            DiagnosticLog(DiagnosticLogLevelBasic, @"Reader %@ consumed 0 bytes of %lu decrypted bytes remaining. Protocol error terminating connection.", NSStringFromClass([currentReader class]), (unsigned long)pLen);
                            [self terminateConnection:NSLocalizedString(@"ProtocolError", nil)];
                            free(buf);
                            return;
                        }
                        pLen -= consumed;
                        pBytes += consumed;
                        if (isReceivingUpdate)
                            bytesReceived += consumed;
                        if (currentReader == nil) {
                            free(buf);
                            return;
                        }
                    }
                } else {
                    consumed = (unsigned int)[currentReader readBytes:bytes length:(unsigned int)length];

                    if (consumed == 0) {
                        DiagnosticLog(DiagnosticLogLevelBasic, @"Reader %@ consumed 0 bytes of %ld bytes remaining. Protocol error terminating connection.", NSStringFromClass([currentReader class]), (long)length);
                        [self terminateConnection: NSLocalizedString(@"ProtocolError", nil)];
                        free(buf);
                        return;
                    }

                    length -= consumed;
                    bytes += consumed;
                    if (isReceivingUpdate)
                        bytesReceived += consumed;
                    if (currentReader == nil) {
                        free(buf);
                        return;
                    }
                }
            }
        } while (-[startTime timeIntervalSinceNow] < 0.05);

        [socketHandler waitForDataInBackgroundAndNotify];
    }
    free(buf);
}

/* Request frame buffer update, possibly after a delay */
- (void)queueUpdateRequest {
    if (_displayPaused || _hasManualFrameBufferUpdates) {
        return;
    }

    NSTimeInterval delay = 0.0;
    if (_frameBufferUpdateSeconds > 0.0) {
        NSTimeInterval effectiveSeconds = _frameBufferUpdateSeconds;
        if (_lowPowerMode && CFAbsoluteTimeGetCurrent() < _inputBoostUntil) {
            NSTimeInterval boostInterval = [[PrefController sharedController] lowPowerBoostFrameInterval];
            if (boostInterval > 0.0 && boostInterval < effectiveSeconds) {
                effectiveSeconds = boostInterval;
            }
        }
        delay = effectiveSeconds;
    } else if (_lastUpdateRequestDate) {
        delay = [_lastUpdateRequestDate timeIntervalSinceNow] + 1.0/60.0;
    }

    if (delay > 0.002) {
        if (_frameUpdateTimer == nil) {
            _frameUpdateTimer = [NSTimer scheduledTimerWithTimeInterval:delay
                                                                 target:self
                                                               selector:@selector(requestFrameBufferUpdate:)
                                                               userInfo:nil
                                                                repeats:NO];
            if ([_frameUpdateTimer respondsToSelector:@selector(setTolerance:)]) {
                [_frameUpdateTimer setTolerance:delay * 0.2];
            }
        }
    } else {
        [self requestFrameBufferUpdate:nil];
    }
}

/* Send incremental update request for whole framebuffer */
- (void)requestFrameBufferUpdate:(id)sender {
	[_frameUpdateTimer invalidate];
	_frameUpdateTimer = nil;

    NSSize fbSize = [frameBuffer size];
    [self requestUpdate:NSMakeRect(0, 0, fbSize.width, fbSize.height) incremental:YES];
}

// Force an immediate frame buffer update
- (void)forceFrameBufferUpdate {
    NSSize fbSize = [frameBuffer size];
    [self requestUpdate:NSMakeRect(0, 0, fbSize.width, fbSize.height) incremental:NO];
}

- (void)requestUpdate:(NSRect)frame incremental:(BOOL)aFlag
{
    if (_awaitingAppleRekey || _awaitingVirtualDisplayLayout) {
        return;
    }
    rfbFramebufferUpdateRequestMsg	msg;
    memset(&msg, 0, sizeof(msg));

    DiagnosticLog(DiagnosticLogLevelVerbose, @"RFBConnection requestUpdate: origin=(%.0f, %.0f) size=(%.0f x %.0f) incremental=%d",
           frame.origin.x, frame.origin.y, frame.size.width, frame.size.height, aFlag);

    msg.type = rfbFramebufferUpdateRequest;
    msg.incremental = aFlag;
    // :TORESOLVE: do coordinates need to be translated here?
    msg.x = frame.origin.x; msg.x = htons(msg.x);
    msg.y = frame.origin.y; msg.y = htons(msg.y);
    msg.w = frame.size.width; msg.w = htons(msg.w);
    msg.h = frame.size.height; msg.h = htons(msg.h);
    [self writeBytes:(unsigned char*)&msg length:sz_rfbFramebufferUpdateRequestMsg];

    _lastUpdateRequestDate = [[NSDate alloc] init];
}

/* The server has moved the cursor to pos in RFB coordinates */
- (void)serverMovedMouseTo:(NSPoint)pos
{
    if ([session hasKeyWindow] && -[lastMouseMovement timeIntervalSinceNow] > 0.5
            && ![server_ viewOnly])
    {
        NSSize  size = [frameBuffer size];
        CGPoint screenCoords;
        NSWindow *window = [rfbView window];

        pos.y = size.height - pos.y;
        pos = [rfbView convertPoint:pos toView:nil];
        pos = [window convertPointToScreen:pos];
        if (!NSPointInRect(pos, [window frame]))
            return;
        screenCoords.x = pos.x;
        screenCoords.y = CGDisplayPixelsHigh(CGMainDisplayID()) - pos.y;
        CGWarpMouseCursorPosition(screenCoords);
    }
}

/* Translates a coordinate point into an RFB message. Also records the mouse
 * movement in lastMouseMovement. */
- (void)putPosition:(NSPoint)thePoint inPointerMessage:(rfbPointerEventMsg *)msg
{
    NSRect b = [rfbView bounds];
    NSSize s = [frameBuffer size];

    CGFloat scaleX = (b.size.width > 0.0) ? (s.width / b.size.width) : 1.0;
    CGFloat scaleY = (b.size.height > 0.0) ? (s.height / b.size.height) : 1.0;
    CGFloat fbX = thePoint.x * scaleX;
    CGFloat fbY = (b.size.height - thePoint.y) * scaleY;

    if (fbX < 0) fbX = 0;
    if (fbY < 0) fbY = 0;
    if (fbX > s.width - 1) fbX = s.width - 1;
    if (fbY > s.height - 1) fbY = s.height - 1;

    msg->x = htons((CARD16) fbX);
    msg->y = htons((CARD16) fbY);

    lastMouseMovement = [[NSDate alloc] init];
}

- (void)_sendMouseMoveImmediateAt:(NSPoint)thePoint buttons:(unsigned int)mask
{
    rfbPointerEventMsg  msg;

    msg.type = rfbPointerEvent;
    DiagnosticLog(DiagnosticLogLevelVerbose, @"RFBConnection sendType: sent client message type %u (rfbPointerEvent)", rfbPointerEvent);
    msg.buttonMask = (unsigned char)mask;
    [self putPosition:thePoint inPointerMessage:&msg];

    if (msg.x == lastMouseX && msg.y == lastMouseY)
        return;

    _lastMouseMoveSentTime = CFAbsoluteTimeGetCurrent();

    if (lastBufferedIsMouseMovement)
        bufferLen -= sizeof(msg); // coalesce successive mouse movements

    if (isReceivingUpdate) {
        [self writeBufferedBytes: (unsigned char *)&msg length:sizeof(msg)];
        lastBufferedIsMouseMovement = YES;
    } else {
        [self writeBytes: (unsigned char *)&msg length:sizeof(msg)];
        lastBufferedIsMouseMovement = NO;
    }

    lastMouseX = msg.x;
    lastMouseY = msg.y;
}

- (void)_mouseCoalesceTimerFired:(NSTimer *)timer
{
    (void)timer;
    _mouseCoalesceTimer = nil;
    [self _flushPendingMouseMove];
}

- (void)_flushPendingMouseMove
{
    if (_mouseCoalesceTimer) {
        [_mouseCoalesceTimer invalidate];
        _mouseCoalesceTimer = nil;
    }
    if (!_hasPendingMouseMove)
        return;

    NSPoint pt = _pendingMousePoint;
    unsigned int mask = _pendingMouseMask;
    _hasPendingMouseMove = NO;
    [self _sendMouseMoveImmediateAt:pt buttons:mask];
}

- (void)mouseAt:(NSPoint)thePoint buttons:(unsigned int)mask
{
    if (_inputGatedForVirtualDisplayDecision)
        return;

    double delay = 0.0;
    if (PointerMoveShouldSendNow(_lowPowerMode ? true : false,
                                 CFAbsoluteTimeGetCurrent(),
                                 _lastMouseMoveSentTime,
                                 kLowPowerPointerMoveIntervalSec,
                                 &delay))
    {
        _hasPendingMouseMove = NO;
        if (_mouseCoalesceTimer) {
            [_mouseCoalesceTimer invalidate];
            _mouseCoalesceTimer = nil;
        }
        [self _sendMouseMoveImmediateAt:thePoint buttons:mask];
        return;
    }

    _pendingMousePoint = thePoint;
    _pendingMouseMask = mask;
    _hasPendingMouseMove = YES;
    if (!_mouseCoalesceTimer) {
        _mouseCoalesceTimer = [NSTimer scheduledTimerWithTimeInterval:delay
                                                               target:self
                                                             selector:@selector(_mouseCoalesceTimerFired:)
                                                             userInfo:nil
                                                              repeats:NO];
        if ([_mouseCoalesceTimer respondsToSelector:@selector(setTolerance:)]) {
            [_mouseCoalesceTimer setTolerance:delay * 0.2];
        }
    }
}

- (void)mouseClickedAt:(NSPoint)thePoint buttons:(unsigned int)mask
{
    if (_inputGatedForVirtualDisplayDecision)
        return;

    [self _flushPendingMouseMove];

    // @@ Send clipboard before sending middle mouse down
    if (mask & rfbButton2Mask)
    {
        [self sendPasteboardToServer:[NSPasteboard generalPasteboard]];
    }

    rfbPointerEventMsg msg;
	
    msg.type = rfbPointerEvent;
    msg.buttonMask = (unsigned char)mask;
    [self putPosition:thePoint inPointerMessage:&msg];

    [self writeBufferedBytes: (unsigned char *)&msg length:sizeof(msg)];

    lastMouseX = msg.x;
    lastMouseY = msg.y;
}

- (void)scrollAt:(NSPoint)thePoint buttons:(unsigned int)mask deltaX:(CGFloat)deltaX deltaY:(CGFloat)deltaY precise:(BOOL)isPrecise
{
    if (_inputGatedForVirtualDisplayDecision)
        return;

    int maxSteps = isPrecise ? kRFBMaxScrollStepsPerEvent : kRFBMaxLineStepsPerEvent;
    bool activeY = _scrollActiveY ? true : false;
    bool activeX = _scrollActiveX ? true : false;
    int stepsY = ScrollConsumeDiscreteStepsWithInitial(deltaY,
                                                       isPrecise ? true : false,
                                                       kRFBScrollPreciseInitialStep,
                                                       kRFBScrollPreciseStep,
                                                       kRFBScrollLineStep,
                                                       maxSteps,
                                                       &_scrollAccumulatorY,
                                                       &activeY);
    int stepsX = ScrollConsumeDiscreteStepsWithInitial(deltaX,
                                                       isPrecise ? true : false,
                                                       kRFBScrollPreciseInitialStep,
                                                       kRFBScrollPreciseStep,
                                                       kRFBScrollLineStep,
                                                       maxSteps,
                                                       &_scrollAccumulatorX,
                                                       &activeX);
    _scrollActiveY = activeY ? YES : NO;
    _scrollActiveX = activeX ? YES : NO;

    DiagnosticLog(DiagnosticLogLevelVerbose,
                  @"RFBConnection scrollAt: dx=%.2f dy=%.2f precise=%d -> stepsX=%d stepsY=%d (accX=%.2f actX=%d accY=%.2f actY=%d)",
                  deltaX, deltaY, isPrecise ? 1 : 0, stepsX, stepsY,
                  _scrollAccumulatorX, _scrollActiveX ? 1 : 0,
                  _scrollAccumulatorY, _scrollActiveY ? 1 : 0);

    if (stepsY != 0)
    {
        unsigned int buttonMask = (stepsY > 0) ? rfbButton4Mask : rfbButton5Mask;
        int count = (stepsY > 0) ? stepsY : -stepsY;
        for (int i = 0; i < count; i++)
        {
            [self mouseClickedAt:thePoint buttons:mask | buttonMask];
            [self mouseClickedAt:thePoint buttons:mask];
        }
    }
    if (stepsX != 0)
    {
        unsigned int buttonMask = (stepsX > 0) ? rfbButton6Mask : rfbButton7Mask;
        int count = (stepsX > 0) ? stepsX : -stepsX;
        for (int i = 0; i < count; i++)
        {
            [self mouseClickedAt:thePoint buttons:mask | buttonMask];
            [self mouseClickedAt:thePoint buttons:mask];
        }
    }
}

- (void)resetScrollState
{
    _scrollAccumulatorX = 0.0;
    _scrollAccumulatorY = 0.0;
    _scrollActiveX = NO;
    _scrollActiveY = NO;
}

- (void)sendModifier:(unsigned int)m pressed: (BOOL)pressed
{
    if (_inputGatedForVirtualDisplayDecision)
        return;

    [self _flushPendingMouseMove];

	/*NSString *modifierStr =nil;
	switch (m)
	{
		case NSShiftKeyMask:
			modifierStr = @"NSShiftKeyMask";		break;
		case NSControlKeyMask:
			modifierStr = @"NSControlKeyMask";		break;
		case NSAlternateKeyMask:
			modifierStr = @"NSAlternateKeyMask";	break;
		case NSCommandKeyMask:
			modifierStr = @"NSCommandKeyMask";		break;
		case NSAlphaShiftKeyMask:
			modifierStr = @"NSAlphaShiftKeyMask";	break;
	}
	NSLog(@"modifier %@ %s", modifierStr, pressed ? "pressed" : "released"); */

    rfbKeyEventMsg msg;

    memset(&msg, 0, sizeof(msg));
    msg.type = rfbKeyEvent;
    DiagnosticLog(DiagnosticLogLevelVerbose, @"RFBConnection sendType: sent client message type %u (rfbKeyEvent)", rfbKeyEvent);
	msg.down = pressed;
	
    if( NSEventModifierFlagShift == m )
        msg.key = htonl([_profile shiftKeyCode]);
    else if( NSEventModifierFlagControl == m )
        msg.key = htonl([_profile controlKeyCode]);
    else if( NSEventModifierFlagOption == m )
        msg.key = htonl([_profile altKeyCode]);
    else if( NSEventModifierFlagCommand == m )
        msg.key = htonl([_profile commandKeyCode]);
    else if(NSEventModifierFlagCapsLock == m)
        msg.key = htonl(XK_Caps_Lock);
    else if(NSEventModifierFlagHelp == m)		// this is F1
        msg.key = htonl(XK_F1);
    else if (NSEventModifierFlagNumericPad == m) // don't know how to handle, eat it
		return;
	
    // XK_VoidSymbol is used for unbound modifier keys
    if (msg.key != htonl(XK_VoidSymbol)) {
        [self writeBufferedBytes:(unsigned char*)&msg length:sizeof(msg)];
    }
}

/* --------------------------------------------------------------------------------- */
- (void)sendKey:(unichar)c pressed:(BOOL)pressed
{
    if (_inputGatedForVirtualDisplayDecision)
        return;

    [self _flushPendingMouseMove];

    rfbKeyEventMsg msg;
    unsigned int keysym = 0;

    if (pressed)
        pressed = 1; // make sure it's 0 or 1 for index

    memset(&msg, 0, sizeof(msg));
    msg.type = rfbKeyEvent;
    DiagnosticLog(DiagnosticLogLevelVerbose, @"RFBConnection sendType: sent client message type %u (rfbKeyEvent)", rfbKeyEvent);
    msg.down = pressed;

    if ((c & 0xf800) == 0xd800) { // surrogate code point
        /* The unichar type is not really a unicode code point, because it is
         * only 16-bit, so it codes non-BMP characters using surrogate pairs.
         * Here, we coalesce successive key events for surrogate pairs into a
         * single key event, using highSurrogate. */
        if (c & 0x0400) { // low surrogate
            if (highSurrogate[pressed]) {
                keysym = 0x01000000 // keysym offset for Unicode
                            + 0x00010000 // non-Basic Multilingual Plane offset
                            + ((highSurrogate[pressed] - 0xd800) << 10)
                            + (c - 0xdc00);
                highSurrogate[pressed] = 0;
            } else
                return;
        } else { // high surrogate
            highSurrogate[pressed] = c;
            return;
        }
    } else {
        highSurrogate[pressed] = 0;

        switch (c & 0xff80) {
            case 0x0000: // ASCII
            case 0x0080: // Latin-I supplement
                keysym = page0[c];
                if (keysym == 0)
                    return;
                break;
            case 0x0100: keysym = page1[c & 0x7f]; break; // Latin Extended-A
            case 0x0380: keysym = page3[c & 0x7f]; break; // Greek
            case 0x0400: keysym = page4[c & 0x7f]; break; // Cyrillic
            case 0x0580:
                if (c & 0x040)
                    keysym = page5[c & 0x3f]; // Hebrew
                break;
            case 0x0600: keysym = page6[c & 0x7f]; break; // Arabic
            case 0x0e00: keysym = pagee[c & 0x7f]; break; // Thai
            case 0x3080: keysym = page30[c & 0x7f]; break; // Japanese
            case 0xf600:
                if (c < 0xf640) {
                    keysym = pagef6[c & 0x3f]; // key pad
                    if (keysym == 0)
                        return;
                }
                break;
            case 0xf700:
                keysym = pagef7[c & 0x7f]; // Apple's function keys
                if (keysym == 0) // don't send special-use Unicode characters
                    return;
                break;
        }

        if (keysym == 0)
            keysym = c + 0x01000000; // default: map character algorithmically
    }

    msg.key = htonl(keysym);
    [self writeBufferedBytes:(unsigned char*)&msg length:sizeof(msg)];
}

/* Send a raw (RFB) key code. Used for simulated key sequences. */
- (void)sendKeyCode: (CARD32)key pressed: (BOOL)pressed
{
    if (_inputGatedForVirtualDisplayDecision)
        return;

    rfbKeyEventMsg msg;
	
    msg.type = rfbKeyEvent;
    DiagnosticLog(DiagnosticLogLevelVerbose, @"RFBConnection sendType: sent client message type %u (rfbKeyEvent)", rfbKeyEvent);
    msg.down = pressed;
    msg.pad = 0;
	msg.key = htonl(key);
    [self writeBufferedBytes: (unsigned char*)&msg length:sizeof(msg)];
}

- (void)sendSyntheticPasteShortcut
{
    if ([server_ viewOnly])
        return;

    [_eventFilter clearAllEmulationStates];

    CARD32 modKey = isAppleServer ? XK_Meta_L : XK_Control_L;
    [self sendKeyCode:modKey pressed:YES];
    [self sendKey:(unichar)'v' pressed:YES];
    [self sendKey:(unichar)'v' pressed:NO];
    [self sendKeyCode:modKey pressed:NO];
    [self writeBuffer];
}

- (void)triggerPendingAutoPasteIfNeeded
{
    [autoPasteFallbackTimer invalidate];
    autoPasteFallbackTimer = nil;

    if (pendingAutoPaste)
    {
        pendingAutoPaste = NO;
        [self sendSyntheticPasteShortcut];
    }
}

- (uint32_t)extendedClipboardFormatMaskForSnapshot:(ClipboardSnapshot *)snapshot
{
    if (!snapshot || [snapshot isEmpty])
        return 0;

    uint32_t avail = 0;
    if ([snapshot hasText])
        avail |= rfbExtClipUTF8;
    if ([snapshot hasHtml])
        avail |= rfbExtClipHTML;
    if ([snapshot hasImage] && ![snapshot hasText])
        avail |= rfbExtClipDIB;

    uint32_t serverFormats = serverClipboardFlags & 0x0000FFFFu;
    if (serverFormats != 0)
        avail &= serverFormats;

    return avail;
}

- (BOOL)pasteFromPasteboard:(NSPasteboard*)pb
{
    if ([server_ viewOnly] || _inputGatedForVirtualDisplayDecision)
        return NO;

    if (serverSupportsExtendedClipboard)
    {
        ClipboardSnapshot *snapshot = [ClipboardCodec snapshotFromPasteboard:pb];
        if (!snapshot || [snapshot isEmpty])
            return NO;

        NSPasteboard *generalPB = [NSPasteboard generalPasteboard];
        if (pb == generalPB &&
            hasSyncedPasteboard &&
            [pb changeCount] == lastSyncedPasteboardChangeCount)
        {
            if (!localClipboardSnapshot || [localClipboardSnapshot isEmpty])
                localClipboardSnapshot = snapshot;
            [self sendSyntheticPasteShortcut];
            return YES;
        }

        localClipboardSnapshot = snapshot;
        if (pb == generalPB)
        {
            lastSyncedPasteboardChangeCount = [generalPB changeCount];
            hasSyncedPasteboard = YES;
        }

        uint32_t availMask = [self extendedClipboardFormatMaskForSnapshot:snapshot];
        if (availMask == 0)
            return NO;

        pendingAutoPaste = YES;
        [autoPasteFallbackTimer invalidate];
        autoPasteFallbackTimer = [NSTimer scheduledTimerWithTimeInterval:0.15
                                                                  target:self
                                                                selector:@selector(triggerPendingAutoPasteIfNeeded)
                                                                userInfo:nil
                                                                 repeats:NO];
        [self sendClipboardNotifyForFormats:availMask];
        return YES;
    }

    NSArray *types = [NSArray arrayWithObjects:NSPasteboardTypeString, NSPasteboardTypeFileURL, nil];
    NSPasteboardType theType = [pb availableTypeFromArray:types];
    if (theType == nil) {
        NSLog(@"No supported pasteboard type\n");
        return NO;
    }
    id obj = [pb stringForType:theType];
    if ([obj isKindOfClass:[NSArray class]]) {
        obj = [(NSArray *)obj objectAtIndex:0];
    }
    if (![obj isKindOfClass:[NSString class]] || [(NSString *)obj length] == 0) {
        return NO;
    }

	[_eventFilter pasteString:(NSString *)obj];
    return YES;
}

static NSData *compressZlib(NSData *uncompressedData) {
    if ([uncompressedData length] == 0) return uncompressedData;
    
    z_stream strm;
    memset(&strm, 0, sizeof(strm));
    strm.next_in = (Bytef *)[uncompressedData bytes];
    strm.avail_in = (uInt)[uncompressedData length];
    
    if (deflateInit(&strm, Z_DEFAULT_COMPRESSION) != Z_OK) {
        return nil;
    }
    
    NSMutableData *compressed = [NSMutableData data];
    unsigned char buffer[4096];
    int status;
    
    do {
        strm.next_out = buffer;
        strm.avail_out = sizeof(buffer);
        status = deflate(&strm, Z_SYNC_FLUSH);
        if (status < 0) {
            deflateEnd(&strm);
            return nil;
        }
        [compressed appendBytes:buffer length:(sizeof(buffer) - strm.avail_out)];
    } while (strm.avail_out == 0);
    
    deflateEnd(&strm);
    return compressed;
}

- (BOOL)isAppleServer
{
    return isAppleServer;
}

- (void)setIsAppleServer:(BOOL)flag
{
    isAppleServer = flag;
    if (isAppleServer) {
        _serverSupportsSetDesktopSize = NO;
    }
}

- (BOOL)negotiatedApple889
{
    return _negotiatedApple889;
}

- (CGFloat)remoteBackingScale
{
    return _remoteBackingScale;
}

- (void)setRemoteBackingScale:(CGFloat)scale
{
    _remoteBackingScale = (scale > 0.0) ? scale : 0.0;
}

- (NSData *)ardLoginKey
{
    return _ardLoginKey;
}

- (void)setArdLoginKey:(NSData *)loginKey
{
    _ardLoginKey = [loginKey copy];
}

- (BOOL)serverSupportsVirtualDisplay
{
    return _serverSupportsVirtualDisplay;
}

- (BOOL)isVirtualDisplayActive
{
    return _virtualDisplayActive;
}

- (BOOL)inputGatedForVirtualDisplayDecision
{
    return _inputGatedForVirtualDisplayDecision;
}

- (void)setInputGatedForVirtualDisplayDecision:(BOOL)gated
{
    _inputGatedForVirtualDisplayDecision = gated;
}

- (void)promptForSessionSelectWithOffer:(ARDSessionSelectOffer *)offer
                     previouslyDeclined:(BOOL)declined
                             completion:(void (^)(BOOL cancelled, uint8_t selectedCommand))completion
{
    if ([session respondsToSelector:@selector(presentSessionSelectPromptForConsoleUser:commands:previouslyDeclined:completion:)]) {
        [session presentSessionSelectPromptForConsoleUser:offer.consoleUser
                                                 commands:offer.commands
                                       previouslyDeclined:declined
                                               completion:completion];
    } else if (completion) {
        completion(YES, 0);
    }
}

- (void)handleAppleRekeyData:(NSData *)rekeyData
{
    if (!_ardRecordLayer || !_ardLoginKey) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Received unexpected 0x44f rekey without login key.", self, [self fileDescriptor]);
        return;
    }
    if ([_ardRecordLayer isInboundActive]) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Received mid-session 0x44f rekey; closing cleanly.", self, [self fileDescriptor]);
        [self terminateConnection:NSLocalizedString(@"ServerClosed", nil)];
        return;
    }

    NSError *err = nil;
    if (![_ardRecordLayer installRekeyPayload:rekeyData loginKey:_ardLoginKey error:&err]) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Failed to install ARD rekey: %@", self, [self fileDescriptor], err);
        [self terminateConnection:NSLocalizedString(@"ProtocolError", nil)];
        return;
    }

    // Server switches its TX cipher immediately after sending the 0x44f rekey rectangle.
    [_ardRecordLayer activateInbound];

    // Flush any cleartext buffer, send SetEncryption Cmd 2 in cleartext, then switch client TX to encrypted.
    [self writeBuffer];
    NSData *enableInbound = [ARDDisplayConfiguration setEncryptionEnableInboundMessage];
    [self writeBytes:(unsigned char *)[enableInbound bytes] length:(unsigned int)[enableInbound length]];
    [_ardRecordLayer activateOutbound];
    _awaitingAppleRekey = NO;

    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] ARD Record Layer ACTIVE (gen=%u). Sending encrypted setup...",
                  self, [self fileDescriptor], [_ardRecordLayer generation]);

    if (_highPerformanceMode) {
        // High Performance requires SetDisplayConfiguration (dynamic=YES) BEFORE SetEncodings (0x3f2 first).
        [rfbProtocol setPixelFormat:&_initialPixelFormat];
        [self _completeApplePostEncryptionSetup];
    } else {
        [rfbProtocol sendInitialSetupWithPixelFormat:&_initialPixelFormat];
        [self _completeApplePostEncryptionSetup];
    }
}

- (void)handleAppleDisplayLayout:(ARDDisplayLayout *)layout
{
    BOOL isFirstLayout = (_ardDisplayLayout == nil);
    _ardDisplayLayout = layout;
    CGFloat reportedScale = layout.effectiveBackingScale;
    if (reportedScale >= 1.0 && reportedScale <= 4.0) {
        _remoteBackingScale = reportedScale;
    }

    NSSize newSize = NSMakeSize((CGFloat)layout.framebufferWidth, (CGFloat)layout.framebufferHeight);
    NSSize currentSize = [frameBuffer size];
    BOOL sizeChanged = (fabs(newSize.width - currentSize.width) > 0.5 ||
                        fabs(newSize.height - currentSize.height) > 0.5);

    DiagnosticLog(DiagnosticLogLevelBasic,
                  @"[Conn %p fd=%d] AppleDisplayLayout (0x451): fb=%.0fx%.0f, density=%.1fx, flags=0x%02X (virtual=%@, console=%@, lock=%@, login=%@)",
                  self, [self fileDescriptor],
                  newSize.width, newSize.height, (double)_remoteBackingScale,
                  (unsigned int)layout.flags,
                  layout.isOnVirtualDisplay ? @"YES" : @"NO",
                  layout.isOnConsole ? @"YES" : @"NO",
                  layout.isLockScreen ? @"YES" : @"NO",
                  layout.isLoginWindow ? @"YES" : @"NO");

    BOOL justActivatedVirtualDisplay = (_virtualDisplayOpening && layout.isOnVirtualDisplay);
    if (justActivatedVirtualDisplay) {
        _virtualDisplayOpening = NO;
        _virtualDisplayActive = YES;
        _awaitingVirtualDisplayLayout = NO;
        if ([session respondsToSelector:@selector(ardVirtualDisplayStateDidChange)]) {
            [session ardVirtualDisplayStateDidChange];
        }
    }

    if (sizeChanged && newSize.width > 0 && newSize.height > 0) {
        if (NSEqualSizes([frameBuffer size], newSize)) {
        isReceivingUpdate = NO;
        [session frameBufferUpdateComplete];
        return;
    }

    [self sizeDisplay:newSize withPixelFormat:[frameBuffer pixelFormat]];
        [rfbProtocol setFrameBuffer:frameBuffer];
        [session resize:newSize];
    } else if (_virtualDisplayActive && newSize.width > 0 && newSize.height > 0) {
        // Density may have changed (e.g. 2x -> 1x) even if pixel dimensions didn't.
        [session resize:newSize];
    }

    if (justActivatedVirtualDisplay) {
        if (_highPerformanceMode) {
            // In High Performance mode, wait for 0x3f2 ports + answer before applying window size.
            [self _sendAppleAutoFramebufferUpdateForHighPerformance];
            [self _trySendMediaOfferIfReady];
            return;
        }
        [self requestUpdate:NSMakeRect(0, 0, newSize.width, newSize.height) incremental:NO];
        [self _sendAppleAutoFramebufferUpdateForSize:newSize];
        // Apply window-matched dynamic resolution now that the canonical virtual display exists.
        [self _sendVirtualDisplaySizeForCurrentWindow];
        return;
    }

    if (_awaitingVirtualDisplayLayout) {
        _awaitingVirtualDisplayLayout = NO;
    }

    if (_highPerformanceMode) {
        [self _sendAppleAutoFramebufferUpdateForHighPerformance];
        [self _trySendMediaOfferIfReady];
        return;
    }

    // Request a full non-incremental frame before re-arming AutoFrameBufferUpdate
    // on the first layout or whenever display geometry changes (matches Screen Sharing.app).
    if (isFirstLayout || sizeChanged) {
        [self requestUpdate:NSMakeRect(0, 0, newSize.width, newSize.height) incremental:NO];
    }
    [self _sendAppleAutoFramebufferUpdateForSize:newSize];

    if (_hasPendingVirtualDisplaySize && _virtualDisplayActive) {
        NSSize queuedSize = _pendingVirtualDisplaySize;
        _hasPendingVirtualDisplaySize = NO;
        [self writeSetDesktopSize:queuedSize];
    }
}

- (void)_sendAppleAutoFramebufferUpdateForHighPerformance
{
    if (!_negotiatedApple889) return;
    // Arm 1/s on 1x1 pixel so cursor updates stay alive while the UDP media stream carries video.
    NSData *autoMsg = [ARDDisplayConfiguration autoFramebufferUpdateMessageWithIntervalMicroseconds:1000000u width:1 height:1];
    [self writeBytes:(unsigned char *)[autoMsg bytes] length:(unsigned int)[autoMsg length]];
    _appleAutoUpdateArmed = YES;
}

- (BOOL)wantsAppleMediaStream
{
    return _highPerformanceMode;
}

- (BOOL)isHighPerformanceActive
{
    return _highPerformanceMode && _virtualDisplayActive;
}

- (BOOL)isRemoteAudioMuted
{
    return [_ardMediaSession isAudioMuted];
}

- (void)setRemoteAudioMuted:(BOOL)muted
{
    [_ardMediaSession setAudioMuted:muted];
}

- (ARDMediaBandwidthProfile)_effectiveBandwidthProfile
{
    if ([server_ respondsToSelector:@selector(ardQualityMode)] &&
        (ARDQualityMode)[server_ ardQualityMode] == ARDQualityModeFast) {
        return ARDMediaBandwidthProfileConstrained;
    }
    return ARDMediaBandwidthProfileFull;
}

- (uint16_t)_effectiveMaxBitrateKbps
{
    if (![server_ respondsToSelector:@selector(ardQualityMode)]) {
        return 60000;
    }
    switch ((ARDQualityMode)[server_ ardQualityMode]) {
        case ARDQualityModeHigh:
            return 40000;
        case ARDQualityModeBalanced:
            return 20000;
        case ARDQualityModeFast:
            return 6000;
        case ARDQualityModeProfile:
        default:
            return 60000;
    }
}

- (void)handleAppleMediaStreamData:(NSData *)mediaData
{
    ARDMediaReply *reply = [ARDMediaReply replyWithPayloadData:mediaData];
    if (!reply) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Unparseable 0x3f2 media reply (%lu bytes).",
                      self, [self fileDescriptor], (unsigned long)[mediaData length]);
        return;
    }

    switch (reply.kind) {
        case ARDMediaReplyKindPorts:
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] High Performance 0x3f2 Ports: audio=%u, video=%u, hdr=%@",
                          self, [self fileDescriptor], (unsigned)reply.audioPort, (unsigned)reply.videoPort, reply.videoIsHDR ? @"YES" : @"NO");
            if (_mediaOfferInFlight) {
                return; // Mac occasionally repeats port announcement while offer is outstanding
            }
            _pendingAudioPort = reply.audioPort;
            _pendingVideoPort = reply.videoPort;
            _hasPendingMediaPorts = YES;
            [self _trySendMediaOfferIfReady];
            break;

        case ARDMediaReplyKindAnswer:
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] High Performance 0x3f2 Answer received (%lu video leg(s)). Starting UDP stream...",
                          self, [self fileDescriptor], (unsigned long)reply.answerVideoLegs);
            _mediaOfferInFlight = NO;
            [_ardMediaSession handleMediaAnswer];
            if (_highPerformanceNeedsInitialResize) {
                _highPerformanceNeedsInitialResize = NO;
                [self _sendVirtualDisplaySizeForCurrentWindow];
            } else if (_hasPendingVirtualDisplaySize && _virtualDisplayActive) {
                NSSize queuedSize = _pendingVirtualDisplaySize;
                _hasPendingVirtualDisplaySize = NO;
                [self writeSetDesktopSize:queuedSize];
            }
            break;

        case ARDMediaReplyKindFailure:
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] High Performance 0x3f2 Failure (reason=%ld, kind=%u, sub=%u). Falling back to Virtual Display (TCP).",
                          self, [self fileDescriptor], (long)reply.failureReason, (unsigned)reply.failureKind, (unsigned)reply.failureSubCode);
            [self _fallbackFromHighPerformanceToVirtualTCP];
            break;

        default:
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Unknown 0x3f2 media reply type=%u.", self, [self fileDescriptor], (unsigned)reply.rawType);
            break;
    }
}

- (void)_trySendMediaOfferIfReady
{
    if (!_highPerformanceMode || !_virtualDisplayActive || !_hasPendingMediaPorts || _mediaOfferInFlight || !_ardDisplayLayout) {
        return;
    }
    int tcpFD = [self fileDescriptor];
    if (tcpFD < 0) return;

    if (!_ardMediaSession) {
        _ardMediaSession = [[ARDMediaSession alloc] initWithSessionID:[NSUUID UUID]];
        [_ardMediaSession setLowPowerMode:_lowPowerMode];
        [_ardMediaSession setMinPresentationInterval:_hasManualFrameBufferUpdates ? 0.0 : (double)_frameBufferUpdateSeconds];
        [_ardMediaSession setVideoPresentationPaused:(_displayPaused || _hasManualFrameBufferUpdates)];
        __weak RFBConnection *weakSelf = self;
        _ardMediaSession.onVideoFrame = ^(CVPixelBufferRef pixelBuffer) {
            RFBConnection *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf->_highPerformanceMode) return;
            [strongSelf->rfbView presentVideoPixelBuffer:pixelBuffer];
        };
        _ardMediaSession.onFirstVideoFrame = ^{
            RFBConnection *strongSelf = weakSelf;
            if (!strongSelf) return;
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] High Performance UDP HEVC stream rendering!", strongSelf, [strongSelf fileDescriptor]);
            if ([strongSelf->session respondsToSelector:@selector(ardVirtualDisplayStateDidChange)]) {
                [strongSelf->session ardVirtualDisplayStateDidChange];
            }
        };
        _ardMediaSession.onStartupTimeout = ^{
            RFBConnection *strongSelf = weakSelf;
            if (!strongSelf || !strongSelf->_highPerformanceMode) return;
            [strongSelf _fallbackFromHighPerformanceToVirtualTCP];
        };
    }

    uint16_t w = (uint16_t)MIN(_ardDisplayLayout.framebufferWidth, 65535);
    uint16_t h = (uint16_t)MIN(_ardDisplayLayout.framebufferHeight, 65535);
    ARDMediaBandwidthProfile profile = [self _effectiveBandwidthProfile];
    uint16_t maxKbps = [self _effectiveMaxBitrateKbps];

    _ardMediaSession.lowPowerMode = _lowPowerMode;
    _ardMediaSession.minPresentationInterval = _hasManualFrameBufferUpdates ? 0.0 : (double)_frameBufferUpdateSeconds;
    _ardMediaSession.videoPresentationPaused = (_displayPaused || _hasManualFrameBufferUpdates);
    NSData *offer = [_ardMediaSession prepareOfferForTCPFileDescriptor:tcpFD
                                                             audioPort:_pendingAudioPort
                                                             videoPort:_pendingVideoPort
                                                            videoWidth:w
                                                           videoHeight:h
                                                      bandwidthProfile:profile
                                                        maxBitrateKbps:maxKbps];
    _hasPendingMediaPorts = NO;
    if (!offer) {
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Failed to bind/prepare UDP media offer; falling back to Virtual Display (TCP).", self, [self fileDescriptor]);
        [self _fallbackFromHighPerformanceToVirtualTCP];
        return;
    }

    _mediaOfferInFlight = YES;
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Sending High Performance 0x1c MediaOffer (%lu bytes, %ux%u, mode=%u)...",
                  self, [self fileDescriptor], (unsigned long)[offer length], (unsigned)w, (unsigned)h, (unsigned)profile);
    [self writeBytes:(unsigned char *)[offer bytes] length:(unsigned int)[offer length]];
}

- (void)_fallbackFromHighPerformanceToVirtualTCP
{
    if (!_highPerformanceMode) return;
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] Switching from High Performance (UDP) to Virtual Display (TCP RFB)...", self, [self fileDescriptor]);
    _highPerformanceMode = NO;
    _highPerformanceNeedsInitialResize = NO;
    _hasPendingMediaPorts = NO;
    _mediaOfferInFlight = NO;
    _awaitingVirtualDisplayLayout = NO;
    _appleAutoUpdateArmed = NO;
    _hasSentAppleAutoInterval = NO;
    _lastSentAppleAutoIntervalUs = 0;
    [_ardMediaSession stop];
    _ardMediaSession = nil;
    [rfbView clearVideoPixelBuffer];

    if ([session respondsToSelector:@selector(ardVirtualDisplayStateDidChange)]) {
        [session ardVirtualDisplayStateDidChange];
    }

    // Re-send SetEncodings without 0x3f2 so macOS resumes TCP ZRLE/Zlib framebuffer updates.
    [rfbProtocol setEncodings];
    [self writeBuffer];
    NSSize fbSize = [frameBuffer size];
    [self requestUpdate:NSMakeRect(0, 0, fbSize.width, fbSize.height) incremental:NO];
    [self _sendAppleAutoFramebufferUpdateForSize:fbSize];

    __weak RFBConnection *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        RFBConnection *strongSelf = weakSelf;
        if (!strongSelf || strongSelf->_highPerformanceMode || strongSelf->_awaitingVirtualDisplayLayout) return;
        NSSize curSize = [strongSelf->frameBuffer size];
        if (curSize.width > 0 && curSize.height > 0) {
            [strongSelf requestUpdate:NSMakeRect(0, 0, curSize.width, curSize.height) incremental:NO];
        }
    });
}

- (void)handleAppleMiscStatus:(uint16_t)command
{
    switch (command) {
        case ARDMiscStatusHeartbeat:
        case ARDMiscStatusPointerHidden:
        case ARDMiscStatusPointerShown:
        case 13: // busy cursor start
        case 14: // busy cursor stop
            DiagnosticLog(DiagnosticLogLevelVerbose, @"[Conn %p fd=%d] ARD MiscStatus: command=%u", self, [self fileDescriptor], (unsigned)command);
            return;
        default:
            break;
    }
    DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] ARD MiscStatus: command=%u", self, [self fileDescriptor], (unsigned)command);
    if (command == ARDMiscStatusUserSessionChanged && _virtualDisplayActive) {
        // Login/logout transitions drop the virtual display to the physical display; re-request it.
        DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] User session changed while in Virtual Display mode; re-requesting Virtual Display.", self, [self fileDescriptor]);
        [self _sendVirtualDisplaySizeForCurrentWindow];
    }
}

- (BOOL)serverSupportsExtendedClipboard
{
    return serverSupportsExtendedClipboard;
}

- (void)setServerSupportsExtendedClipboard:(BOOL)flag
{
    serverSupportsExtendedClipboard = flag;
}

- (uint32_t)serverClipboardFlags
{
    return serverClipboardFlags;
}

- (void)setServerClipboardFlags:(uint32_t)flags
{
    serverClipboardFlags = flags;
}

- (void)sendClipboardCaps
{
    unsigned char buf[24];
    buf[0] = rfbClientCutText;
    DiagnosticLog(DiagnosticLogLevelBasic, @"RFBConnection sendType: sent client message type %u (rfbClientCutText)", rfbClientCutText);
    buf[1] = 0;
    buf[2] = 0;
    buf[3] = 0;
    
    int32_t lenVal = htonl(-16);
    memcpy(buf + 4, &lenVal, 4);
    
    uint32_t flagsVal = htonl(rfbExtClipCaps | rfbExtClipRequest | rfbExtClipNotify | rfbExtClipProvide |
                              rfbExtClipUTF8 | rfbExtClipHTML | rfbExtClipDIB);
    memcpy(buf + 8, &flagsVal, 4);
    
    uint32_t zeroSizes[3] = { 0, 0, 0 };
    memcpy(buf + 12, zeroSizes, sizeof(zeroSizes));
    
    [self writeBytes:buf length:sizeof(buf)];
}

- (void)sendClipboardRequest
{
    [self sendClipboardRequestForFormats:rfbExtClipUTF8];
}

- (void)sendClipboardRequestForFormats:(uint32_t)formatsMask
{
    uint32_t masked = formatsMask & (rfbExtClipUTF8 | rfbExtClipHTML | rfbExtClipDIB);
    if (masked == 0)
        return;

    unsigned char buf[12];
    buf[0] = rfbClientCutText;
    DiagnosticLog(DiagnosticLogLevelBasic, @"RFBConnection sendType: sent client message type %u (rfbClientCutText)", rfbClientCutText);
    buf[1] = 0;
    buf[2] = 0;
    buf[3] = 0;
    
    int32_t lenVal = htonl(-4);
    memcpy(buf + 4, &lenVal, 4);
    
    uint32_t flagsVal = htonl(rfbExtClipRequest | masked);
    memcpy(buf + 8, &flagsVal, 4);
    
    [self writeBytes:buf length:12];
}

- (void)sendClipboardNotify:(BOOL)available
{
    [self sendClipboardNotifyForFormats:(available ? rfbExtClipUTF8 : 0u)];
}

- (void)sendClipboardNotifyForFormats:(uint32_t)formatsMask
{
    unsigned char buf[12];
    buf[0] = rfbClientCutText;
    DiagnosticLog(DiagnosticLogLevelBasic, @"RFBConnection sendType: sent client message type %u (rfbClientCutText)", rfbClientCutText);
    buf[1] = 0;
    buf[2] = 0;
    buf[3] = 0;
    
    int32_t lenVal = htonl(-4);
    memcpy(buf + 4, &lenVal, 4);
    
    uint32_t flagsVal = htonl(rfbExtClipNotify | (formatsMask & 0x0000FFFFu));
    memcpy(buf + 8, &flagsVal, 4);
    
    [self writeBytes:buf length:12];
}

- (void)sendClipboardProvide:(NSString *)str
{
    localClipboardSnapshot = [[ClipboardSnapshot alloc] initWithPlainText:str
                                                               htmlString:nil
                                                          sourceImageData:nil];
    [self sendClipboardProvideForFormats:rfbExtClipUTF8];
}

- (void)sendClipboardProvideForFormats:(uint32_t)formatsMask
{
    ClipboardSnapshot *snapshot = localClipboardSnapshot;
    if (!snapshot)
        snapshot = [ClipboardCodec snapshotFromPasteboard:[NSPasteboard generalPasteboard]];

    NSMutableData *payload = [NSMutableData data];
    uint32_t providedMask = 0;

    for (int bit = 0; bit < 16; bit++)
    {
        uint32_t fmtBit = (1u << bit);
        if ((formatsMask & fmtBit) == 0)
            continue;

        NSData *itemData = nil;
        if (fmtBit == rfbExtClipUTF8)
            itemData = [snapshot utf8CrLfData];
        else if (fmtBit == rfbExtClipHTML)
            itemData = [snapshot cfHtmlData];
        else if (fmtBit == rfbExtClipDIB && ![snapshot hasText])
            itemData = [snapshot dibData];

        if (itemData && [itemData length] > 0 && [payload length] + 4 + [itemData length] <= kClipboardCodecMaxPayloadBytes)
        {
            uint32_t itemLenBE = htonl((uint32_t)[itemData length]);
            [payload appendBytes:&itemLenBE length:4];
            [payload appendData:itemData];
            providedMask |= fmtBit;
        }
    }

    if (providedMask != 0 && [payload length] > 0)
    {
        NSData *compressed = compressZlib(payload);
        if (compressed && [compressed length] > 0)
        {
            unsigned int msgSz = (unsigned int)(12 + [compressed length]);
            unsigned char *buf = malloc(msgSz);
            if (buf)
            {
                buf[0] = rfbClientCutText;
                DiagnosticLog(DiagnosticLogLevelBasic, @"RFBConnection sendType: sent client message type %u (rfbClientCutText)", rfbClientCutText);
                buf[1] = 0;
                buf[2] = 0;
                buf[3] = 0;

                int32_t lenVal = htonl(-(4 + (int32_t)[compressed length]));
                memcpy(buf + 4, &lenVal, 4);

                uint32_t flagsVal = htonl(rfbExtClipProvide | providedMask);
                memcpy(buf + 8, &flagsVal, 4);

                memcpy(buf + 12, [compressed bytes], [compressed length]);
                [self writeBytes:buf length:msgSz];
                free(buf);
            }
        }
    }

    if (pendingAutoPaste)
    {
        [self triggerPendingAutoPasteIfNeeded];
    }
}

- (void)recordRemotePasteboardChangeCount:(NSInteger)changeCount
{
    lastSyncedPasteboardChangeCount = changeCount;
    hasSyncedPasteboard = YES;
}

- (void)sendPasteboardToServer:(NSPasteboard *)pb
{
    [self sendPasteboardToServer:pb force:NO];
}

- (void)sendPasteboardToServer:(NSPasteboard *)pb force:(BOOL)force
{
    if (handshaker != nil || [server_ viewOnly] || _inputGatedForVirtualDisplayDecision) {
        return;
    }

    NSPasteboard *generalPB = [NSPasteboard generalPasteboard];
    if (!force && pb == generalPB) {
        NSInteger currentCount = [generalPB changeCount];
        if (hasSyncedPasteboard && currentCount == lastSyncedPasteboardChangeCount) {
            return;
        }
    }

    ClipboardSnapshot *snapshot = [ClipboardCodec snapshotFromPasteboard:pb];
    if (pb == generalPB) {
        lastSyncedPasteboardChangeCount = [generalPB changeCount];
        hasSyncedPasteboard = YES;
    }
    localClipboardSnapshot = snapshot;

    if (serverSupportsExtendedClipboard) {
        uint32_t availMask = [self extendedClipboardFormatMaskForSnapshot:snapshot];
        [self sendClipboardNotifyForFormats:availMask];
        return;
    }

    NSString *str = [snapshot plainText];
    if (!str)
        return;

    const char *cStr = [str cStringUsingEncoding:NSISOLatin1StringEncoding];
    if (cStr != NULL)
        [self sendStringToServersClipboard:cStr length:(unsigned int)strlen(cStr)];
}

- (void)sendStringToServersClipboard:(const char *)cStr length:(unsigned)len
{
    if ([server_ viewOnly])
        return;
    
    unsigned int            msgSz = sizeof(rfbClientCutTextMsg) + len;
    rfbClientCutTextMsg     *msg = malloc(msgSz);

    if (msg == NULL) {
        NSLog(@"Not enough memory to store pasteboard contents");
        return;
    }

    msg->type = rfbClientCutText;
    DiagnosticLog(DiagnosticLogLevelBasic, @"RFBConnection sendType: sent client message type %u (rfbClientCutText)", rfbClientCutText);
    msg->length = htonl(len);
    memcpy((char *)(msg + 1), cStr, len);
    [self writeBytes:(unsigned char *)msg length:msgSz];
    free(msg);
}

- (void)pasteConfirmation:(NSWindow *)sheet returnCode:(int)code
              contextInfo:(void *)contextInfo
{
    NSString *str = (__bridge_transfer NSString *)contextInfo;
    if (code == NSAlertFirstButtonReturn) {
        NSData  *data = [str dataUsingEncoding:NSISOLatin1StringEncoding
                          allowLossyConversion:YES];
        [self sendStringToServersClipboard:[data bytes] length:(unsigned int)[data length]];
    }
}

- (EventFilter *)eventFilter
{  return _eventFilter;  }

- (Session *)session
{
    return session;
}

- (SshTunnel *)sshTunnel
{
    return sshTunnel;
}

- (void)reallyWriteBytes:(unsigned char*)bytes length:(unsigned int)length
{
    NSData *sealedData = nil;
    if (_ardRecordLayer && [_ardRecordLayer isOutboundActive]) {
        NSError *recErr = nil;
        sealedData = [_ardRecordLayer sealPlaintextBytes:bytes length:length error:&recErr];
        if (!sealedData) {
            DiagnosticLog(DiagnosticLogLevelBasic, @"[Conn %p fd=%d] ARDRecordLayer outbound failure: %@", self, [self fileDescriptor], recErr);
            [self terminateConnection:NSLocalizedString(@"ProtocolError", nil)];
            return;
        }
        bytes = (unsigned char *)[sealedData bytes];
        length = (unsigned int)[sealedData length];
    }

    int result;
    int written = 0;

    if (IsDiagnosticLoggingEnabled(DiagnosticLogLevelVerbose)) {
        NSMutableString *hexStr = [NSMutableString string];
        NSUInteger dumpLen = length < 32 ? length : 32;
        for (NSUInteger i = 0; i < dumpLen; i++) {
            [hexStr appendFormat:@"%02X ", bytes[i]];
        }
        if (length > 32) [hexStr appendString:@"..."];
        DiagnosticLog(DiagnosticLogLevelVerbose, @"Socket write %u bytes [Type byte: %d]: %@", length, length > 0 ? bytes[0] : -1, hexStr);
    }

    do {
        result = (int)write([socketHandler fileDescriptor], bytes + written, length);
        if(result >= 0) {
            length -= result;
            written += result;
        } else {
            if(errno == EAGAIN) {
                continue;
            }
            if(errno == EPIPE) {
                DiagnosticLog(DiagnosticLogLevelBasic, @"Socket write failed with EPIPE (Server closed connection)");
				NSString *reason = NSLocalizedString( @"ServerClosed", nil );
                [self terminateConnection:reason];
                return;
            }
            DiagnosticLog(DiagnosticLogLevelBasic, @"Socket write failed with errno %d (%s)", errno, strerror(errno));
			NSString *reason = NSLocalizedString( @"ServerError", nil );
			reason = [NSString stringWithFormat: reason, strerror(errno)];
            [self terminateConnection:reason];
            return;
        }
    } while(length > 0);
}

- (void)writeBytes:(unsigned char *)bytes length:(unsigned int)length
{
    if (bufferLen > 0) {
        [self writeBufferedBytes:bytes length:length];
        [self writeBuffer];
    } else
        [self reallyWriteBytes:bytes length:length];
}

/* Writes the bytes to a buffer. Note that the buffering reduces context
 * switches to the kernel and network traffic. */
- (void)writeBufferedBytes:(unsigned char *)bytes length:(unsigned int)length
{
    if (bufferLen + length > BUFFER_SIZE) {
        [self writeBuffer];
        if (length > BUFFER_SIZE) {
            [self reallyWriteBytes: bytes length: length];
            return;
        }
    }

    memcpy(writeBuffer + bufferLen, bytes, length);
    bufferLen += length;
    lastBufferedIsMouseMovement = NO;
}

- (void)writeBuffer
{
    if (bufferLen == 0)
        return;

    [self reallyWriteBytes:writeBuffer length:bufferLen];
    bufferLen = 0;
    lastBufferedIsMouseMovement = NO;
}

- (void)writeRFBString:(NSString *)aString {
    const char	*str = [aString UTF8String]; // null-terminated utf8-encoded string
	CARD32      len=htonl(strlen(str));
	[self writeBufferedBytes:(unsigned char *)&len length:4];
	[self writeBufferedBytes:(unsigned char *)str length:len];
}

- (void)writeSetDesktopSize:(NSSize)size
{
    if (isAppleServer) {
        if (!_virtualDisplayActive || [self viewOnly]) {
            return;
        }
        if (_awaitingVirtualDisplayLayout || _mediaOfferInFlight) {
            // Keep at most one 0x1d display change or media offer in flight at a time.
            _pendingVirtualDisplaySize = size;
            _hasPendingVirtualDisplaySize = YES;
            return;
        }

        NSDate *now = [NSDate date];
        if (NSEqualSizes(size, lastDesktopSizeSent) &&
            lastDesktopSizeTime != nil &&
            [now timeIntervalSinceDate:lastDesktopSizeTime] < 0.25) {
            return;
        }

        CGFloat localScale = [[session window] backingScaleFactor];
        if (localScale < 1.0) localScale = 1.0;
        double refresh = _highPerformanceMode ? 60.0 : 30.0;
        BOOL align16 = _highPerformanceMode && ([self _effectiveBandwidthProfile] == ARDMediaBandwidthProfileConstrained);
        ARDVirtualDisplayMode mode = [ARDDisplayConfiguration modeFittingPointSize:size
                                                                      backingScale:localScale
                                                                       refreshRate:refresh
                                                                   alignTo16Points:align16];

        // Disarm AutoFrameBufferUpdate to 1x1 and pause FramebufferUpdateRequests until
        // the new 0x451 layout arrives, preventing ScreensharingAgent shrink-race crashes.
        _awaitingVirtualDisplayLayout = YES;
        _appleAutoUpdateArmed = NO;
        _hasSentAppleAutoInterval = YES;
        _lastSentAppleAutoIntervalUs = UINT32_MAX;
        NSData *disarm = [ARDDisplayConfiguration autoFramebufferUpdateMessageWithIntervalMicroseconds:UINT32_MAX width:1 height:1];
        NSData *cfg = [ARDDisplayConfiguration setDisplayConfigurationMessageForMode:mode dynamic:YES];
        DiagnosticLog(DiagnosticLogLevelBasic,
                      @"[Conn %p fd=%d] Sending ARD SetDisplayConfiguration (0x1d): %ux%u pt (%ux%u px, dynamic=YES)",
                      self, [self fileDescriptor], mode.pointWidth, mode.pointHeight, mode.pixelWidth, mode.pixelHeight);
        [self writeBufferedBytes:(unsigned char *)[disarm bytes] length:(unsigned int)[disarm length]];
        [self writeBufferedBytes:(unsigned char *)[cfg bytes] length:(unsigned int)[cfg length]];
        [self writeBuffer];

        _receivedExternalResize = NO;
        lastDesktopSizeSent = size;
        lastDesktopSizeSentTimestamp = [NSDate timeIntervalSinceReferenceDate];
        lastDesktopSizeTime = now;
        return;
    }

    rfbSetDesktopSizeMsg msg;
    rfbScreenLayout screen;

    if (!_serverSupportsSetDesktopSize) {
        return;
    }

    // Avoid sending duplicate sizes and debounce rapid resize events
    NSDate *now = [NSDate date];
    if (NSEqualSizes(size, lastDesktopSizeSent) &&
        lastDesktopSizeTime != nil &&
        [now timeIntervalSinceDate:lastDesktopSizeTime] < 0.1) {
        // Same size as last sent, and sent within last 100ms - skip
        return;
    }

    // Build the message header
    msg.type = rfbSetDesktopSize;
    DiagnosticLog(DiagnosticLogLevelBasic, @"RFBConnection sendType: sent client message type %u (rfbSetDesktopSize)", rfbSetDesktopSize);
    msg.pad1 = 0;
    msg.width = htons((CARD16)size.width);
    msg.height = htons((CARD16)size.height);
    msg.numScreens = 1;
    msg.pad2 = 0;

    // Send message header
    [self writeBytes:(unsigned char*)&msg length:sz_rfbSetDesktopSizeMsg];

    // Build and send single screen layout
    screen.id = htonl(0);
    screen.x = htons(0);
    screen.y = htons(0);
    screen.width = htons((CARD16)size.width);
    screen.height = htons((CARD16)size.height);
    screen.flags = htonl(0);

    [self writeBytes:(unsigned char*)&screen length:sz_rfbScreenLayout];

    // Update tracking
    _receivedExternalResize = NO;
    lastDesktopSizeSent = size;
    lastDesktopSizeSentTimestamp = [NSDate timeIntervalSinceReferenceDate];
    lastDesktopSizeTime = [NSDate date];
}

- (void)viewFrameDidChange:(NSNotification *)aNotification
{
	[self removeMouseMovedTrackingRect];
	[self installMouseMovedTrackingRect];
    [[rfbView window] invalidateCursorRectsForView: rfbView];
}

- (FrameBuffer *)frameBuffer
{
    return frameBuffer;
}

- (NSString *)infoString
{
    NSString    *endian;
    NSString    *trueColor;

    endian = NSLocalizedString([frameBuffer serverIsBigEndian] ?  @"big-endian" : @"little-endian", nil);
    trueColor = NSLocalizedString(frameBuffer->pixelFormat.trueColour ? @"yes" : @"no", nil);

    NSString *baseInfo =
        [NSString stringWithFormat: NSLocalizedString(@"ServerInfo", nil),
                serverMajorVersion, serverMinorVersion,
                (int)[frameBuffer size].width, (int)[frameBuffer size].height,
                frameBuffer->pixelFormat.bitsPerPixel,
                frameBuffer->pixelFormat.depth, endian, trueColor,
                frameBuffer->pixelFormat.redMax,
                frameBuffer->pixelFormat.greenMax,
                frameBuffer->pixelFormat.blueMax,
                frameBuffer->pixelFormat.redShift,
                frameBuffer->pixelFormat.greenShift,
                frameBuffer->pixelFormat.blueShift];
    if (_lowPowerMode) {
        return [NSString stringWithFormat:@"%@\n%@", baseInfo, NSLocalizedString(@"LowPowerModeInfoActive", nil)];
    }
    return baseInfo;
}

static NSString* byteString(double d)
{
    if(d < 10000) {
        return [NSString stringWithFormat:@"%u", (unsigned)d];
    } else if(d < (1024*1024)) {
        return [NSString stringWithFormat:@"%.2fKB", d / 1024];
    } else if(d < (1024*1024*1024)) {
        return [NSString stringWithFormat:@"%.2fMB", d / (1024*1024)];
    } else {
        return [NSString stringWithFormat:@"%.2fGB", d / (1024*1024*1024)];
    }
}

- (NSString *)statisticsString
{
    FrameBufferUpdateReader* reader = [rfbProtocol frameBufferUpdateReader];
    double  represented = [reader bytesRepresented];

    return
        [NSString stringWithFormat: NSLocalizedString(@"ConnectionStatistics", nil),
            byteString(bytesReceived), byteString(represented),
            represented/bytesReceived, (unsigned)[reader rectanglesTransferred],
            [reader rectsByTypeString]
    	];
}

- (void)installMouseMovedTrackingRect
{
    NSWindow *window = [rfbView window];
    NSPoint mousePoint = [rfbView convertPoint: [window convertPointFromScreen: [NSEvent mouseLocation]] fromView: nil];
	BOOL mouseInVisibleRect = [rfbView mouse: mousePoint inRect: [rfbView visibleRect]];

    if (_mouseMovedTrackingTag)
        [rfbView removeTrackingRect: _mouseMovedTrackingTag];
	_mouseMovedTrackingTag = [rfbView addTrackingRect: [rfbView bounds] owner: self userData: nil assumeInside: mouseInVisibleRect];
	if (mouseInVisibleRect)
		[window setAcceptsMouseMovedEvents: YES];
}

- (void)removeMouseMovedTrackingRect
{
    if (_mouseMovedTrackingTag)
    {
        [rfbView removeTrackingRect: _mouseMovedTrackingTag];
        [[rfbView window] setAcceptsMouseMovedEvents: NO];
        _mouseMovedTrackingTag = 0;
    }
}

- (void)mouseEntered:(NSEvent *)theEvent {
    [[rfbView window] setAcceptsMouseMovedEvents: YES];
}

- (void)mouseExited:(NSEvent *)theEvent {
    [[rfbView window] setAcceptsMouseMovedEvents: NO];
}



- (void)setFrameBufferUpdateSeconds: (float)seconds {
    int     hadManualUpdates = _hasManualFrameBufferUpdates;

	_frameBufferUpdateSeconds = seconds;
	_hasManualFrameBufferUpdates = _frameBufferUpdateSeconds >= [[PrefController sharedController] maxPossibleFrameBufferUpdateSeconds];

    if (_ardMediaSession) {
        [_ardMediaSession setMinPresentationInterval:_hasManualFrameBufferUpdates ? 0.0 : (double)_frameBufferUpdateSeconds];
        [_ardMediaSession setVideoPresentationPaused:(_displayPaused || _hasManualFrameBufferUpdates)];
    }
    if (_negotiatedApple889 && !_highPerformanceMode) {
        [self _syncAppleAutoFramebufferUpdate];
    } else if (hadManualUpdates && !_hasManualFrameBufferUpdates && !_displayPaused) {
        [self requestFrameBufferUpdate:nil];
    }
}

- (void)setLowPowerMode:(BOOL)lowPower
{
    _lowPowerMode = lowPower;
    if (!lowPower) {
        _inputBoostUntil = 0.0;
        [self _flushPendingMouseMove];
    }
    if (_ardMediaSession) {
        [_ardMediaSession setLowPowerMode:lowPower];
    }
    if (_negotiatedApple889 && !_highPerformanceMode) {
        [self _syncAppleAutoFramebufferUpdate];
    }
}

- (void)setDisplayPaused:(BOOL)paused
{
    BOOL wasPaused = _displayPaused;
    _displayPaused = paused;
    if (_ardMediaSession) {
        [_ardMediaSession setVideoPresentationPaused:(paused || _hasManualFrameBufferUpdates)];
    }
    if (paused) {
        [_frameUpdateTimer invalidate];
        _frameUpdateTimer = nil;
    }
    if (_negotiatedApple889 && !_highPerformanceMode) {
        if (wasPaused && !paused && frameBuffer) {
            NSSize fbSize = [frameBuffer size];
            [self requestUpdate:NSMakeRect(0, 0, fbSize.width, fbSize.height) incremental:NO];
        }
        [self _syncAppleAutoFramebufferUpdate];
    } else if (wasPaused && !paused && !_hasManualFrameBufferUpdates) {
        [self requestFrameBufferUpdate:nil];
    }
}

- (void)noteUserInput
{
    if (!_lowPowerMode) {
        return;
    }
    _inputBoostUntil = CFAbsoluteTimeGetCurrent() + 0.25;
    if (_ardMediaSession) {
        [_ardMediaSession noteUserInput];
    }
}

@end
