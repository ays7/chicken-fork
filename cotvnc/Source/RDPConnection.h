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
    NSString *password;
    NSString *username;
    NSFileHandle *socketHandler;

    void *freerdpInstance;
    void *freerdpContext;
    void *dispContext;
    void *cliprdrContext;

@public
    BOOL dispReady;
    BOOL cliprdrReady;

@protected
    NSThread *workerThread;
    BOOL isConnected;
    BOOL shouldStop;
    BOOL authCancelled;
    void *stopEvent;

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

+ (RDPDisconnectDisposition)disconnectDispositionForErrorInfo:(uint32_t)errInfo
                                                    lastError:(uint32_t)lastError
                                              eventLoopFailed:(BOOL)eventLoopFailed
                                              shallDisconnect:(BOOL)shallDisconnect
                                                       reason:(NSString **)outReason;

+ (NSString *)stringFromUnicodeClipboardData:(NSData *)data;
+ (NSData *)unicodeClipboardDataFromString:(NSString *)string;

@end
