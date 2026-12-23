//
//  RDPConnection.h
//  Chicken
//
//  Created for Chicken Fork RDP integration.
//

#import <Cocoa/Cocoa.h>
#import "RemoteConnection.h"
#import "IServerData.h"

@class ClipboardSnapshot;
@class EventFilter;
@class ProtectedSecret;
@class RDPFrameBuffer;
@class Session;
@class RFBView;
@class SshTunnel;

typedef NS_ENUM(NSInteger, RDPDisconnectDisposition) {
    RDPDisconnectDispositionCleanClose = 0,
    RDPDisconnectDispositionNotifyManualReconnect = 1,
    RDPDisconnectDispositionNotifyNoReconnect = 2,
    RDPDisconnectDispositionReconnectable = 3,
};

@interface RDPConnection : NSObject <RemoteConnection>
{
    id<IServerData> server_;
    __weak Session *session;
    __weak RFBView *rfbView;
    RDPFrameBuffer *frameBuffer;
    EventFilter *_eventFilter;
    SshTunnel *sshTunnel;
    ProtectedSecret *_passwordSecret;
    NSString *username;
    NSFileHandle *socketHandler;

    void *freerdpInstance;
    void *freerdpContext;
    void *dispContext;
    void *cliprdrContext;
    void *gfxContext;

@public
    BOOL dispReady;
    BOOL cliprdrReady;

@protected
    NSThread *workerThread;
    BOOL isConnected;
    BOOL shouldStop;
    BOOL authCancelled;
    void *stopEvent;
    void *wakeEvent;

    unsigned int _pressedButtons;
    NSSize currentDesktopSize;
    NSSize pendingDesktopSize;
    BOOL hasPendingDesktopSize;
    NSSize lastDesktopSizeSent;
    NSTimeInterval lastDesktopSizeSentTime;

    NSTrackingRectTag _mouseMovedTrackingTag;
    uint16_t lastSentMouseX;
    uint16_t lastSentMouseY;
    CGFloat _scrollAccumulatorX;
    CGFloat _scrollAccumulatorY;

    BOOL desiredNumLockOn;
    BOOL serverNumLockKnown;
    BOOL serverNumLockOn;

    NSLock *clipboardLock;
    ClipboardSnapshot *localClipboardSnapshot;
    NSInteger lastSyncedPasteboardChangeCount;
    BOOL hasSyncedPasteboard;
    BOOL pendingAutoPaste;
    NSTimer *autoPasteFallbackTimer;

    NSMutableArray<NSNumber *> *remoteClipboardRequestQueue;
    uint32_t remoteClipboardCurrentFormatId;
    NSMutableDictionary<NSNumber *, NSString *> *serverFormatNamesById;
    NSString *remoteClipboardPendingText;
    NSString *remoteClipboardPendingHtml;
    NSData *remoteClipboardPendingPngData;

    BOOL _lowPowerMode;
    BOOL _displayPaused;
    BOOL _hasManualFrameBufferUpdates;
    BOOL _manualRefreshPending;
    BOOL _sentSuppressOutput;
    uint32_t _frameBufferUpdateUs;
    CFAbsoluteTime _inputBoostUntil;
    CFAbsoluteTime _lastFrameAckTime;
    uint32_t _gfxTotalFramesDecoded;
    NSLock *dirtyLock;
    NSRect _pendingDirtyRects[8];
    NSUInteger _pendingDirtyRectCount;
    BOOL _dirtyFlushScheduled;
    BOOL _needsFullRefreshOnResume;
    BOOL _hasPendingMouseMove;
    uint16_t _pendingMouseX;
    uint16_t _pendingMouseY;
    CFAbsoluteTime _lastMouseMoveSentTime;
    NSTimer *_mouseCoalesceTimer;
}

- (id)initWithFileHandle:(NSFileHandle *)file server:(id<IServerData>)server;
- (id)initWithServer:(id<IServerData>)server sshTunnel:(SshTunnel *)tunnel;
- (Session *)session;

- (void)checkAndRequestDesktopResizeIfNeeded;
- (void)notifyDirtyRect:(NSRect)rect;
- (void)notifyDesktopResize:(NSSize)newSize;
- (void)notifyConnected;
- (void)notifyDisconnected:(NSString *)reason;
- (void)notifyDisconnectedCleanly;
- (void)notifyDisconnectedWithoutAutoReconnect:(NSString *)reason;
- (void)notifyDisconnectedWithoutReconnect:(NSString *)reason;
- (void)notifyServerCursor:(NSCursor *)cursor;
- (void)syncKeyboardLockState;
- (void)handleServerKeyboardIndicators:(uint16_t)ledFlags;
- (void)setLowPowerMode:(BOOL)lowPower;
- (void)setDisplayPaused:(BOOL)paused;
- (void)noteUserInput;

+ (RDPDisconnectDisposition)disconnectDispositionForErrorInfo:(uint32_t)errInfo
                                                    lastError:(uint32_t)lastError
                                              eventLoopFailed:(BOOL)eventLoopFailed
                                              shallDisconnect:(BOOL)shallDisconnect
                                                       reason:(NSString **)outReason;

+ (NSString *)stringFromUnicodeClipboardData:(NSData *)data;
+ (NSData *)unicodeClipboardDataFromString:(NSString *)string;

@end
