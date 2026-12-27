//
//  RDPConnection.m
//  Chicken
//
//  Created for Chicken Fork RDP integration.
//

#import "RDPConnection.h"
#import "ProtectedSecret.h"
#import "PowerPacingMath.h"
#import "ScrollWheelMath.h"
#import "ClipboardCodec.h"
#import "RDPFrameBuffer.h"
#import "Session.h"
#import "RFBView.h"
#import "EventFilter.h"
#import "SshTunnel.h"
#import "Profile.h"
#import "ProfileDataManager.h"
#import "PrefController.h"
#import "ServerBase.h"
#import "ServerDataManager.h"
#import <Security/Security.h>
#import <SecurityInterface/SFCertificateTrustPanel.h>
#define XK_MISCELLANY
#include "keysymdef.h"

#include <freerdp/freerdp.h>
#include <freerdp/error.h>
#include <freerdp/client.h>
#include <freerdp/graphics.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/codec/color.h>
#include <freerdp/client/disp.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/event.h>
#include <freerdp/multitransport.h>
#include <freerdp/channels/drdynvc.h>
#include <winpr/synch.h>
#include <sys/socket.h>
#include <netdb.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#include <errno.h>
#include <winpr/input.h>
#include <mach/mach_time.h>

struct rdp_chicken_context
{
    rdpClientContext common;
    void *connection; // __bridge void * to RDPConnection
    pEndPaint original_EndPaint;
    pDesktopResize original_DesktopResize;
    pcRdpgfxEndFrame original_GfxEndFrame;
    pSurfaceFrameAcknowledge original_SurfaceFrameAcknowledge;
};
typedef struct rdp_chicken_context rdpChickenContext;

struct rdp_chicken_pointer
{
    rdpPointer pointer;
    void *cursor;
};
typedef struct rdp_chicken_pointer rdpChickenPointer;

static BOOL rdp_client_global_init(void) { return TRUE; }
static void rdp_client_global_uninit(void) {}
static BOOL rdp_client_new(freerdp *instance, rdpContext *context) { return TRUE; }
static void rdp_client_free(freerdp *instance, rdpContext *context) {}
static int rdp_client_start(rdpContext *context) { return 0; }
static int rdp_client_stop(rdpContext *context) { return 0; }

static BOOL rdp_BeginPaint(rdpContext *context);
static BOOL rdp_EndPaint(rdpContext *context);
static BOOL rdp_DesktopResize(rdpContext *context);
static BOOL rdp_SetKeyboardIndicators(rdpContext *context, UINT16 led_flags);
static BOOL rdp_SurfaceFrameAcknowledge(rdpContext *context, UINT32 frameId);
static UINT rdp_gfx_OnOpen(RdpgfxClientContext *context, BOOL *do_caps_advertise, BOOL *send_frame_acks);
static UINT rdp_gfx_EndFrame(RdpgfxClientContext *context, const RDPGFX_END_FRAME_PDU *endFrame);
static BOOL rdp_PreConnect(freerdp *instance);
static BOOL rdp_PostConnect(freerdp *instance);
static void rdp_PostDisconnect(freerdp *instance);
static int rdp_VerifyX509Certificate(freerdp *instance, const BYTE *data, size_t length,
                                     const char *hostname, UINT16 port, DWORD flags);
static BOOL rdp_AuthenticateEx(freerdp *instance, char **username, char **password,
                               char **domain, rdp_auth_reason reason);

static BOOL rdp_Pointer_New(rdpContext *context, rdpPointer *pointer);
static void rdp_Pointer_Free(rdpContext *context, rdpPointer *pointer);
static BOOL rdp_Pointer_Set(rdpContext *context, rdpPointer *pointer);
static BOOL rdp_Pointer_SetNull(rdpContext *context);
static BOOL rdp_Pointer_SetDefault(rdpContext *context);
static BOOL rdp_Pointer_SetPosition(rdpContext *context, UINT32 x, UINT32 y);

static void rdp_OnChannelConnected(void *context, const ChannelConnectedEventArgs *e);
static void rdp_OnChannelDisconnected(void *context, const ChannelDisconnectedEventArgs *e);

static UINT rdp_disp_DisplayControlCaps(DispClientContext *disp, UINT32 MaxNumMonitors,
                                        UINT32 MaxMonitorAreaFactorA, UINT32 MaxMonitorAreaFactorB);
static UINT rdp_cliprdr_ServerCapabilities(CliprdrClientContext *cliprdr, const CLIPRDR_CAPABILITIES *capabilities);
static UINT rdp_cliprdr_MonitorReady(CliprdrClientContext *cliprdr, const CLIPRDR_MONITOR_READY *monitorReady);
static UINT rdp_cliprdr_ServerFormatList(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_LIST *formatList);
static UINT rdp_cliprdr_ServerFormatListResponse(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_LIST_RESPONSE *formatListResponse);
static UINT rdp_cliprdr_ServerFormatDataRequest(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_DATA_REQUEST *formatDataRequest);
static UINT rdp_cliprdr_ServerFormatDataResponse(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_DATA_RESPONSE *formatDataResponse);

enum {
    kChickenClipFormatHTMLFormat = 0xD010,
    kChickenClipFormatTextHTML   = 0xD011,
    kChickenClipFormatPNG        = 0xD012,
    kChickenClipFormatImagePNG   = 0xD013,
    kChickenClipFormatImageBMP   = 0xD014,
};

static int64_t rdp_diag_now_ms(void)
{
    return (int64_t)(CFAbsoluteTimeGetCurrent() * 1000.0);
}

static BOOL rdp_diag_should_log(int64_t *lastMs, int64_t nowMs, int64_t intervalMs)
{
    int64_t prev = __atomic_load_n(lastMs, __ATOMIC_RELAXED);
    if (prev > 0 && (nowMs - prev) < intervalMs)
        return NO;
    return __atomic_compare_exchange_n(lastMs, &prev, nowMs, false, __ATOMIC_RELAXED, __ATOMIC_RELAXED);
}

@interface RDPConnection ()
{
    NSLock *inputLock;
    NSLock *frameAckLock;
    RDPFrameAckQueue _frameAckQueue;
    int64_t _lastPausedRecoverCheckMs;
    int64_t _lastInputFailLogMs;
    int64_t _lastAckFailLogMs;
}
- (void)threadMain:(id)arg;
- (void)setupCliprdr:(CliprdrClientContext *)cliprdr;
- (void)handleMonitorReadyPasteboardSync;
- (BOOL)announceClipboardSnapshotToServer:(ClipboardSnapshot *)snapshot;
- (void)sendPasteboardToServer:(NSPasteboard *)pasteboard force:(BOOL)force;
- (void)sendSyntheticPasteShortcut;
- (void)triggerPendingAutoPasteIfNeeded;
- (NSData *)clipboardDataForRequestedFormatId:(uint32_t)formatId;
- (void)handleServerFormatList:(const CLIPRDR_FORMAT_LIST *)formatList cliprdr:(CliprdrClientContext *)cliprdr;
- (void)handleServerFormatDataResponse:(const CLIPRDR_FORMAT_DATA_RESPONSE *)formatDataResponse cliprdr:(CliprdrClientContext *)cliprdr;
- (void)performDelayedDesktopSize;
- (void)attachGraphicsPipelinePacing:(RdpgfxClientContext *)gfx;
- (void)detachGraphicsPipelinePacing;
- (UINT)handleGfxEndFrame:(const RDPGFX_END_FRAME_PDU *)endFrame gfx:(RdpgfxClientContext *)gfx;
- (BOOL)handleSurfaceFrameAcknowledge:(UINT32)frameId context:(rdpContext *)ctx;
- (void)notePaintCompletedOnWorkerThread;
- (void)_flushPendingMouseMove;
- (void)_recordInputFailureLocked:(rdpContext *)ctx action:(const char *)action;
- (void)_noteChannelConnected:(const char *)name;
- (void)_noteChannelDisconnected:(const char *)name;
- (void)_recoverPausedDisplayIfNeeded;
@end

@implementation RDPConnection

- (id)initWithFileHandle:(NSFileHandle *)file server:(id<IServerData>)server
{
    if ((self = [super init]))
    {
        server_ = server;
        if ([server passwordSecret])
            _passwordSecret = [[server passwordSecret] copy];
        if ([server username])
            username = [[server username] copy];
        socketHandler = file;
        _eventFilter = [[EventFilter alloc] initWithConnection:(id<RemoteConnection>)self];
        frameBuffer = [[RDPFrameBuffer alloc] initWithSize:NSMakeSize(1024, 768)];
        currentDesktopSize = NSMakeSize(1024, 768);
        stopEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
        wakeEvent = CreateEvent(NULL, FALSE, FALSE, NULL);
        inputLock = [[NSLock alloc] init];
        frameAckLock = [[NSLock alloc] init];
        clipboardLock = [[NSLock alloc] init];
        dirtyLock = [[NSLock alloc] init];
        RDPFrameAckQueueReset(&_frameAckQueue);
        remoteClipboardRequestQueue = [[NSMutableArray alloc] init];
        serverFormatNamesById = [[NSMutableDictionary alloc] init];
        lastSentMouseX = UINT16_MAX;
        lastSentMouseY = UINT16_MAX;
        desiredNumLockOn = YES;
        serverNumLockKnown = NO;
        serverNumLockOn = NO;
    }
    return self;
}

- (id)initWithServer:(id<IServerData>)server sshTunnel:(SshTunnel *)tunnel
{
    if ((self = [super init]))
    {
        server_ = server;
        if ([server passwordSecret])
            _passwordSecret = [[server passwordSecret] copy];
        if ([server username])
            username = [[server username] copy];
        sshTunnel = tunnel;
        _eventFilter = [[EventFilter alloc] initWithConnection:(id<RemoteConnection>)self];
        frameBuffer = [[RDPFrameBuffer alloc] initWithSize:NSMakeSize(1024, 768)];
        currentDesktopSize = NSMakeSize(1024, 768);
        stopEvent = CreateEvent(NULL, TRUE, FALSE, NULL);
        wakeEvent = CreateEvent(NULL, FALSE, FALSE, NULL);
        inputLock = [[NSLock alloc] init];
        frameAckLock = [[NSLock alloc] init];
        clipboardLock = [[NSLock alloc] init];
        dirtyLock = [[NSLock alloc] init];
        RDPFrameAckQueueReset(&_frameAckQueue);
        remoteClipboardRequestQueue = [[NSMutableArray alloc] init];
        serverFormatNamesById = [[NSMutableDictionary alloc] init];
        lastSentMouseX = UINT16_MAX;
        lastSentMouseY = UINT16_MAX;
        desiredNumLockOn = YES;
        serverNumLockKnown = NO;
        serverNumLockOn = NO;
    }
    return self;
}

- (void)dealloc
{
    [self removeMouseMovedTrackingRect];
    [self closeConnection];

    if (stopEvent)
    {
        CloseHandle(stopEvent);
        stopEvent = NULL;
    }
    if (wakeEvent)
    {
        CloseHandle(wakeEvent);
        wakeEvent = NULL;
    }
}

#pragma mark - FreeRDP Initialization & Thread

- (CGFloat)currentRetinaScale
{
    if (![server_ respondsToSelector:@selector(useRetina)] || ![server_ useRetina])
        return 1.0;

    NSWindow *win = session ? [session window] : [rfbView window];
    CGFloat scale = win ? [win backingScaleFactor] : 0.0;
    if (scale <= 0.0)
    {
        NSScreen *screen = win ? [win screen] : [NSScreen mainScreen];
        scale = screen ? [screen backingScaleFactor] : 1.0;
    }
    return scale > 0.0 ? scale : 1.0;
}

- (UINT32)desktopScaleFactorForBackingScale:(CGFloat)backingScale
{
    if (![server_ respondsToSelector:@selector(useRetina)] || ![server_ useRetina])
        return 100;

    int configured = [server_ respondsToSelector:@selector(rdpScaleFactor)] ? [server_ rdpScaleFactor] : 0;
    UINT32 factor = (configured > 0) ? (UINT32)configured : (UINT32)llround(backingScale * 100.0);
    if (factor < 100) factor = 100;
    if (factor > 500) factor = 500;
    return factor;
}

- (UINT32)deviceScaleFactorForDesktopScale:(UINT32)desktopScale
{
    if (desktopScale >= 180) return 180;
    if (desktopScale >= 140) return 140;
    return 100;
}

- (void)startFreeRDP
{
    RDP_CLIENT_ENTRY_POINTS entryPoints;
    ZeroMemory(&entryPoints, sizeof(entryPoints));
    entryPoints.Size = sizeof(entryPoints);
    entryPoints.Version = RDP_CLIENT_INTERFACE_VERSION;
    entryPoints.GlobalInit = rdp_client_global_init;
    entryPoints.GlobalUninit = rdp_client_global_uninit;
    entryPoints.ContextSize = sizeof(rdpChickenContext);
    entryPoints.ClientNew = rdp_client_new;
    entryPoints.ClientFree = rdp_client_free;
    entryPoints.ClientStart = rdp_client_start;
    entryPoints.ClientStop = rdp_client_stop;

    rdpContext *ctx = freerdp_client_context_new(&entryPoints);
    if (!ctx)
    {
        NSLog(@"[RDPConnection] Failed to create FreeRDP client context");
        [self notifyDisconnected:@"Failed to initialize FreeRDP"];
        return;
    }

    rdpChickenContext *chickenCtx = (rdpChickenContext *)ctx;
    chickenCtx->connection = (__bridge void *)self;

    freerdpInstance = ctx->instance;
    freerdpContext = ctx;

    freerdp *inst = ctx->instance;
    inst->PreConnect = rdp_PreConnect;
    inst->PostConnect = rdp_PostConnect;
    inst->PostDisconnect = rdp_PostDisconnect;
    inst->VerifyX509Certificate = rdp_VerifyX509Certificate;
    inst->AuthenticateEx = rdp_AuthenticateEx;

    PubSub_SubscribeChannelConnected(ctx->pubSub, (pChannelConnectedEventHandler)rdp_OnChannelConnected);
    PubSub_SubscribeChannelDisconnected(ctx->pubSub, (pChannelDisconnectedEventHandler)rdp_OnChannelDisconnected);

    rdpSettings *settings = ctx->settings;

    NSString *targetHost = [server_ host];
    int rawPort = [server_ port];
    in_port_t targetPort = (rawPort > 0 && rawPort <= UINT16_MAX) ? (in_port_t)rawPort : 0;
    if (sshTunnel != nil)
    {
        targetHost = @"127.0.0.1";
        targetPort = [sshTunnel localPort];
    }

    freerdp_settings_set_string(settings, FreeRDP_ServerHostname, [targetHost UTF8String]);
    freerdp_settings_set_uint32(settings, FreeRDP_ServerPort, targetPort > 0 ? targetPort : 3389);

    freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_MACINTOSH);
    freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_MACINTOSH);
    freerdp_settings_set_string(settings, FreeRDP_AuthenticationPackageList, "!kerberos,!u2u");

    NSString *userStr = username ? username : [server_ username];
    if (userStr && [userStr length] > 0)
    {
        NSString *domain = nil;
        NSString *cleanUser = nil;
        [ServerBase parseUsername:userStr domain:&domain username:&cleanUser];
        if (domain && [domain length] > 0)
            freerdp_settings_set_string(settings, FreeRDP_Domain, [domain UTF8String]);
        if (cleanUser && [cleanUser length] > 0)
            freerdp_settings_set_string(settings, FreeRDP_Username, [cleanUser UTF8String]);
    }
    // FreeRDP_Password is set just-in-time inside threadMain: right before freerdp_connect()
    // and scrubbed immediately after freerdp_connect() returns.

    NSSize prefSize = session ? [session preferredInitialDesktopSize] : NSZeroSize;
    if (prefSize.width < 200 || prefSize.height < 200)
    {
        NSRect viewRect = rfbView ? [rfbView bounds] : NSMakeRect(0, 0, 1024, 768);
        prefSize = viewRect.size;
    }
    BOOL useMultimon = session && [session useAllScreensActive];
    CGFloat initialScale = [self currentRetinaScale];
    if (!useMultimon && initialScale > 1.0)
    {
        prefSize.width *= initialScale;
        prefSize.height *= initialScale;
    }
    UINT32 initWidth = ((UINT32)prefSize.width) & ~1;
    UINT32 initHeight = (UINT32)prefSize.height;
    if (initWidth < 200) initWidth = 1024;
    if (initHeight < 200) initHeight = 768;
    if (initWidth > 8192) initWidth = 8192;
    if (initHeight > 8192) initHeight = 8192;

    currentDesktopSize = NSZeroSize;
    hasPendingDesktopSize = NO;
    lastDesktopSizeSent = NSZeroSize;
    lastDesktopSizeSentTime = 0.0;
    [frameBuffer setDisplayScale:useMultimon ? 1.0 : initialScale];
    if (rfbView && !useMultimon)
    {
        [rfbView setDisplayScale:initialScale];
    }
    [frameBuffer setSize:NSMakeSize(initWidth, initHeight)];

    freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, initWidth);
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, initHeight);
    UINT32 initDesktopScale = [self desktopScaleFactorForBackingScale:initialScale];
    UINT32 initDeviceScale = [self deviceScaleFactorForDesktopScale:initDesktopScale];
    freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, initDesktopScale);
    freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, initDeviceScale);

    if (useMultimon)
    {
        NSArray *descriptors = [session multiMonitorDescriptors];
        NSUInteger count = [descriptors count];
        if (count > 1)
        {
            rdpMonitor *monitors = (rdpMonitor *)calloc(count, sizeof(rdpMonitor));
            if (monitors)
            {
                for (NSUInteger i = 0; i < count; i++)
                {
                    NSDictionary *desc = [descriptors objectAtIndex:i];
                    monitors[i].x = [desc[@"rdpLeft"] intValue];
                    monitors[i].y = [desc[@"rdpTop"] intValue];
                    monitors[i].width = [desc[@"width"] intValue];
                    monitors[i].height = [desc[@"height"] intValue];
                    monitors[i].is_primary = [desc[@"isPrimary"] boolValue];
                    monitors[i].orig_screen = (UINT32)i;
                    monitors[i].attributes.physicalWidth = (UINT32)(monitors[i].width * 25.4 / 96.0);
                    monitors[i].attributes.physicalHeight = (UINT32)(monitors[i].height * 25.4 / 96.0);
                    monitors[i].attributes.orientation = 0;
                    UINT32 monDesktopScale = desc[@"desktopScaleFactor"] ? [desc[@"desktopScaleFactor"] unsignedIntValue] : 100;
                    UINT32 monDeviceScale = desc[@"deviceScaleFactor"] ? [desc[@"deviceScaleFactor"] unsignedIntValue] : 100;
                    monitors[i].attributes.desktopScaleFactor = monDesktopScale ? monDesktopScale : 100;
                    monitors[i].attributes.deviceScaleFactor = monDeviceScale ? monDeviceScale : 100;
                }
                freerdp_settings_set_bool(settings, FreeRDP_UseMultimon, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_Fullscreen, TRUE);
                freerdp_settings_set_bool(settings, FreeRDP_SupportMonitorLayoutPdu, TRUE);
                freerdp_settings_set_monitor_def_array_sorted(settings, monitors, count);
                free(monitors);
            }
        }
    }

    freerdp_settings_set_uint32(settings, FreeRDP_ColorDepth, 32);
    freerdp_settings_set_bool(settings, FreeRDP_FastPathInput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FastPathOutput, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_BitmapCacheEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_FrameMarkerCommandEnabled, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SurfaceFrameMarkerEnabled, TRUE);

    // Channels supported via static linking
    BOOL redirectClipboard = ![self viewOnly] &&
        (![server_ respondsToSelector:@selector(rdpRedirectClipboard)] || [server_ rdpRedirectClipboard]);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, redirectClipboard ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportDisplayControl, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_DynamicResolutionUpdate, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportDynamicChannels, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxPlanar, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxSmallCache, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxProgressive, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxProgressiveV2, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxH264, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_GfxAVC444v2, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RemoteFxCodec, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_NSCodec, TRUE);

    // Audio & Device Redirection (rdpsnd & rdpdr)
    int audioMode = [server_ respondsToSelector:@selector(rdpAudioMode)] ? [server_ rdpAudioMode] : 0;
    BOOL enableAudio = (audioMode == 0);
    BOOL remoteConsoleAudio = (audioMode == 1);

    freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, enableAudio);
    freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, remoteConsoleAudio);
    freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, enableAudio);

    // Keep unused hardware/filesystem device redirections disabled
    freerdp_settings_set_bool(settings, FreeRDP_RedirectDrives, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectHomeDrive, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectPrinters, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectSmartCards, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectSerialPorts, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_RedirectParallelPorts, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_NetworkAutoDetect, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportHeartbeatPdu, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportErrorInfoPdu, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_MouseHasWheel, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_HasHorizontalWheel, TRUE);
    // Enable reliable UDP multitransport (rdpeudp/rdpemt + Soft-Sync for rdpemsc/rdpeci/rdpgfx)
    // only for direct connections; SSH tunnels forward TCP only.
    BOOL enableUdp = (sshTunnel == nil);
    freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransport, enableUdp ? TRUE : FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_SupportMultitransportUdp, enableUdp ? TRUE : FALSE);
    freerdp_settings_set_uint32(settings, FreeRDP_MultitransportFlags,
                                 enableUdp ? TRANSPORT_TYPE_UDP_FECR : 0);

    // Security negotiation
    freerdp_settings_set_bool(settings, FreeRDP_NegotiateSecurityLayer, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_ExternalCertificateManagement, TRUE);
    freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_AutoAcceptCertificate, FALSE);

    // Apply network connection type & performance optimizations
    freerdp_set_connection_type(settings, CONNECTION_TYPE_AUTODETECT);
    freerdp_performance_flags_make(settings);
    UINT32 perfFlags = freerdp_settings_get_uint32(settings, FreeRDP_PerformanceFlags);
    perfFlags |= PERF_DISABLE_CURSOR_SHADOW;
    freerdp_settings_set_uint32(settings, FreeRDP_PerformanceFlags, perfFlags);

    shouldStop = NO;
    authCancelled = NO;
    workerThread = [[NSThread alloc] initWithTarget:self selector:@selector(threadMain:) object:nil];
    [workerThread start];
}

- (NSInteger)_probeRFBBannerOnHost:(NSString *)host port:(int)port
{
    if (!host || [host length] == 0 || port <= 0)
        return 0;

    char portBuf[16];
    snprintf(portBuf, sizeof(portBuf), "%d", port);

    struct addrinfo hints;
    memset(&hints, 0, sizeof(hints));
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;

    struct addrinfo *res = NULL;
    if (getaddrinfo([host UTF8String], portBuf, &hints, &res) != 0 || !res)
        return 0;

    NSInteger detected = 0;
    for (struct addrinfo *ai = res; ai != NULL && detected == 0; ai = ai->ai_next)
    {
        int fd = socket(ai->ai_family, ai->ai_socktype, ai->ai_protocol);
        if (fd < 0)
            continue;

        int flags = fcntl(fd, F_GETFL, 0);
        if (flags >= 0)
            fcntl(fd, F_SETFL, flags | O_NONBLOCK);

        int rc = connect(fd, ai->ai_addr, ai->ai_addrlen);
        if (rc < 0 && errno != EINPROGRESS)
        {
            close(fd);
            continue;
        }

        if (rc < 0)
        {
            struct pollfd pfd = { .fd = fd, .events = POLLOUT };
            if (poll(&pfd, 1, 300) <= 0)
            {
                close(fd);
                continue;
            }
            int soErr = 0;
            socklen_t soLen = sizeof(soErr);
            if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 || soErr != 0)
            {
                close(fd);
                continue;
            }
        }

        char banner[13];
        size_t got = 0;
        while (got < 12)
        {
            struct pollfd pfd = { .fd = fd, .events = POLLIN };
            if (poll(&pfd, 1, 300) <= 0)
                break;
            ssize_t n = recv(fd, banner + got, 12 - got, 0);
            if (n <= 0)
                break;
            got += (size_t)n;
        }
        close(fd);

        if (got >= 11 && strncmp(banner, "RFB 003.889", 11) == 0)
            detected = 2;
        else if (got >= 4 && strncmp(banner, "RFB ", 4) == 0)
            detected = 1;
    }

    freeaddrinfo(res);
    return detected;
}

- (NSString *)_userFriendlyErrorMessageForCode:(UINT32)err fallback:(const char *)errStr isProtocolMismatch:(BOOL *)outMismatch
{
    if (outMismatch)
        *outMismatch = NO;

    switch (err)
    {
        case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
        case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
        case FREERDP_ERROR_AUTHENTICATION_FAILED:
            return NSLocalizedString(@"Incorrect username or password.", nil);
        case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
            return NSLocalizedString(@"Missing username or password.", nil);
        case FREERDP_ERROR_CONNECT_ACCESS_DENIED:
        case FREERDP_ERROR_CONNECT_LOGON_TYPE_NOT_GRANTED:
            return NSLocalizedString(@"Access denied. This account may not have Remote Desktop permission.", nil);
        case FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED:
        case FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED:
        case FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE:
            return NSLocalizedString(@"Your password has expired and must be changed.", nil);
        case FREERDP_ERROR_CONNECT_ACCOUNT_LOCKED_OUT:
            return NSLocalizedString(@"Your account is locked out.", nil);
        case FREERDP_ERROR_CONNECT_ACCOUNT_DISABLED:
            return NSLocalizedString(@"Your account is disabled.", nil);
        case FREERDP_ERROR_CONNECT_ACCOUNT_EXPIRED:
            return NSLocalizedString(@"Your account has expired.", nil);
        case FREERDP_ERROR_CONNECT_ACCOUNT_RESTRICTION:
            return NSLocalizedString(@"Logon was denied due to an account restriction.", nil);
        case FREERDP_ERROR_CONNECT_TRANSPORT_FAILED:
        case FREERDP_ERROR_SECURITY_NEGO_CONNECT_FAILED:
        case FREERDP_ERROR_TLS_CONNECT_FAILED:
        {
            NSString *probeHost = (sshTunnel != nil) ? @"127.0.0.1" : [server_ host];
            int configuredPort = [server_ port] > 0 ? [server_ port] : 3389;
            int probePort = (sshTunnel != nil) ? [sshTunnel localPort] : configuredPort;
            NSInteger rfbKind = [self _probeRFBBannerOnHost:probeHost port:probePort];
            if (rfbKind == 2)
            {
                if (outMismatch) *outMismatch = YES;
                return NSLocalizedString(@"RDPProtocolMismatchARD", nil);
            }
            if (rfbKind == 1)
            {
                if (outMismatch) *outMismatch = YES;
                return NSLocalizedString(@"RDPProtocolMismatchVNC", nil);
            }
            if (configuredPort >= 5900 && configuredPort <= 5999)
            {
                if (outMismatch) *outMismatch = YES;
                return [NSString stringWithFormat:NSLocalizedString(@"RDPProtocolMismatchPort", nil), configuredPort];
            }
            if (err == FREERDP_ERROR_CONNECT_TRANSPORT_FAILED)
            {
                return [NSString stringWithFormat:NSLocalizedString(@"RDPTransportFailedHint", nil), configuredPort];
            }
            return errStr ? [NSString stringWithFormat:@"%s (0x%08X)", errStr, err] : @"RDP connection failed";
        }
        default:
            return errStr ? [NSString stringWithFormat:@"%s (0x%08X)", errStr, err] : @"RDP connection failed";
    }
}

- (BOOL)_isRetryableAuthError:(UINT32)err
{
    switch (err)
    {
        case FREERDP_ERROR_CONNECT_LOGON_FAILURE:
        case FREERDP_ERROR_CONNECT_WRONG_PASSWORD:
        case FREERDP_ERROR_AUTHENTICATION_FAILED:
        case FREERDP_ERROR_CONNECT_NO_OR_MISSING_CREDENTIALS:
            return YES;
        default:
            return NO;
    }
}

+ (RDPDisconnectDisposition)disconnectDispositionForErrorInfo:(uint32_t)errInfo
                                                    lastError:(uint32_t)lastError
                                              eventLoopFailed:(BOOL)eventLoopFailed
                                              shallDisconnect:(BOOL)shallDisconnect
                                                       reason:(NSString **)outReason
{
    if (outReason)
        *outReason = nil;

    uint32_t effectiveErrInfo = errInfo;
    if ((effectiveErrInfo == ERRINFO_SUCCESS || effectiveErrInfo == ERRINFO_NONE) &&
        GET_FREERDP_ERROR_CLASS(lastError) == FREERDP_ERROR_ERRINFO_CLASS)
    {
        effectiveErrInfo = GET_FREERDP_ERROR_TYPE(lastError);
    }

    switch (effectiveErrInfo)
    {
        case ERRINFO_LOGOFF_BY_USER:
        case ERRINFO_RPC_INITIATED_DISCONNECT_BY_USER:
            return RDPDisconnectDispositionCleanClose;

        case ERRINFO_RPC_INITIATED_DISCONNECT:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectAdminDisconnect", nil);
            return RDPDisconnectDispositionNotifyManualReconnect;

        case ERRINFO_RPC_INITIATED_LOGOFF:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectAdminLogoff", nil);
            return RDPDisconnectDispositionNotifyManualReconnect;

        case ERRINFO_IDLE_TIMEOUT:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectIdleTimeout", nil);
            return RDPDisconnectDispositionNotifyManualReconnect;

        case ERRINFO_LOGON_TIMEOUT:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectLogonTimeout", nil);
            return RDPDisconnectDispositionNotifyManualReconnect;

        case ERRINFO_DISCONNECTED_BY_OTHER_CONNECTION:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectOtherConnection", nil);
            return RDPDisconnectDispositionNotifyManualReconnect;

        case ERRINFO_SERVER_DENIED_CONNECTION:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectDenied", nil);
            return RDPDisconnectDispositionNotifyNoReconnect;

        case ERRINFO_SERVER_INSUFFICIENT_PRIVILEGES:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectInsufficientPrivileges", nil);
            return RDPDisconnectDispositionNotifyNoReconnect;

        case ERRINFO_SERVER_FRESH_CREDENTIALS_REQUIRED:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectFreshCredentials", nil);
            return RDPDisconnectDispositionNotifyNoReconnect;

        case ERRINFO_LICENSE_INTERNAL:
        case ERRINFO_LICENSE_NO_LICENSE_SERVER:
        case ERRINFO_LICENSE_NO_LICENSE:
        case ERRINFO_LICENSE_BAD_CLIENT_MSG:
        case ERRINFO_LICENSE_HWID_DOESNT_MATCH_LICENSE:
        case ERRINFO_LICENSE_BAD_CLIENT_LICENSE:
        case ERRINFO_LICENSE_CANT_FINISH_PROTOCOL:
        case ERRINFO_LICENSE_CLIENT_ENDED_PROTOCOL:
        case ERRINFO_LICENSE_BAD_CLIENT_ENCRYPTION:
        case ERRINFO_LICENSE_CANT_UPGRADE_LICENSE:
        case ERRINFO_LICENSE_NO_REMOTE_CONNECTIONS:
            if (outReason)
                *outReason = NSLocalizedString(@"RDPDisconnectLicensingError", nil);
            return RDPDisconnectDispositionNotifyNoReconnect;

        default:
            break;
    }

    if ((effectiveErrInfo == ERRINFO_SUCCESS || effectiveErrInfo == ERRINFO_NONE) &&
        lastError == FREERDP_ERROR_SUCCESS &&
        !eventLoopFailed &&
        shallDisconnect)
    {
        return RDPDisconnectDispositionCleanClose;
    }

    if (outReason)
    {
        if (lastError != FREERDP_ERROR_SUCCESS && lastError != FREERDP_ERROR_NONE)
        {
            const char *errStr = freerdp_get_last_error_string(lastError);
            if (errStr && errStr[0] != '\0')
                *outReason = [NSString stringWithUTF8String:errStr];
        }
        if (!*outReason)
            *outReason = NSLocalizedString(@"Connection closed", nil);
    }
    return RDPDisconnectDispositionReconnectable;
}

- (ProtectedSecret *)_effectivePasswordSecretForUser:(NSString *)userStr cleanUser:(NSString *)cleanUser
{
    ProtectedSecret *pwdSecret = _passwordSecret ? _passwordSecret : [server_ passwordSecret];
    if (_passwordSecret == nil && (!pwdSecret || [pwdSecret isEmpty]) && [server_ host])
    {
        ServerDataManager *sdm = [ServerDataManager sharedInstance];
        for (NSString *name in [sdm sortedServerNames])
        {
            id<IServerData> s = [sdm getServerWithName:name];
            if ([s remoteProtocol] == RemoteProtocolRDP && [[s host] isEqualToString:[server_ host]])
            {
                BOOL userMatches = (!userStr || [userStr length] == 0) ||
                                   (cleanUser && [cleanUser length] > 0 && [[s username] isEqualToString:cleanUser]) ||
                                   [[s username] isEqualToString:userStr];
                if (userMatches)
                {
                    ProtectedSecret *candidate = [s passwordSecret];
                    if (candidate && ![candidate isEmpty])
                    {
                        pwdSecret = candidate;
                        break;
                    }
                }
            }
        }
    }
    return pwdSecret;
}

- (void)threadMain:(id)arg
{
    @autoreleasepool {
        freerdp *inst = (freerdp *)freerdpInstance;
        rdpContext *ctx = (rdpContext *)freerdpContext;

        NSString *userStr = username ? username : [server_ username];
        ProtectedSecret *pwdSecret = [self _effectivePasswordSecretForUser:userStr cleanUser:nil];
        if (pwdSecret && ![pwdSecret isEmpty])
        {
            [pwdSecret withUTF8Bytes:^(const char *utf8Pass, size_t length) {
                (void)length;
                freerdp_settings_set_string(ctx->settings, FreeRDP_Password, utf8Pass);
                freerdp_settings_set_bool(ctx->settings, FreeRDP_AutoLogonEnabled, TRUE);
            }];
        }

        NSLog(@"[RDPConnection] Worker thread: starting freerdp_connect to %@:%u...",
              [server_ host], [server_ port] > 0 ? [server_ port] : 3389);
        BOOL ok = freerdp_connect(inst);
        // Immediately scrub plaintext password from FreeRDP settings & connection ivar
        freerdp_settings_set_string(ctx->settings, FreeRDP_Password, NULL);
        [_passwordSecret clear];
        _passwordSecret = nil;
        NSLog(@"[RDPConnection] freerdp_connect returned: %s", ok ? "TRUE" : "FALSE");
        if (!ok)
        {
            UINT32 err = freerdp_get_last_error(ctx);
            const char *errStr = freerdp_get_last_error_string(err);
            const char *errName = freerdp_get_last_error_name(err);
            NSLog(@"[RDPConnection] Connect failed: error 0x%08X [%s] (%s)",
                  err, errName ? errName : "unknown", errStr ? errStr : "unknown");
            if (shouldStop || authCancelled)
            {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self->session)
                        [self->session rdpAuthenticationCancelled];
                });
                return;
            }
            BOOL isProtocolMismatch = NO;
            NSString *reason = [self _userFriendlyErrorMessageForCode:err fallback:errStr isProtocolMismatch:&isProtocolMismatch];
            if ([self _isRetryableAuthError:err])
            {
                NSString *attemptedUser = [self->username copy];
                if (!attemptedUser || [attemptedUser length] == 0)
                    attemptedUser = [[self->server_ username] copy];
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (self->session)
                        [self->session rdpAuthenticationFailed:reason lastUsername:attemptedUser];
                });
                return;
            }
            if (isProtocolMismatch)
            {
                [self performSelectorOnMainThread:@selector(notifyProtocolMismatch:) withObject:reason waitUntilDone:NO];
                return;
            }
            [self performSelectorOnMainThread:@selector(notifyDisconnected:) withObject:reason waitUntilDone:NO];
            return;
        }

        isConnected = YES;
        [self syncKeyboardLockState];

        BOOL eventLoopFailed = NO;
        FreeRDP_MultitransportTunnelState lastUdpState = FREERDP_MULTITRANSPORT_TUNNEL_NONE;
        HANDLE handles[64];
        while (!shouldStop && !freerdp_shall_disconnect_context(ctx))
        {
            DWORD count = freerdp_get_event_handles(ctx, handles, 60);
            if (count == 0)
            {
                eventLoopFailed = YES;
                break;
            }
            handles[count++] = stopEvent;
            if (wakeEvent)
            {
                handles[count++] = wakeEvent;
            }

            BOOL lowPowerNow = __atomic_load_n(&self->_lowPowerMode, __ATOMIC_ACQUIRE);
            BOOL pausedNow = __atomic_load_n(&self->_displayPaused, __ATOMIC_ACQUIRE);
            BOOL manualNow = __atomic_load_n(&self->_hasManualFrameBufferUpdates, __ATOMIC_ACQUIRE);
            BOOL manualRefreshNow = __atomic_load_n(&self->_manualRefreshPending, __ATOMIC_ACQUIRE);
            BOOL protocolPausedNow = lowPowerNow && pausedNow;
            BOOL protocolManualNow = lowPowerNow && manualNow;
            uint32_t idleTimeoutMs = (lowPowerNow || pausedNow || manualNow) ? 1000u : 250u;
            double ackInterval = [self _effectiveProtocolFrameInterval];
            CFAbsoluteTime lastAckTime = 0.0;
            BOOL hasQueuedAcks = NO;
            [self->frameAckLock lock];
            lastAckTime = self->_lastFrameAckTime;
            hasQueuedAcks = (self->_frameAckQueue.count > 0u);
            [self->frameAckLock unlock];
            BOOL canFlushQueued = hasQueuedAcks && (!protocolPausedNow && (!protocolManualNow || manualRefreshNow));
            DWORD timeoutMs = RDPFrameAckNextWaitMs(lastAckTime,
                                                    CFAbsoluteTimeGetCurrent(),
                                                    ackInterval,
                                                    canFlushQueued ? true : false,
                                                    idleTimeoutMs);
            DWORD waitRes = WaitForMultipleObjects(count, handles, FALSE, timeoutMs);
            if (waitRes == WAIT_FAILED)
            {
                eventLoopFailed = YES;
                break;
            }

            if (shouldStop)
                break;

            [inputLock lock];
            [self _syncSuppressOutputLocked:ctx];
            BOOL checkOk = freerdp_check_event_handles(ctx);
            if (checkOk)
            {
                [self _flushPendingFrameAcksLocked:ctx forceAll:NO];
                [self _syncSuppressOutputLocked:ctx];
            }
            [inputLock unlock];

            if (!checkOk)
            {
                UINT32 err = freerdp_get_last_error(ctx);
                NSLog(@"[RDPConnection] freerdp_check_event_handles failed (last error 0x%08X: %s), exiting loop",
                      err, freerdp_get_last_error_string(err));
                eventLoopFailed = YES;
                break;
            }

            if (freerdp_settings_get_bool(ctx->settings, FreeRDP_SupportMultitransportUdp))
            {
                FreeRDP_MultitransportTunnelState udpState =
                    freerdp_multitransport_get_tunnel_state(ctx, TUNNELTYPE_UDPFECR);
                if (udpState != lastUdpState)
                {
                    const char *stateName = "NONE";
                    if (udpState == FREERDP_MULTITRANSPORT_TUNNEL_PENDING)
                        stateName = "PENDING";
                    else if (udpState == FREERDP_MULTITRANSPORT_TUNNEL_READY)
                        stateName = "READY";
                    NSLog(@"[RDPConnection] UDP multitransport (UDPFECR) tunnel state: %s", stateName);
                    lastUdpState = udpState;
                }
            }
        }

        BOOL localStop = shouldStop;
        BOOL shallDisconnect = freerdp_shall_disconnect_context(ctx);
        UINT32 errInfo = freerdp_error_info(inst);
        UINT32 lastErr = freerdp_get_last_error(ctx);
        const char *lastErrName = freerdp_get_last_error_name(lastErr);
        NSLog(@"[RDPConnection] Worker thread: loop exited (localStop=%d shallDisconnect=%d eventLoopFailed=%d errInfo=0x%08X lastErr=0x%08X [%s]), disconnecting...",
              localStop, shallDisconnect, eventLoopFailed, errInfo, lastErr,
              lastErrName ? lastErrName : "none");
        freerdp_disconnect(inst);
        isConnected = NO;

        if (localStop)
            return;

        NSString *disconnectReason = nil;
        RDPDisconnectDisposition disposition =
            [RDPConnection disconnectDispositionForErrorInfo:errInfo
                                                   lastError:lastErr
                                             eventLoopFailed:eventLoopFailed
                                             shallDisconnect:shallDisconnect
                                                      reason:&disconnectReason];
        switch (disposition)
        {
            case RDPDisconnectDispositionCleanClose:
                [self performSelectorOnMainThread:@selector(notifyDisconnectedCleanly)
                                       withObject:nil
                                    waitUntilDone:NO];
                break;
            case RDPDisconnectDispositionNotifyManualReconnect:
                [self performSelectorOnMainThread:@selector(notifyDisconnectedWithoutAutoReconnect:)
                                       withObject:disconnectReason
                                    waitUntilDone:NO];
                break;
            case RDPDisconnectDispositionNotifyNoReconnect:
                [self performSelectorOnMainThread:@selector(notifyDisconnectedWithoutReconnect:)
                                       withObject:disconnectReason
                                    waitUntilDone:NO];
                break;
            case RDPDisconnectDispositionReconnectable:
                [self performSelectorOnMainThread:@selector(notifyDisconnected:)
                                       withObject:disconnectReason
                                    waitUntilDone:NO];
                break;
        }
    }
}

#pragma mark - Callbacks & Handlers

- (double)_effectiveProtocolFrameInterval
{
    BOOL lowPower = __atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE);
    if (!lowPower)
        return 0.0;

    uint32_t configuredUs = __atomic_load_n(&_frameBufferUpdateUs, __ATOMIC_ACQUIRE);
    double configured = (double)configuredUs / 1000000.0;
    CFAbsoluteTime boostUntil = _inputBoostUntil;
    double boostInterval = [[PrefController sharedController] lowPowerBoostFrameInterval];
    return PowerEffectiveFrameInterval(configured,
                                       true,
                                       CFAbsoluteTimeGetCurrent(),
                                       boostUntil,
                                       boostInterval);
}

- (void)_signalWorkerWake
{
    if (wakeEvent)
    {
        SetEvent(wakeEvent);
    }
}

- (void)_recordInputFailureLocked:(rdpContext *)ctx action:(const char *)action
{
    int64_t nowMs = rdp_diag_now_ms();
    if (rdp_diag_should_log(&_lastInputFailLogMs, nowMs, 2000))
    {
        uint32_t err = ctx ? freerdp_get_last_error(ctx) : 0;
        const char *errName = err ? freerdp_get_last_error_name(err) : "none";
        NSLog(@"[RDPConnection] Input send failed: action=%s lastErr=0x%08X [%s] connected=%d shouldStop=%d",
              action ? action : "unknown", err, errName ? errName : "none",
              isConnected, shouldStop);
    }
}

- (void)_noteChannelConnected:(const char *)name
{
    NSLog(@"[RDPConnection] Channel connected: %s", name ? name : "(null)");
}

- (void)_noteChannelDisconnected:(const char *)name
{
    NSLog(@"[RDPConnection] Channel disconnected: %s", name ? name : "(null)");
}

- (void)_recoverPausedDisplayIfNeeded
{
    if (!__atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE))
        return;

    int64_t nowMs = rdp_diag_now_ms();
    if (!rdp_diag_should_log(&_lastPausedRecoverCheckMs, nowMs, 500))
        return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->shouldStop || !self->session)
            return;
        if (__atomic_load_n(&self->_displayPaused, __ATOMIC_ACQUIRE))
        {
            NSLog(@"[RDPConnection] Activity while _displayPaused=YES; requesting session refreshPowerPolicy");
            [self->session refreshPowerPolicy];
        }
    });
}

- (void)_sendSingleFrameAckLocked:(const RDPPendingFrameAck *)item context:(rdpContext *)ctx
{
    if (!item || !ctx)
        return;

    BOOL ackOk = TRUE;
    UINT gfxStatus = CHANNEL_RC_OK;
    if (item->isSurfaceMarker)
    {
        rdpChickenContext *c = (rdpChickenContext *)ctx;
        if (c && c->original_SurfaceFrameAcknowledge)
        {
            ackOk = c->original_SurfaceFrameAcknowledge(ctx, item->frameId);
        }
    }
    else
    {
        RdpgfxClientContext *gfx = (RdpgfxClientContext *)gfxContext;
        if (gfx && gfx->FrameAcknowledge)
        {
            RDPGFX_FRAME_ACKNOWLEDGE_PDU ack;
            ZeroMemory(&ack, sizeof(ack));
            ack.queueDepth = QUEUE_DEPTH_UNAVAILABLE;
            ack.frameId = item->frameId;
            ack.totalFramesDecoded = item->totalFramesDecoded;
            gfxStatus = gfx->FrameAcknowledge(gfx, &ack);
            ackOk = (gfxStatus == CHANNEL_RC_OK);
        }
    }
    if (!ackOk)
    {
        int64_t nowMs = rdp_diag_now_ms();
        if (rdp_diag_should_log(&_lastAckFailLogMs, nowMs, 5000))
        {
            NSLog(@"[RDPConnection] FrameAck send failed: surfaceMarker=%d frameId=%u totalDecoded=%u status=0x%08X",
                  item->isSurfaceMarker ? 1 : 0, item->frameId, item->totalFramesDecoded, gfxStatus);
        }
    }
    _lastFrameAckTime = CFAbsoluteTimeGetCurrent();
}

- (void)_flushPendingFrameAcksLocked:(rdpContext *)ctx forceAll:(BOOL)forceAll
{
    if (!ctx)
        return;

    BOOL lowPower = __atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE);
    BOOL paused = lowPower && __atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE);
    BOOL manual = lowPower && __atomic_load_n(&_hasManualFrameBufferUpdates, __ATOMIC_ACQUIRE);
    BOOL manualRefresh = __atomic_load_n(&_manualRefreshPending, __ATOMIC_ACQUIRE);
    double interval = [self _effectiveProtocolFrameInterval];

    [frameAckLock lock];
    if (_frameAckQueue.count > 0u)
    {
        if (forceAll || (!paused && !manual && interval <= 0.0) || manualRefresh)
        {
            RDPPendingFrameAck item;
            while (RDPFrameAckQueuePop(&_frameAckQueue, &item))
            {
                [self _sendSingleFrameAckLocked:&item context:ctx];
            }
        }
        else if (!paused && !manual)
        {
            CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
            if (_lastFrameAckTime <= 0.0 || (now - _lastFrameAckTime) >= (interval - 0.002))
            {
                RDPPendingFrameAck item;
                if (RDPFrameAckQueuePop(&_frameAckQueue, &item))
                {
                    [self _sendSingleFrameAckLocked:&item context:ctx];
                }
            }
        }
    }
    [frameAckLock unlock];
}

- (void)_syncSuppressOutputLocked:(rdpContext *)ctx
{
    if (!ctx || !ctx->gdi || !isConnected)
        return;

    BOOL lowPower = __atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE);
    BOOL paused = __atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE);
    BOOL manual = __atomic_load_n(&_hasManualFrameBufferUpdates, __ATOMIC_ACQUIRE);
    BOOL manualRefresh = __atomic_load_n(&_manualRefreshPending, __ATOMIC_ACQUIRE);
    BOOL shouldSuppress = lowPower && (paused || (manual && !manualRefresh));

    if (shouldSuppress != _sentSuppressOutput)
    {
        if (gdi_send_suppress_output(ctx->gdi, shouldSuppress ? TRUE : FALSE))
        {
            _sentSuppressOutput = shouldSuppress;
            if (!shouldSuppress)
            {
                [self _flushPendingFrameAcksLocked:ctx forceAll:YES];
            }
        }
    }
}

- (void)attachGraphicsPipelinePacing:(RdpgfxClientContext *)gfx
{
    if (!gfx || !freerdpContext)
        return;

    rdpChickenContext *c = (rdpChickenContext *)freerdpContext;
    [frameAckLock lock];
    c->original_GfxEndFrame = gfx->EndFrame;
    gfx->OnOpen = rdp_gfx_OnOpen;
    gfx->EndFrame = rdp_gfx_EndFrame;
    gfxContext = gfx;
    _gfxTotalFramesDecoded = 0;
    _lastFrameAckTime = 0.0;
    RDPFrameAckQueueReset(&_frameAckQueue);
    [frameAckLock unlock];
}

- (void)detachGraphicsPipelinePacing
{
    [frameAckLock lock];
    gfxContext = NULL;
    _gfxTotalFramesDecoded = 0;
    RDPFrameAckQueueReset(&_frameAckQueue);
    [frameAckLock unlock];
}

- (UINT)handleGfxEndFrame:(const RDPGFX_END_FRAME_PDU *)endFrame gfx:(RdpgfxClientContext *)gfx
{
    rdpChickenContext *c = (rdpChickenContext *)freerdpContext;
    UINT status = CHANNEL_RC_OK;
    if (c && c->original_GfxEndFrame)
    {
        status = c->original_GfxEndFrame(gfx, endFrame);
        if (status != CHANNEL_RC_OK)
        {
            NSLog(@"[RDPConnection] original_GfxEndFrame failed: frameId=%u status=0x%08X",
                  endFrame->frameId, status);
            return status;
        }
    }

    BOOL lowPower = __atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE);
    BOOL paused = lowPower && __atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE);
    BOOL manual = lowPower && __atomic_load_n(&_hasManualFrameBufferUpdates, __ATOMIC_ACQUIRE);
    BOOL manualRefresh = __atomic_load_n(&_manualRefreshPending, __ATOMIC_ACQUIRE);
    double interval = [self _effectiveProtocolFrameInterval];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL didQueue = NO;

    [frameAckLock lock];
    _gfxTotalFramesDecoded++;

    BOOL sendNow = NO;
    if (manualRefresh || (!paused && !manual && interval <= 0.0))
    {
        sendNow = YES;
    }
    else if (!paused && !manual && _frameAckQueue.count == 0u &&
             (_lastFrameAckTime <= 0.0 || (now - _lastFrameAckTime) >= (interval - 0.002)))
    {
        sendNow = YES;
    }

    if (sendNow)
    {
        RDPPendingFrameAck queued;
        while (RDPFrameAckQueuePop(&_frameAckQueue, &queued))
        {
            [self _sendSingleFrameAckLocked:&queued context:(rdpContext *)freerdpContext];
        }
        RDPPendingFrameAck item = { endFrame->frameId, _gfxTotalFramesDecoded, false };
        [self _sendSingleFrameAckLocked:&item context:(rdpContext *)freerdpContext];
    }
    else
    {
        RDPFrameAckQueuePush(&_frameAckQueue, endFrame->frameId, _gfxTotalFramesDecoded, false);
        didQueue = YES;
    }
    [frameAckLock unlock];

    if (didQueue)
    {
        [self _signalWorkerWake];
    }

    return CHANNEL_RC_OK;
}

- (BOOL)handleSurfaceFrameAcknowledge:(UINT32)frameId context:(rdpContext *)ctx
{
    BOOL lowPower = __atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE);
    BOOL paused = lowPower && __atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE);
    BOOL manual = lowPower && __atomic_load_n(&_hasManualFrameBufferUpdates, __ATOMIC_ACQUIRE);
    BOOL manualRefresh = __atomic_load_n(&_manualRefreshPending, __ATOMIC_ACQUIRE);
    double interval = [self _effectiveProtocolFrameInterval];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL didQueue = NO;

    [frameAckLock lock];
    BOOL sendNow = NO;
    if (manualRefresh || (!paused && !manual && interval <= 0.0))
    {
        sendNow = YES;
    }
    else if (!paused && !manual && _frameAckQueue.count == 0u &&
             (_lastFrameAckTime <= 0.0 || (now - _lastFrameAckTime) >= (interval - 0.002)))
    {
        sendNow = YES;
    }

    if (sendNow)
    {
        RDPPendingFrameAck queued;
        while (RDPFrameAckQueuePop(&_frameAckQueue, &queued))
        {
            [self _sendSingleFrameAckLocked:&queued context:ctx];
        }
        RDPPendingFrameAck item = { frameId, 0u, true };
        [self _sendSingleFrameAckLocked:&item context:ctx];
    }
    else
    {
        RDPFrameAckQueuePush(&_frameAckQueue, frameId, 0u, true);
        didQueue = YES;
    }
    [frameAckLock unlock];

    if (didQueue)
    {
        [self _signalWorkerWake];
    }

    return TRUE;
}

- (void)notePaintCompletedOnWorkerThread
{
    if (__atomic_load_n(&_manualRefreshPending, __ATOMIC_ACQUIRE))
    {
        __atomic_store_n(&_manualRefreshPending, NO, __ATOMIC_RELEASE);
        [self _signalWorkerWake];
    }
}

- (void)_flushPendingDirtyRectsOnMainQueue
{
    NSRect rects[8];
    NSUInteger count = 0;

    [dirtyLock lock];
    if (_displayPaused)
    {
        if (_pendingDirtyRectCount > 0)
        {
            _needsFullRefreshOnResume = YES;
            _pendingDirtyRectCount = 0;
        }
        _dirtyFlushScheduled = NO;
        [dirtyLock unlock];
        return;
    }
    count = _pendingDirtyRectCount;
    for (NSUInteger i = 0; i < count; i++)
    {
        rects[i] = _pendingDirtyRects[i];
    }
    _pendingDirtyRectCount = 0;
    _dirtyFlushScheduled = NO;
    [dirtyLock unlock];

    if (count == 0)
    {
        return;
    }

    for (NSUInteger i = 0; i < count; i++)
    {
        NSRect rect = rects[i];
        if (self->session && [self->session isInMultiMonitorFullScreen])
        {
            [self->session invalidateDirtyRect:rect];
        }
        else if (self->rfbView)
        {
            CGFloat fbScale = [self->rfbView displayScale];
            if (fbScale <= 0.0) fbScale = 1.0;
            NSRect bounds = [self->rfbView bounds];
            NSRect viewRect = NSMakeRect(rect.origin.x / fbScale,
                                         bounds.size.height - NSMaxY(rect) / fbScale,
                                         rect.size.width / fbScale,
                                         rect.size.height / fbScale);
            [self->rfbView setNeedsDisplayInRect:viewRect];
        }
    }

    // Adaptive check: if server desktop size does not match target size
    // (e.g. login screen transition completed and GDM had ignored previous resize)
    if (self->dispReady && self->isConnected && self->session && ![self viewOnly])
    {
        if ([self->session isInMultiMonitorFullScreen])
        {
            NSSize boundingBox = [self->session multiMonitorBoundingBoxSize];
            UINT32 targetW = ((UINT32)boundingBox.width) & ~1;
            UINT32 targetH = (UINT32)boundingBox.height;
            if (targetW >= 200 && targetH >= 200 &&
                (targetW != (UINT32)self->currentDesktopSize.width || targetH != (UINT32)self->currentDesktopSize.height))
            {
                NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
                if (now - self->lastDesktopSizeSentTime >= 2.0 && !self->hasPendingDesktopSize)
                {
                    NSLog(@"[RDPConnection] Multi-monitor desktop size (%ux%u) != bounding box (%ux%u); retrying SendMonitorLayout...",
                          (UINT32)self->currentDesktopSize.width, (UINT32)self->currentDesktopSize.height, targetW, targetH);
                    [self writeSetDesktopSize:boundingBox];
                }
            }
        }
        else
        {
            NSWindow *win = [self->session window];
            if (win && ![win inLiveResize])
            {
                NSSize winSize = [[win contentView] frame].size;
                CGFloat scale = [self currentRetinaScale];
                UINT32 winW = ((UINT32)(winSize.width * scale)) & ~1;
                UINT32 winH = (UINT32)(winSize.height * scale);
                if (winW > 8192) winW = 8192;
                if (winH > 8192) winH = 8192;
                if (winW >= 200 && winH >= 200 &&
                    (winW != (UINT32)self->currentDesktopSize.width || winH != (UINT32)self->currentDesktopSize.height))
                {
                    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
                    if (now - self->lastDesktopSizeSentTime >= 2.0 && !self->hasPendingDesktopSize)
                    {
                        NSLog(@"[RDPConnection] Desktop size (%ux%u) != window size (%ux%u); retrying SendMonitorLayout...",
                              (UINT32)self->currentDesktopSize.width, (UINT32)self->currentDesktopSize.height, winW, winH);
                        [self writeSetDesktopSize:winSize];
                    }
                }
            }
        }
    }
}

- (void)_appendPendingDirtyRectLocked:(NSRect)rect
{
    if (rect.size.width <= 0 || rect.size.height <= 0)
    {
        return;
    }
    for (NSUInteger i = 0; i < _pendingDirtyRectCount; i++)
    {
        if (NSContainsRect(_pendingDirtyRects[i], rect))
        {
            return;
        }
        if (NSIntersectsRect(_pendingDirtyRects[i], rect))
        {
            _pendingDirtyRects[i] = NSUnionRect(_pendingDirtyRects[i], rect);
            return;
        }
    }
    if (_pendingDirtyRectCount < 8)
    {
        _pendingDirtyRects[_pendingDirtyRectCount++] = rect;
        return;
    }
    NSUInteger bestIdx = 0;
    CGFloat bestAddedArea = CGFLOAT_MAX;
    for (NSUInteger i = 0; i < 8; i++)
    {
        NSRect merged = NSUnionRect(_pendingDirtyRects[i], rect);
        CGFloat oldArea = _pendingDirtyRects[i].size.width * _pendingDirtyRects[i].size.height;
        CGFloat addedArea = (merged.size.width * merged.size.height) - oldArea;
        if (addedArea < bestAddedArea)
        {
            bestAddedArea = addedArea;
            bestIdx = i;
        }
    }
    _pendingDirtyRects[bestIdx] = NSUnionRect(_pendingDirtyRects[bestIdx], rect);
}

- (void)notifyDirtyRect:(NSRect)rect
{
    BOOL shouldDispatch = NO;
    [dirtyLock lock];
    if (_displayPaused)
    {
        _needsFullRefreshOnResume = YES;
        [dirtyLock unlock];
        return;
    }
    [self _appendPendingDirtyRectLocked:rect];
    if (!_dirtyFlushScheduled)
    {
        _dirtyFlushScheduled = YES;
        shouldDispatch = YES;
    }
    [dirtyLock unlock];

    if (shouldDispatch)
    {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self _flushPendingDirtyRectsOnMainQueue];
        });
    }
}

- (void)clearFrameBuffer
{
    [frameBuffer setBuffer:NULL stride:0];
}

- (void)updateFrameBufferSize:(NSSize)aSize buffer:(uint8_t *)aBuffer stride:(size_t)aStride
{
    [frameBuffer setSize:aSize buffer:aBuffer stride:aStride];
}

- (void)notifyDesktopResize:(NSSize)newSize
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->shouldStop || ![self->frameBuffer pixelBuffer])
            return;
        self->currentDesktopSize = newSize;
        self->hasPendingDesktopSize = NO;
        self->lastDesktopSizeSent = newSize;
        BOOL isMultimon = self->session && [self->session isInMultiMonitorFullScreen];
        CGFloat scale = isMultimon ? 1.0 : [self currentRetinaScale];
        [self->frameBuffer setDisplayScale:scale];
        if (self->rfbView && !isMultimon)
        {
            [self->rfbView setDisplayScale:scale];
        }
        if (self->session)
        {
            [self->session resize:newSize];
        }
        if (self->rfbView)
        {
            [self->rfbView setNeedsDisplay:YES];
        }
    });
}

- (void)notifyConnected
{
    NSLog(@"[RDPConnection] notifyConnected called (dispatching to main queue)");
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->shouldStop || ![self->frameBuffer pixelBuffer])
        {
            NSLog(@"[RDPConnection] notifyConnected: already disconnected, skipping UI setup");
            return;
        }
        NSLog(@"[RDPConnection] notifyConnected executing on main queue");
        NSSize fbSize = [self->frameBuffer size];
        self->currentDesktopSize = fbSize;
        NSLog(@"[RDPConnection] Desktop size: %.0fx%.0f, stride=%zu, buffer=%p",
              fbSize.width, fbSize.height,
              [self->frameBuffer pixelBufferStride], [self->frameBuffer pixelBuffer]);
        if (self->rfbView)
        {
            [self->rfbView setFrameBuffer:self->frameBuffer];
            [self->rfbView setDelegate:(id<RemoteConnection>)self];
            [self->rfbView setServerCursorTo:[NSCursor arrowCursor]];
        }
        if (self->session)
        {
            [self->session setSize:self->currentDesktopSize];
            NSString *name = [self->server_ name];
            if (!name || [name length] == 0) name = [self->server_ host];
            [self->session setDisplayName:name];
            [self->session setupWindow];
        }
        if (self->rfbView)
        {
            [self->rfbView setNeedsDisplay:YES];
        }
        self->isConnected = YES;

        [self checkAndRequestDesktopResizeIfNeeded];
    });
}

- (void)notifyDisconnected:(NSString *)reason
{
    NSLog(@"[RDPConnection] notifyDisconnected: %@", reason);
    if (session)
    {
        [session terminateConnection:reason ? reason : NSLocalizedString(@"Connection closed", nil)];
    }
}

- (void)notifyDisconnectedCleanly
{
    NSLog(@"[RDPConnection] notifyDisconnectedCleanly: closing session without reconnect");
    if (session)
    {
        [session endSession];
    }
}

- (void)notifyDisconnectedWithoutAutoReconnect:(NSString *)reason
{
    NSLog(@"[RDPConnection] notifyDisconnectedWithoutAutoReconnect: %@", reason);
    if (session)
    {
        [session terminateConnectionWithoutAutoReconnect:reason ? reason : NSLocalizedString(@"Connection closed", nil)];
    }
}

- (void)notifyDisconnectedWithoutReconnect:(NSString *)reason
{
    NSLog(@"[RDPConnection] notifyDisconnectedWithoutReconnect: %@", reason);
    if (session)
    {
        [session terminateConnectionWithoutReconnect:reason ? reason : NSLocalizedString(@"Connection closed", nil)];
    }
}

- (void)notifyProtocolMismatch:(NSString *)reason
{
    NSLog(@"[RDPConnection] notifyProtocolMismatch: %@", reason);
    if (session)
    {
        [session terminateConnectionWithoutReconnect:reason ? reason : @"Connection closed"];
    }
}

- (void)notifyServerCursor:(NSCursor *)cursor
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->rfbView)
        {
            [self->rfbView setServerCursorTo:cursor];
        }
        if (self->session)
        {
            [self->session updateCursorOnCompanionViews:cursor];
        }
    });
}

- (int)verifyX509CertificateData:(const BYTE *)data
                          length:(size_t)length
                            host:(const char *)host
                            port:(UINT16)port
                           flags:(DWORD)flags
{
    if (!data || length == 0)
        return -1;

    NSString *canonicalHost = [server_ host];
    if (!canonicalHost || [canonicalHost length] == 0)
        canonicalHost = host ? [NSString stringWithUTF8String:host] : @"unknown";

    NSData *pemData = [NSData dataWithBytes:data length:length];
    SecExternalFormat format = kSecFormatPEMSequence;
    SecExternalItemType itemType = kSecItemTypeCertificate;
    CFArrayRef items = NULL;

    OSStatus importStatus = SecItemImport((__bridge CFDataRef)pemData,
                                          NULL,
                                          &format,
                                          &itemType,
                                          0,
                                          NULL,
                                          NULL,
                                          &items);
    if (importStatus != errSecSuccess || !items || CFArrayGetCount(items) == 0)
    {
        if (items)
        {
            CFRelease(items);
            items = NULL;
        }
        format = kSecFormatX509Cert;
        importStatus = SecItemImport((__bridge CFDataRef)pemData,
                                     NULL,
                                     &format,
                                     &itemType,
                                     0,
                                     NULL,
                                     NULL,
                                     &items);
    }

    if (importStatus != errSecSuccess || !items || CFArrayGetCount(items) == 0)
    {
        NSLog(@"[RDPConnection] VerifyX509Certificate: failed to parse certificate (status=%d)", (int)importStatus);
        if (items)
            CFRelease(items);
        return -1;
    }

    SecPolicyRef policy = SecPolicyCreateSSL(true, (__bridge CFStringRef)canonicalHost);
    SecTrustRef trust = NULL;
    OSStatus trustStatus = SecTrustCreateWithCertificates(items, policy, &trust);
    if (trustStatus != errSecSuccess || !trust)
    {
        NSLog(@"[RDPConnection] VerifyX509Certificate: SecTrustCreateWithCertificates failed (status=%d)", (int)trustStatus);
        if (trust)
            CFRelease(trust);
        if (policy)
            CFRelease(policy);
        CFRelease(items);
        return -1;
    }

    CFErrorRef evalError = NULL;
    BOOL trusted = SecTrustEvaluateWithError(trust, &evalError);
    if (evalError)
        CFRelease(evalError);

    if (trusted)
    {
        NSLog(@"[RDPConnection] VerifyX509Certificate: trusted by macOS trust store for %@", canonicalHost);
        CFRelease(trust);
        CFRelease(policy);
        CFRelease(items);
        return 1;
    }

    __block NSInteger panelResult = NSModalResponseCancel;
    void (^showPanel)(void) = ^{
        SFCertificateTrustPanel *panel = [SFCertificateTrustPanel sharedCertificateTrustPanel];
        [panel setPolicies:(__bridge id)policy];
        [panel setDefaultButtonTitle:NSLocalizedString(@"Continue", nil)];
        [panel setAlternateButtonTitle:NSLocalizedString(@"Cancel", nil)];
        [panel setShowsHelp:NO];
        [panel setInformativeText:@""];

        NSString *message = [NSString stringWithFormat:
            NSLocalizedString(@"You are connecting to the RDP host \"%@\". The certificate couldn't be verified back to a root certificate. Your connection may not be secure. Do you want to continue?", nil),
            canonicalHost];
        panelResult = [panel runModalForTrust:trust message:message];
    };

    if ([NSThread isMainThread])
        showPanel();
    else
        dispatch_sync(dispatch_get_main_queue(), showPanel);

    CFRelease(trust);
    CFRelease(policy);
    CFRelease(items);

    int rc = (panelResult == NSModalResponseOK) ? 1 : -1;
    NSLog(@"[RDPConnection] VerifyX509Certificate: host=%@ panelResult=%ld rc=%d",
          canonicalHost, (long)panelResult, rc);
    return rc;
}

- (BOOL)handleAuthenticateUser:(char **)outUser password:(char **)outPwd domain:(char **)outDom reason:(rdp_auth_reason)reason
{
    if (shouldStop)
        return FALSE;

    NSString *userStr = username ? username : [server_ username];
    NSString *domainStr = nil;
    NSString *cleanUser = nil;
    if (userStr && [userStr length] > 0)
    {
        [ServerBase parseUsername:userStr domain:&domainStr username:&cleanUser];
    }

    ProtectedSecret *pwdSecret = [self _effectivePasswordSecretForUser:userStr cleanUser:cleanUser];

    if (!cleanUser || [cleanUser length] == 0 || !pwdSecret || [pwdSecret isEmpty])
    {
        __block BOOL accepted = NO;
        __block NSString *enteredUser = nil;
        __block ProtectedSecret *enteredPwdSecret = nil;
        __block BOOL remember = NO;

        NSString *displayHost = [server_ host];
        if (!displayHost || [displayHost length] == 0)
            displayHost = [server_ name];
        NSString *promptMsg = [NSString stringWithFormat:
            NSLocalizedString(@"Enter username and password for %@.", nil),
            displayHost ? displayHost : @""];

        void (^promptBlock)(void) = ^{
            Session *strongSession = self->session;
            if (!strongSession)
                return;
            accepted = [strongSession promptForRDPCredentialsWithTitle:NSLocalizedString(@"AuthenticationRequired", nil)
                                                               message:promptMsg
                                                       defaultUsername:userStr
                                                           outUsername:&enteredUser
                                                     outPasswordSecret:&enteredPwdSecret
                                                           outRemember:&remember];
            if (accepted)
            {
                [strongSession applyRDPCredentialsUsername:enteredUser
                                            passwordSecret:enteredPwdSecret
                                                  remember:remember];
            }
        };

        if ([NSThread isMainThread])
            promptBlock();
        else
            dispatch_sync(dispatch_get_main_queue(), promptBlock);

        if (!accepted)
        {
            [enteredPwdSecret clear];
            authCancelled = YES;
            return FALSE;
        }

        username = [enteredUser copy];
        [_passwordSecret clear];
        _passwordSecret = [enteredPwdSecret copy];
        [enteredPwdSecret clear];
        userStr = username;
        pwdSecret = _passwordSecret;
        domainStr = nil;
        cleanUser = nil;
        if (userStr && [userStr length] > 0)
        {
            [ServerBase parseUsername:userStr domain:&domainStr username:&cleanUser];
        }
    }

    if (outUser && cleanUser && [cleanUser length] > 0)
    {
        if (*outUser) free(*outUser);
        *outUser = strdup([cleanUser UTF8String]);
    }
    if (outDom && domainStr && [domainStr length] > 0)
    {
        if (*outDom) free(*outDom);
        *outDom = strdup([domainStr UTF8String]);
    }
    if (outPwd && pwdSecret && ![pwdSecret isEmpty])
    {
        [pwdSecret withUTF8Bytes:^(const char *utf8Pass, size_t length) {
            (void)length;
            if (*outPwd) free(*outPwd);
            *outPwd = strdup(utf8Pass);
        }];
    }
    NSLog(@"[RDPConnection] AuthenticateEx handled: user=%s domain=%s pwd=%s",
          (outUser && *outUser) ? *outUser : "(null)",
          (outDom && *outDom) ? *outDom : "(null)",
          (outPwd && *outPwd) ? "***" : "(null)");
    return TRUE;
}

- (void)handleChannelConnected:(const char *)name pInterface:(void *)pInterface
{
    if (strcmp(name, DISP_DVC_CHANNEL_NAME) == 0)
    {
        dispContext = pInterface;
        DispClientContext *disp = (DispClientContext *)pInterface;
        rdpChickenContext *c = (rdpChickenContext *)freerdpContext;
        disp->custom = c;
        disp->DisplayControlCaps = rdp_disp_DisplayControlCaps;
    }
    else if (strcmp(name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
    {
        cliprdrContext = pInterface;
        [self setupCliprdr:(CliprdrClientContext *)pInterface];
    }
}

- (void)handleChannelDisconnected:(const char *)name
{
    if (strcmp(name, DISP_DVC_CHANNEL_NAME) == 0)
    {
        dispContext = NULL;
        dispReady = NO;
    }
    else if (strcmp(name, CLIPRDR_SVC_CHANNEL_NAME) == 0)
    {
        cliprdrContext = NULL;
        cliprdrReady = NO;
    }
}

#pragma mark - Clipboard

+ (NSString *)stringFromUnicodeClipboardData:(NSData *)data
{
    return [ClipboardCodec stringFromUnicodeClipboardData:data];
}

+ (NSData *)unicodeClipboardDataFromString:(NSString *)string
{
    return [ClipboardCodec unicodeClipboardDataFromString:string];
}

- (void)setupCliprdr:(CliprdrClientContext *)cliprdr
{
    rdpChickenContext *c = (rdpChickenContext *)freerdpContext;
    cliprdr->custom = c;
    cliprdr->ServerCapabilities = rdp_cliprdr_ServerCapabilities;
    cliprdr->MonitorReady = rdp_cliprdr_MonitorReady;
    cliprdr->ServerFormatList = rdp_cliprdr_ServerFormatList;
    cliprdr->ServerFormatListResponse = rdp_cliprdr_ServerFormatListResponse;
    cliprdr->ServerFormatDataRequest = rdp_cliprdr_ServerFormatDataRequest;
    cliprdr->ServerFormatDataResponse = rdp_cliprdr_ServerFormatDataResponse;
}

- (BOOL)isClipboardRedirectionEnabled
{
    if ([self viewOnly])
        return NO;
    if ([server_ respondsToSelector:@selector(rdpRedirectClipboard)] && ![server_ rdpRedirectClipboard])
        return NO;
    return YES;
}

- (void)handleMonitorReadyPasteboardSync
{
    if (shouldStop || ![self isClipboardRedirectionEnabled])
        return;

    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    ClipboardSnapshot *snapshot = [ClipboardCodec snapshotFromPasteboard:pb];
    lastSyncedPasteboardChangeCount = [pb changeCount];
    hasSyncedPasteboard = YES;

    [clipboardLock lock];
    localClipboardSnapshot = snapshot;
    [clipboardLock unlock];

    [self announceClipboardSnapshotToServer:snapshot];
}

- (BOOL)announceClipboardSnapshotToServer:(ClipboardSnapshot *)snapshot
{
    [inputLock lock];
    if (!cliprdrContext || !cliprdrReady || !isConnected)
    {
        [inputLock unlock];
        return NO;
    }

    CliprdrClientContext *cliprdr = (CliprdrClientContext *)cliprdrContext;
    CLIPRDR_FORMAT formats[8];
    ZeroMemory(formats, sizeof(formats));
    UINT32 numFormats = 0;

    if (snapshot && [snapshot hasText])
    {
        formats[numFormats].formatId = 13; // CF_UNICODETEXT
        formats[numFormats].formatName = NULL;
        numFormats++;
    }
    if (snapshot && [snapshot hasHtml])
    {
        formats[numFormats].formatId = kChickenClipFormatHTMLFormat;
        formats[numFormats].formatName = (char *)"HTML Format";
        numFormats++;

        formats[numFormats].formatId = kChickenClipFormatTextHTML;
        formats[numFormats].formatName = (char *)"text/html";
        numFormats++;
    }
    if (snapshot && [snapshot hasImage] && ![snapshot hasText])
    {
        formats[numFormats].formatId = kChickenClipFormatPNG;
        formats[numFormats].formatName = (char *)"PNG";
        numFormats++;

        formats[numFormats].formatId = kChickenClipFormatImagePNG;
        formats[numFormats].formatName = (char *)"image/png";
        numFormats++;

        formats[numFormats].formatId = kChickenClipFormatImageBMP;
        formats[numFormats].formatName = (char *)"image/bmp";
        numFormats++;

        formats[numFormats].formatId = 17; // CF_DIBV5
        formats[numFormats].formatName = NULL;
        numFormats++;

        formats[numFormats].formatId = 8; // CF_DIB
        formats[numFormats].formatName = NULL;
        numFormats++;
    }

    CLIPRDR_FORMAT_LIST formatList;
    ZeroMemory(&formatList, sizeof(formatList));
    formatList.common.msgFlags = 0;
    formatList.numFormats = numFormats;
    formatList.formats = (numFormats > 0) ? formats : NULL;
    UINT rc = cliprdr->ClientFormatList(cliprdr, &formatList);
    [inputLock unlock];
    return (rc == CHANNEL_RC_OK);
}

- (NSData *)clipboardDataForRequestedFormatId:(uint32_t)formatId
{
    if (![self isClipboardRedirectionEnabled])
        return nil;

    [clipboardLock lock];
    ClipboardSnapshot *snapshot = localClipboardSnapshot;
    [clipboardLock unlock];

    if (!snapshot || [snapshot isEmpty])
        return nil;

    switch (formatId)
    {
        case 13: // CF_UNICODETEXT
            return [snapshot unicodeTextData];
        case kChickenClipFormatHTMLFormat:
            return [snapshot cfHtmlData];
        case kChickenClipFormatTextHTML:
            return [snapshot rawHtmlUtf8Data];
        case kChickenClipFormatPNG:
        case kChickenClipFormatImagePNG:
            return [snapshot pngData];
        case kChickenClipFormatImageBMP:
            return [snapshot bmpFileData];
        case 17: // CF_DIBV5
            return [snapshot dibV5Data];
        case 8: // CF_DIB
            return [snapshot dibData];
        default:
            return nil;
    }
}

- (void)sendNextQueuedFormatRequest:(CliprdrClientContext *)cliprdr
{
    while ([remoteClipboardRequestQueue count] > 0)
    {
        NSNumber *nextId = [remoteClipboardRequestQueue objectAtIndex:0];
        [remoteClipboardRequestQueue removeObjectAtIndex:0];
        uint32_t fmtId = [nextId unsignedIntValue];
        remoteClipboardCurrentFormatId = fmtId;

        CLIPRDR_FORMAT_DATA_REQUEST req;
        ZeroMemory(&req, sizeof(req));
        req.requestedFormatId = fmtId;
        if (cliprdr->ClientFormatDataRequest(cliprdr, &req) == CHANNEL_RC_OK)
            return;
    }

    remoteClipboardCurrentFormatId = 0;
    NSString *text = remoteClipboardPendingText;
    NSString *html = remoteClipboardPendingHtml;
    NSData *png = remoteClipboardPendingPngData;
    remoteClipboardPendingText = nil;
    remoteClipboardPendingHtml = nil;
    remoteClipboardPendingPngData = nil;

    if ((text || html || png) && [self isClipboardRedirectionEnabled])
    {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self->shouldStop)
                return;
            NSPasteboard *pb = [NSPasteboard generalPasteboard];
            self->lastSyncedPasteboardChangeCount = [ClipboardCodec writeText:text html:html pngData:png toPasteboard:pb];
            self->hasSyncedPasteboard = YES;
        });
    }
}

- (void)handleServerFormatList:(const CLIPRDR_FORMAT_LIST *)formatList cliprdr:(CliprdrClientContext *)cliprdr
{
    CLIPRDR_FORMAT_LIST_RESPONSE resp;
    ZeroMemory(&resp, sizeof(resp));
    resp.common.msgFlags = CB_RESPONSE_OK;
    cliprdr->ClientFormatListResponse(cliprdr, &resp);

    if (![self isClipboardRedirectionEnabled] || !formatList || formatList->numFormats == 0 || !formatList->formats)
        return;

    [remoteClipboardRequestQueue removeAllObjects];
    [serverFormatNamesById removeAllObjects];
    remoteClipboardCurrentFormatId = 0;
    remoteClipboardPendingText = nil;
    remoteClipboardPendingHtml = nil;
    remoteClipboardPendingPngData = nil;

    int bestTextPriority = INT_MAX;
    uint32_t bestTextId = 0;
    int bestHtmlPriority = INT_MAX;
    uint32_t bestHtmlId = 0;
    int bestImagePriority = INT_MAX;
    uint32_t bestImageId = 0;

    for (UINT32 i = 0; i < formatList->numFormats; i++)
    {
        uint32_t fmtId = formatList->formats[i].formatId;
        const char *rawName = formatList->formats[i].formatName;
        NSString *name = rawName ? [NSString stringWithUTF8String:rawName] : @"";
        if (!name) name = @"";
        [serverFormatNamesById setObject:name forKey:@(fmtId)];

        int textPrio = INT_MAX;
        if (fmtId == 13) // CF_UNICODETEXT
            textPrio = 1;
        else if ([name caseInsensitiveCompare:@"UTF8_STRING"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"text/plain;charset=utf-8"] == NSOrderedSame)
            textPrio = 2;
        else if ([name caseInsensitiveCompare:@"text/plain"] == NSOrderedSame)
            textPrio = 3;
        else if (fmtId == 1 || fmtId == 7) // CF_TEXT / CF_OEMTEXT
            textPrio = 4;

        if (textPrio < bestTextPriority)
        {
            bestTextPriority = textPrio;
            bestTextId = fmtId;
        }

        int htmlPrio = INT_MAX;
        if ([name caseInsensitiveCompare:@"HTML Format"] == NSOrderedSame)
            htmlPrio = 1;
        else if ([name caseInsensitiveCompare:@"text/html"] == NSOrderedSame)
            htmlPrio = 2;

        if (htmlPrio < bestHtmlPriority)
        {
            bestHtmlPriority = htmlPrio;
            bestHtmlId = fmtId;
        }

        int imgPrio = INT_MAX;
        if ([name caseInsensitiveCompare:@"PNG"] == NSOrderedSame)
            imgPrio = 1;
        else if ([name caseInsensitiveCompare:@"image/png"] == NSOrderedSame)
            imgPrio = 2;
        else if ([name caseInsensitiveCompare:@"image/bmp"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/x-bmp"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/x-ms-bmp"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/x-win-bitmap"] == NSOrderedSame)
            imgPrio = 3;
        else if (fmtId == 17) // CF_DIBV5
            imgPrio = 4;
        else if (fmtId == 8) // CF_DIB
            imgPrio = 5;
        else if ([name caseInsensitiveCompare:@"JFIF"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/jpeg"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"GIF"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/gif"] == NSOrderedSame)
            imgPrio = 6;

        if (imgPrio < bestImagePriority)
        {
            bestImagePriority = imgPrio;
            bestImageId = fmtId;
        }
    }

    if (bestTextId != 0)
    {
        [remoteClipboardRequestQueue addObject:@(bestTextId)];
        if (bestHtmlId != 0)
            [remoteClipboardRequestQueue addObject:@(bestHtmlId)];
    }
    else if (bestImageId != 0)
    {
        [remoteClipboardRequestQueue addObject:@(bestImageId)];
    }
    else if (bestHtmlId != 0)
    {
        [remoteClipboardRequestQueue addObject:@(bestHtmlId)];
    }

    if ([remoteClipboardRequestQueue count] > 0)
    {
        [self sendNextQueuedFormatRequest:cliprdr];
    }
}

- (void)handleServerFormatDataResponse:(const CLIPRDR_FORMAT_DATA_RESPONSE *)formatDataResponse cliprdr:(CliprdrClientContext *)cliprdr
{
    uint32_t fmtId = remoteClipboardCurrentFormatId;
    if (fmtId != 0 &&
        (formatDataResponse->common.msgFlags & CB_RESPONSE_OK) &&
        formatDataResponse->common.dataLen > 0 &&
        formatDataResponse->common.dataLen <= kClipboardCodecMaxPayloadBytes &&
        formatDataResponse->requestedFormatData != NULL)
    {
        NSData *data = [NSData dataWithBytes:formatDataResponse->requestedFormatData
                                      length:formatDataResponse->common.dataLen];
        NSString *name = [serverFormatNamesById objectForKey:@(fmtId)] ?: @"";

        if (fmtId == 13)
        {
            remoteClipboardPendingText = [ClipboardCodec stringFromUnicodeClipboardData:data];
        }
        else if ([name caseInsensitiveCompare:@"UTF8_STRING"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"text/plain;charset=utf-8"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"text/plain"] == NSOrderedSame)
        {
            remoteClipboardPendingText = [ClipboardCodec stringFromUtf8ClipboardData:data];
        }
        else if (fmtId == 1 || fmtId == 7)
        {
            remoteClipboardPendingText = [ClipboardCodec stringFromAnsiClipboardData:data];
        }
        else if ([name caseInsensitiveCompare:@"HTML Format"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"text/html"] == NSOrderedSame)
        {
            remoteClipboardPendingHtml = [ClipboardCodec htmlStringFromCfHtmlData:data];
        }
        else if (fmtId == 8 || fmtId == 17)
        {
            remoteClipboardPendingPngData = [ClipboardCodec pngDataFromDibData:data];
        }
        else if ([name caseInsensitiveCompare:@"PNG"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/png"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/bmp"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/x-bmp"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/x-ms-bmp"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/x-win-bitmap"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"JFIF"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/jpeg"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"GIF"] == NSOrderedSame ||
                 [name caseInsensitiveCompare:@"image/gif"] == NSOrderedSame)
        {
            remoteClipboardPendingPngData = [ClipboardCodec pngDataFromStandardImageData:data];
        }
    }

    [self sendNextQueuedFormatRequest:cliprdr];
}

#pragma mark - RemoteConnection Protocol

- (id<IServerData>)server { return server_; }
- (SshTunnel *)sshTunnel { return sshTunnel; }
- (ProtectedSecret *)passwordSecret { return _passwordSecret; }
- (NSString *)username { return username; }
- (Profile *)profile
{
    Profile *p = [server_ profile];
    if (p) return p;
    return [[ProfileDataManager sharedInstance] defaultProfile];
}
- (EventFilter *)eventFilter { return _eventFilter; }
- (BOOL)viewOnly { return NO; }

- (Session *)session
{
    return session;
}

- (void)setSession:(Session *)aSession
{
    session = aSession;
    if (rfbView && !workerThread)
    {
        [self startFreeRDP];
    }
}

- (void)setRfbView:(RFBView *)view
{
    rfbView = view;
    [_eventFilter setView:rfbView];
    if (session && !workerThread)
    {
        [self startFreeRDP];
    }
}

- (void)setUsername:(NSString *)aUsername
{
    username = [aUsername copy];
}

- (void)setPasswordSecret:(ProtectedSecret *)aPasswordSecret
{
    [_passwordSecret clear];
    _passwordSecret = [aPasswordSecret copy];
}

- (void)setSshTunnel:(SshTunnel *)tunnel
{
    sshTunnel = tunnel;
}

- (void)closeConnection
{
    [self removeMouseMovedTrackingRect];
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(performDelayedDesktopSize) object:nil];

    [_passwordSecret clear];
    _passwordSecret = nil;
    shouldStop = YES;
    dispReady = NO;
    cliprdrReady = NO;

    [clipboardLock lock];
    pendingAutoPaste = NO;
    [clipboardLock unlock];
    if ([NSThread isMainThread])
    {
        [autoPasteFallbackTimer invalidate];
        autoPasteFallbackTimer = nil;
        [_mouseCoalesceTimer invalidate];
        _mouseCoalesceTimer = nil;
        _hasPendingMouseMove = NO;
    }
    else
    {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->autoPasteFallbackTimer invalidate];
            self->autoPasteFallbackTimer = nil;
            [self->_mouseCoalesceTimer invalidate];
            self->_mouseCoalesceTimer = nil;
            self->_hasPendingMouseMove = NO;
        });
    }
    if (stopEvent)
        SetEvent(stopEvent);
    if (wakeEvent)
        SetEvent(wakeEvent);

    if (freerdpContext && !isConnected && workerThread)
    {
        freerdp_abort_connect_context((rdpContext *)freerdpContext);
    }

    if (frameBuffer)
    {
        [frameBuffer setBuffer:NULL stride:0];
    }

    if (rfbView)
    {
        [rfbView setDelegate:nil];
        [rfbView setFrameBuffer:nil];
        rfbView = nil;
    }
    session = nil;

    if (workerThread)
    {
        while ([workerThread isExecuting])
            [NSThread sleepForTimeInterval:0.01];
        workerThread = nil;
    }

    if (freerdpContext)
    {
        freerdp_client_context_free((rdpContext *)freerdpContext);
        freerdpContext = NULL;
        freerdpInstance = NULL;
    }
}

- (void)terminateConnection:(NSString *)aReason
{
    [self closeConnection];
    if (session)
        [session terminateConnection:aReason];
}

- (BOOL)serverSupportsSetDesktopSize
{
    return YES;
}

- (void)checkAndRequestDesktopResizeIfNeeded
{
    if (!session || [self viewOnly])
        return;

    if ([session isInMultiMonitorFullScreen])
    {
        NSSize boundingBox = [session multiMonitorBoundingBoxSize];
        if (boundingBox.width >= 200 && boundingBox.height >= 200 &&
            (boundingBox.width != currentDesktopSize.width || boundingBox.height != currentDesktopSize.height))
        {
            [self writeSetDesktopSize:boundingBox];
        }
        return;
    }

    NSWindow *win = [session window];
    if (!win)
        return;

    if ([win inLiveResize])
        return;

    NSSize winContentSize = [[win contentView] frame].size;
    CGFloat scale = [self currentRetinaScale];
    UINT32 winW = ((UINT32)(winContentSize.width * scale)) & ~1;
    UINT32 winH = (UINT32)(winContentSize.height * scale);
    if (winW > 8192) winW = 8192;
    if (winH > 8192) winH = 8192;
    if (winW < 200 || winH < 200)
        return;

    if (hasPendingDesktopSize)
    {
        [self performDelayedDesktopSize];
    }
    else if (winW != (UINT32)currentDesktopSize.width || winH != (UINT32)currentDesktopSize.height)
    {
        [self writeSetDesktopSize:winContentSize];
    }
}

- (void)writeSetDesktopSize:(NSSize)newSize
{
    BOOL isMultimon = session && [session isInMultiMonitorFullScreen];
    CGFloat scale = isMultimon ? 1.0 : [self currentRetinaScale];
    UINT32 w = ((UINT32)(newSize.width * scale)) & ~1;
    UINT32 h = (UINT32)(newSize.height * scale);
    if (w < 200 || h < 200)
        return;
    if (w > 8192) w = 8192;
    if (h > 8192) h = 8192;

    if (__atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE))
    {
        [self _recoverPausedDisplayIfNeeded];
    }
    if (w == (UINT32)currentDesktopSize.width && h == (UINT32)currentDesktopSize.height)
        return;

    pendingDesktopSize = NSMakeSize(w, h);
    hasPendingDesktopSize = YES;
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(performDelayedDesktopSize) object:nil];
    [self performSelector:@selector(performDelayedDesktopSize) withObject:nil afterDelay:0.25];
}

- (void)performDelayedDesktopSize
{
    if (!hasPendingDesktopSize)
        return;

    if (dispContext == NULL || !dispReady || !isConnected)
    {
        // Channel or connection not ready yet; keep hasPendingDesktopSize = YES.
        // It will be dispatched when dispReady && isConnected are true.
        return;
    }

    if (session && [session isInMultiMonitorFullScreen])
    {
        NSArray *descriptors = [session multiMonitorDescriptors];
        UINT32 count = (UINT32)[descriptors count];
        if (count > 1)
        {
            DISPLAY_CONTROL_MONITOR_LAYOUT *layouts = (DISPLAY_CONTROL_MONITOR_LAYOUT *)calloc(count, sizeof(DISPLAY_CONTROL_MONITOR_LAYOUT));
            if (layouts)
            {
                for (UINT32 i = 0; i < count; i++)
                {
                    NSDictionary *desc = [descriptors objectAtIndex:i];
                    layouts[i].Flags = [desc[@"isPrimary"] boolValue] ? DISPLAY_CONTROL_MONITOR_PRIMARY : 0;
                    layouts[i].Left = [desc[@"rdpLeft"] intValue];
                    layouts[i].Top = [desc[@"rdpTop"] intValue];
                    layouts[i].Width = (UINT32)[desc[@"width"] unsignedIntValue];
                    layouts[i].Height = (UINT32)[desc[@"height"] unsignedIntValue];
                    layouts[i].Orientation = ORIENTATION_LANDSCAPE;
                    layouts[i].PhysicalWidth = (UINT32)(layouts[i].Width * 25.4 / 96.0);
                    layouts[i].PhysicalHeight = (UINT32)(layouts[i].Height * 25.4 / 96.0);
                    if (layouts[i].PhysicalWidth < 10) layouts[i].PhysicalWidth = 10;
                    if (layouts[i].PhysicalHeight < 10) layouts[i].PhysicalHeight = 10;
                    UINT32 monDesktopScale = desc[@"desktopScaleFactor"] ? [desc[@"desktopScaleFactor"] unsignedIntValue] : 100;
                    UINT32 monDeviceScale = desc[@"deviceScaleFactor"] ? [desc[@"deviceScaleFactor"] unsignedIntValue] : 100;
                    layouts[i].DesktopScaleFactor = monDesktopScale ? monDesktopScale : 100;
                    layouts[i].DeviceScaleFactor = monDeviceScale ? monDeviceScale : 100;
                }

                NSLog(@"[RDPConnection] Sending multi-monitor DisplayControl layout (%u monitors)", count);
                [inputLock lock];
                DispClientContext *disp = (DispClientContext *)dispContext;
                if (disp && disp->SendMonitorLayout)
                {
                    UINT rc = disp->SendMonitorLayout(disp, count, layouts);
                    if (rc != CHANNEL_RC_OK)
                        NSLog(@"[RDPConnection] Multi-monitor SendMonitorLayout failed: rc=0x%08X", rc);
                }
                [inputLock unlock];
                free(layouts);

                lastDesktopSizeSent = [session multiMonitorBoundingBoxSize];
                lastDesktopSizeSentTime = [NSDate timeIntervalSinceReferenceDate];
                hasPendingDesktopSize = NO;
                return;
            }
        }
    }

    NSSize newSize = pendingDesktopSize;
    if (newSize.width < 200 || newSize.height < 200)
        return;

    UINT32 w = ((UINT32)newSize.width) & ~1; // Must be even per MS-RDPEDISP § 2.2.2.2.1
    UINT32 h = (UINT32)newSize.height;
    if (w < 200) w = 200;
    if (w > 8192) w = 8192;
    if (h < 200) h = 200;
    if (h > 8192) h = 8192;

    if (__atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE))
    {
        [self _recoverPausedDisplayIfNeeded];
    }
    if (w == (UINT32)currentDesktopSize.width && h == (UINT32)currentDesktopSize.height)
    {
        hasPendingDesktopSize = NO;
        return;
    }

    NSLog(@"[RDPConnection] Sending DisplayControl monitor layout: %ux%u", w, h);

    DISPLAY_CONTROL_MONITOR_LAYOUT layout;
    ZeroMemory(&layout, sizeof(layout));
    layout.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
    layout.Left = 0;
    layout.Top = 0;
    layout.Width = w;
    layout.Height = h;
    layout.Orientation = ORIENTATION_LANDSCAPE;
    layout.PhysicalWidth = (UINT32)(w * 25.4 / 96.0);
    layout.PhysicalHeight = (UINT32)(h * 25.4 / 96.0);
    if (layout.PhysicalWidth < 10) layout.PhysicalWidth = 10;
    if (layout.PhysicalHeight < 10) layout.PhysicalHeight = 10;

    CGFloat scale = [self currentRetinaScale];
    layout.DesktopScaleFactor = [self desktopScaleFactorForBackingScale:scale];
    layout.DeviceScaleFactor = [self deviceScaleFactorForDesktopScale:layout.DesktopScaleFactor];

    [inputLock lock];
    DispClientContext *disp = (DispClientContext *)dispContext;
    if (disp && disp->SendMonitorLayout)
    {
        UINT rc = disp->SendMonitorLayout(disp, 1, &layout);
        if (rc != CHANNEL_RC_OK)
            NSLog(@"[RDPConnection] SendMonitorLayout failed: rc=0x%08X", rc);
    }
    [inputLock unlock];

    lastDesktopSizeSent = NSMakeSize(w, h);
    lastDesktopSizeSentTime = [NSDate timeIntervalSinceReferenceDate];
    hasPendingDesktopSize = NO;
}

- (NSString *)statisticsString
{
    return isConnected ? @"Connected" : @"Connecting...";
}

- (NSString *)infoString
{
    NSString *base = [NSString stringWithFormat:@"RDP 3.x (%d x %d, 32 bpp)",
                      (int)currentDesktopSize.width, (int)currentDesktopSize.height];
    if (__atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE))
    {
        return [NSString stringWithFormat:@"%@\n%@", base, NSLocalizedString(@"LowPowerModeInfoActive", nil)];
    }
    return base;
}

- (void)requestFrameBufferUpdate:(id)sender
{
    (void)sender;
    [self forceFrameBufferUpdate];
}

- (void)forceFrameBufferUpdate
{
    if (!isConnected)
        return;
    [self _recoverPausedDisplayIfNeeded];
    if (__atomic_load_n(&_hasManualFrameBufferUpdates, __ATOMIC_ACQUIRE) &&
        !__atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE))
    {
        __atomic_store_n(&_manualRefreshPending, YES, __ATOMIC_RELEASE);
        [self _signalWorkerWake];
    }
    if (rfbView)
    {
        [rfbView setNeedsDisplay:YES];
    }
}

- (void)setFrameBufferUpdateSeconds:(float)seconds
{
    float clamped = (seconds > 0.0f) ? seconds : 0.0f;
    float maxSeconds = [[PrefController sharedController] maxPossibleFrameBufferUpdateSeconds];
    BOOL manual = (clamped >= maxSeconds);
    uint32_t us = (uint32_t)llround((double)clamped * 1000000.0);
    __atomic_store_n(&_frameBufferUpdateUs, us, __ATOMIC_RELEASE);
    __atomic_store_n(&_hasManualFrameBufferUpdates, manual, __ATOMIC_RELEASE);
    if (!manual)
    {
        __atomic_store_n(&_manualRefreshPending, NO, __ATOMIC_RELEASE);
    }
    [self _signalWorkerWake];
}

- (void)setLowPowerMode:(BOOL)lowPower
{
    __atomic_store_n(&_lowPowerMode, lowPower, __ATOMIC_RELEASE);
    if (!lowPower)
    {
        _inputBoostUntil = 0.0;
        [self _flushPendingMouseMove];
    }
    [self _signalWorkerWake];
}

- (void)setDisplayPaused:(BOOL)paused
{
    BOOL needsRefresh = NO;
    [dirtyLock lock];
    BOOL wasPaused = __atomic_load_n(&_displayPaused, __ATOMIC_ACQUIRE);
    __atomic_store_n(&_displayPaused, paused, __ATOMIC_RELEASE);
    if (paused)
    {
        if (_pendingDirtyRectCount > 0)
        {
            _needsFullRefreshOnResume = YES;
            _pendingDirtyRectCount = 0;
        }
        _dirtyFlushScheduled = NO;
    }
    else if (wasPaused && _needsFullRefreshOnResume)
    {
        _needsFullRefreshOnResume = NO;
        needsRefresh = YES;
    }
    [dirtyLock unlock];

    [self _signalWorkerWake];

    if (!paused && needsRefresh)
    {
        NSSize fullSize = currentDesktopSize;
        if (fullSize.width > 0 && fullSize.height > 0 && session && [session isInMultiMonitorFullScreen])
        {
            [session invalidateDirtyRect:NSMakeRect(0, 0, fullSize.width, fullSize.height)];
        }
        else if (rfbView)
        {
            [rfbView setNeedsDisplay:YES];
        }
    }
}

- (void)noteUserInput
{
    if (!__atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE))
    {
        return;
    }
    _inputBoostUntil = CFAbsoluteTimeGetCurrent() + 0.25;
    [self _signalWorkerWake];
}
- (void)_cancelPendingMouseMove
{
    if (_mouseCoalesceTimer)
    {
        [_mouseCoalesceTimer invalidate];
        _mouseCoalesceTimer = nil;
    }
    _hasPendingMouseMove = NO;
}

- (void)installMouseMovedTrackingRect
{
    if (!rfbView) return;
    NSWindow *window = [rfbView window];
    BOOL mouseInVisibleRect = NO;
    if (window)
    {
        NSPoint screenPt = [NSEvent mouseLocation];
        NSPoint mousePoint = [rfbView convertPoint:[window convertPointFromScreen:screenPt] fromView:nil];
        mouseInVisibleRect = [rfbView mouse:mousePoint inRect:[rfbView visibleRect]];
        if (mouseInVisibleRect)
        {
            NSInteger topWindowNumber = [NSWindow windowNumberAtPoint:screenPt
                                         belowWindowWithWindowNumber:0];
            if (topWindowNumber != [window windowNumber])
                mouseInVisibleRect = NO;
        }
    }

    if (_mouseMovedTrackingTag)
        [rfbView removeTrackingRect:_mouseMovedTrackingTag];
    _mouseMovedTrackingTag = [rfbView addTrackingRect:[rfbView bounds] owner:self userData:nil assumeInside:mouseInVisibleRect];
    [window setAcceptsMouseMovedEvents:mouseInVisibleRect];
}

- (void)removeMouseMovedTrackingRect
{
    [self _cancelPendingMouseMove];
    if (rfbView)
    {
        if (_mouseMovedTrackingTag)
        {
            [rfbView removeTrackingRect:_mouseMovedTrackingTag];
            _mouseMovedTrackingTag = 0;
        }
        [[rfbView window] setAcceptsMouseMovedEvents:NO];
    }
}

- (void)mouseEntered:(NSEvent *)theEvent
{
    (void)theEvent;
    if (rfbView)
        [[rfbView window] setAcceptsMouseMovedEvents:YES];
}

- (void)mouseExited:(NSEvent *)theEvent
{
    (void)theEvent;
    [self _cancelPendingMouseMove];
    if (rfbView)
        [[rfbView window] setAcceptsMouseMovedEvents:NO];
}
- (void)viewFrameDidChange:(NSNotification *)notification {}

- (void)sendSyntheticPasteShortcut
{
    if (!freerdpContext || !isConnected || [self viewOnly])
        return;

    [self _flushPendingMouseMove];
    [_eventFilter clearAllEmulationStates];

    DWORD ctrlScan = GetVirtualScanCodeFromVirtualKeyCode(VK_LCONTROL, 4);
    DWORD vScan = GetVirtualScanCodeFromVirtualKeyCode('V', 4);

    [inputLock lock];
    if (freerdpContext && isConnected)
    {
        rdpContext *ctx = (rdpContext *)freerdpContext;
        if (ctx && ctx->input)
        {
            freerdp_input_send_keyboard_event_ex(ctx->input, TRUE, FALSE, (UINT32)ctrlScan);
            freerdp_input_send_keyboard_event_ex(ctx->input, TRUE, FALSE, (UINT32)vScan);
            freerdp_input_send_keyboard_event_ex(ctx->input, FALSE, FALSE, (UINT32)vScan);
            freerdp_input_send_keyboard_event_ex(ctx->input, FALSE, FALSE, (UINT32)ctrlScan);
        }
    }
    [inputLock unlock];
}

- (void)triggerPendingAutoPasteIfNeeded
{
    [autoPasteFallbackTimer invalidate];
    autoPasteFallbackTimer = nil;

    [clipboardLock lock];
    BOOL shouldPaste = pendingAutoPaste;
    pendingAutoPaste = NO;
    [clipboardLock unlock];

    if (shouldPaste && !shouldStop)
    {
        [self sendSyntheticPasteShortcut];
    }
}

- (BOOL)pasteFromPasteboard:(NSPasteboard *)pasteboard
{
    if (![self isClipboardRedirectionEnabled])
        return NO;

    [inputLock lock];
    BOOL ready = (cliprdrContext != NULL && cliprdrReady && isConnected);
    [inputLock unlock];
    if (!ready)
        return NO;

    ClipboardSnapshot *snapshot = [ClipboardCodec snapshotFromPasteboard:pasteboard];
    if (!snapshot || [snapshot isEmpty])
        return NO;

    NSPasteboard *generalPB = [NSPasteboard generalPasteboard];
    if (pasteboard == generalPB &&
        hasSyncedPasteboard &&
        [pasteboard changeCount] == lastSyncedPasteboardChangeCount)
    {
        [clipboardLock lock];
        if (!localClipboardSnapshot || [localClipboardSnapshot isEmpty])
            localClipboardSnapshot = snapshot;
        [clipboardLock unlock];
        [self sendSyntheticPasteShortcut];
        return YES;
    }

    [clipboardLock lock];
    localClipboardSnapshot = snapshot;
    pendingAutoPaste = YES;
    [clipboardLock unlock];

    if (pasteboard == generalPB)
    {
        lastSyncedPasteboardChangeCount = [generalPB changeCount];
        hasSyncedPasteboard = YES;
    }

    [autoPasteFallbackTimer invalidate];
    autoPasteFallbackTimer = [NSTimer scheduledTimerWithTimeInterval:0.15
                                                              target:self
                                                            selector:@selector(triggerPendingAutoPasteIfNeeded)
                                                            userInfo:nil
                                                             repeats:NO];

    if (![self announceClipboardSnapshotToServer:snapshot])
    {
        [clipboardLock lock];
        pendingAutoPaste = NO;
        [clipboardLock unlock];
        [autoPasteFallbackTimer invalidate];
        autoPasteFallbackTimer = nil;
        return NO;
    }
    return YES;
}

- (void)sendPasteboardToServer:(NSPasteboard *)pasteboard
{
    [self sendPasteboardToServer:pasteboard force:NO];
}

- (void)sendPasteboardToServer:(NSPasteboard *)pasteboard force:(BOOL)force
{
    if (![self isClipboardRedirectionEnabled])
        return;

    [inputLock lock];
    BOOL ready = (cliprdrContext != NULL && cliprdrReady && isConnected);
    [inputLock unlock];
    if (!ready)
        return;

    NSPasteboard *generalPB = [NSPasteboard generalPasteboard];
    if (!force && pasteboard == generalPB)
    {
        NSInteger currentCount = [generalPB changeCount];
        if (hasSyncedPasteboard && currentCount == lastSyncedPasteboardChangeCount)
            return;
    }

    ClipboardSnapshot *snapshot = [ClipboardCodec snapshotFromPasteboard:pasteboard];
    if (pasteboard == generalPB)
    {
        lastSyncedPasteboardChangeCount = [generalPB changeCount];
        hasSyncedPasteboard = YES;
    }

    [clipboardLock lock];
    localClipboardSnapshot = snapshot;
    [clipboardLock unlock];

    if (![snapshot isEmpty])
    {
        [self announceClipboardSnapshotToServer:snapshot];
    }
}

static BOOL rdpModifierVKForKeysym(CARD32 keysym, DWORD *outVK, BOOL *outExtended)
{
    DWORD vk = 0;
    BOOL extended = NO;
    switch (keysym)
    {
        case XK_Control_L: vk = VK_LCONTROL; break;
        case XK_Control_R: vk = VK_RCONTROL; extended = YES; break;
        case XK_Alt_L:
        case XK_Meta_L:    vk = VK_LMENU; break;
        case XK_Alt_R:
        case XK_Meta_R:    vk = VK_RMENU; extended = YES; break;
        case XK_Shift_L:   vk = VK_LSHIFT; break;
        case XK_Shift_R:   vk = VK_RSHIFT; break;
        case XK_Super_L:   vk = VK_LWIN; extended = YES; break;
        case XK_Super_R:   vk = VK_RWIN; extended = YES; break;
        case XK_Caps_Lock: vk = VK_CAPITAL; break;
        default: return NO;
    }
    if (outVK) *outVK = vk;
    if (outExtended) *outExtended = extended;
    return YES;
}

- (void)sendKeyCode:(unsigned int)key pressed:(BOOL)pressed
{
    if (!freerdpContext || !isConnected)
        return;

    [self _flushPendingMouseMove];

    DWORD vk = 0;
    BOOL extended = NO;
    if (!rdpModifierVKForKeysym((CARD32)key, &vk, &extended))
    {
        switch (key)
        {
            case XK_Delete: vk = VK_DELETE; extended = YES; break;
            case XK_Insert: vk = VK_INSERT; extended = YES; break;
            case XK_Pause: vk = VK_PAUSE; break;
            case XK_Escape: vk = VK_ESCAPE; break;
            case XK_Print: vk = VK_SNAPSHOT; break;
            default: vk = (DWORD)key; break;
        }
    }
    DWORD vkLookup = extended ? (vk | KBDEXT) : vk;
    DWORD scancode = GetVirtualScanCodeFromVirtualKeyCode(vkLookup, 4);

    [inputLock lock];
    if (freerdpContext && isConnected)
    {
        rdpContext *ctx = (rdpContext *)freerdpContext;
        if (ctx && ctx->input)
        {
            BOOL ok = freerdp_input_send_keyboard_event_ex(ctx->input, pressed, NO, (UINT32)scancode);
            if (!ok)
                [self _recordInputFailureLocked:ctx action:"sendKeyCode"];
        }
    }
    [inputLock unlock];
    [self _recoverPausedDisplayIfNeeded];
}

- (void)writeBuffer {}
- (FrameBuffer *)frameBuffer { return frameBuffer; }

#pragma mark - Mouse & Key Events from EventFilter

- (BOOL)_rdpCoordinatesForViewPoint:(NSPoint)thePoint x:(UINT16 *)outX y:(UINT16 *)outY
{
    RFBView *activeView = [_eventFilter view] ?: rfbView;
    if (!activeView)
        return NO;

    UINT16 x = 0;
    UINT16 y = 0;

    if (session && [session isInMultiMonitorFullScreen])
    {
        NSPoint rdpPt = [session rdpCoordinatesForViewPoint:thePoint inView:activeView];
        x = (UINT16)rdpPt.x;
        y = (UINT16)rdpPt.y;
    }
    else
    {
        CGFloat fbScale = [activeView displayScale];
        if (fbScale <= 0.0) fbScale = 1.0;
        CGFloat width = [activeView bounds].size.width;
        CGFloat height = [activeView bounds].size.height;

        if (thePoint.x < 0) thePoint.x = 0;
        if (thePoint.y < 0) thePoint.y = 0;
        if (thePoint.x >= width) thePoint.x = width > 0 ? width - 0.5 : 0;
        if (thePoint.y >= height) thePoint.y = height > 0 ? height - 0.5 : 0;

        NSPoint monOrigin = [activeView monitorOrigin];
        UINT16 localX = (UINT16)(thePoint.x * fbScale);
        UINT16 localY = (UINT16)((height - thePoint.y) * fbScale - 1.0);
        if (localY >= (UINT16)(height * fbScale)) localY = 0;

        x = (UINT16)(localX + monOrigin.x);
        y = (UINT16)(localY + monOrigin.y);
    }

    if (outX) *outX = x;
    if (outY) *outY = y;
    return YES;
}

- (void)_sendMouseMoveImmediateX:(UINT16)x y:(UINT16)y
{
    if (x == lastSentMouseX && y == lastSentMouseY)
        return;

    lastSentMouseX = x;
    lastSentMouseY = y;
    _lastMouseMoveSentTime = CFAbsoluteTimeGetCurrent();

    [inputLock lock];
    if (freerdpContext && isConnected)
    {
        rdpContext *ctx = (rdpContext *)freerdpContext;
        if (ctx && ctx->input)
        {
            if (!freerdp_input_send_mouse_event(ctx->input, PTR_FLAGS_MOVE, x, y))
                [self _recordInputFailureLocked:ctx action:"mouseMove"];
        }
    }
    [inputLock unlock];
}

- (void)_mouseCoalesceTimerFired:(NSTimer *)timer
{
    (void)timer;
    _mouseCoalesceTimer = nil;
    [self _flushPendingMouseMove];
}

- (void)_flushPendingMouseMove
{
    if (_mouseCoalesceTimer)
    {
        [_mouseCoalesceTimer invalidate];
        _mouseCoalesceTimer = nil;
    }
    if (!_hasPendingMouseMove)
        return;

    UINT16 x = _pendingMouseX;
    UINT16 y = _pendingMouseY;
    _hasPendingMouseMove = NO;
    [self _sendMouseMoveImmediateX:x y:y];
}

- (void)mouseAt:(NSPoint)thePoint buttons:(unsigned int)mask
{
    (void)mask;
    if (!freerdpContext || !isConnected)
        return;

    UINT16 x = 0;
    UINT16 y = 0;
    if (![self _rdpCoordinatesForViewPoint:thePoint x:&x y:&y])
        return;

    if (!_hasPendingMouseMove && x == lastSentMouseX && y == lastSentMouseY)
        return;

    BOOL lowPower = __atomic_load_n(&_lowPowerMode, __ATOMIC_ACQUIRE);
    double delay = 0.0;
    if (PointerMoveShouldSendNow(lowPower ? true : false,
                                 CFAbsoluteTimeGetCurrent(),
                                 _lastMouseMoveSentTime,
                                 kLowPowerPointerMoveIntervalSec,
                                 &delay))
    {
        _hasPendingMouseMove = NO;
        if (_mouseCoalesceTimer)
        {
            [_mouseCoalesceTimer invalidate];
            _mouseCoalesceTimer = nil;
        }
        [self _sendMouseMoveImmediateX:x y:y];
        return;
    }

    _pendingMouseX = x;
    _pendingMouseY = y;
    _hasPendingMouseMove = YES;
    if (!_mouseCoalesceTimer)
    {
        _mouseCoalesceTimer = [NSTimer scheduledTimerWithTimeInterval:delay
                                                               target:self
                                                             selector:@selector(_mouseCoalesceTimerFired:)
                                                             userInfo:nil
                                                              repeats:NO];
        if ([_mouseCoalesceTimer respondsToSelector:@selector(setTolerance:)])
        {
            [_mouseCoalesceTimer setTolerance:delay * 0.2];
        }
    }
}

- (void)mouseClickedAt:(NSPoint)thePoint buttons:(unsigned int)mask
{
    if (!freerdpContext || !isConnected)
        return;

    [self _flushPendingMouseMove];

    UINT16 x = 0;
    UINT16 y = 0;
    if (![self _rdpCoordinatesForViewPoint:thePoint x:&x y:&y])
        return;

    lastSentMouseX = x;
    lastSentMouseY = y;

    unsigned int changed = mask ^ _pressedButtons;

    [inputLock lock];
    if (freerdpContext && isConnected)
    {
        rdpContext *ctx = (rdpContext *)freerdpContext;
        if (ctx && ctx->input)
        {
            if (changed & 1 /* left */)
            {
                UINT16 flags = PTR_FLAGS_BUTTON1 | ((mask & 1) ? PTR_FLAGS_DOWN : 0);
                if (!freerdp_input_send_mouse_event(ctx->input, flags, x, y))
                    [self _recordInputFailureLocked:ctx action:"mouseButton1"];
            }
            if (changed & 4 /* right */)
            {
                UINT16 flags = PTR_FLAGS_BUTTON2 | ((mask & 4) ? PTR_FLAGS_DOWN : 0);
                if (!freerdp_input_send_mouse_event(ctx->input, flags, x, y))
                    [self _recordInputFailureLocked:ctx action:"mouseButton2"];
            }
            if (changed & 2 /* middle */)
            {
                UINT16 flags = PTR_FLAGS_BUTTON3 | ((mask & 2) ? PTR_FLAGS_DOWN : 0);
                if (!freerdp_input_send_mouse_event(ctx->input, flags, x, y))
                    [self _recordInputFailureLocked:ctx action:"mouseButton3"];
            }
            if (mask & 8 /* wheel up */)
            {
                if (!freerdp_input_send_mouse_event(ctx->input, ScrollEncodeRDPWheelFlags(PTR_FLAGS_WHEEL, 120), x, y))
                    [self _recordInputFailureLocked:ctx action:"mouseWheelUp"];
            }
            if (mask & 16 /* wheel down */)
            {
                if (!freerdp_input_send_mouse_event(ctx->input, ScrollEncodeRDPWheelFlags(PTR_FLAGS_WHEEL, -120), x, y))
                    [self _recordInputFailureLocked:ctx action:"mouseWheelDown"];
            }
            if (mask & 32 /* wheel left */)
            {
                if (!freerdp_input_send_mouse_event(ctx->input, ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, -120), x, y))
                    [self _recordInputFailureLocked:ctx action:"mouseHWheelLeft"];
            }
            if (mask & 64 /* wheel right */)
            {
                if (!freerdp_input_send_mouse_event(ctx->input, ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, 120), x, y))
                    [self _recordInputFailureLocked:ctx action:"mouseHWheelRight"];
            }
        }
    }
    [inputLock unlock];

    _pressedButtons = mask;
    [self _recoverPausedDisplayIfNeeded];
}

- (void)scrollAt:(NSPoint)thePoint buttons:(unsigned int)mask deltaX:(CGFloat)deltaX deltaY:(CGFloat)deltaY precise:(BOOL)isPrecise
{
    (void)mask;
    if (!freerdpContext || !isConnected)
        return;

    [self _recoverPausedDisplayIfNeeded];
    [self _flushPendingMouseMove];

    UINT16 x = 0;
    UINT16 y = 0;
    if (![self _rdpCoordinatesForViewPoint:thePoint x:&x y:&y])
        return;

    bool preciseFlag = isPrecise ? true : false;
    int unitsY = ScrollConsumeRDPUnits(deltaY,
                                       preciseFlag,
                                       kRDPWheelUnitsPerPoint,
                                       kRDPWheelUnitsPerLine,
                                       &_scrollAccumulatorY);
    // macOS scrollingDeltaX > 0 means scroll left (RDP HWHEEL negative);
    // scrollingDeltaX < 0 means scroll right (RDP HWHEEL positive).
    int unitsX = -ScrollConsumeRDPUnits(deltaX,
                                        preciseFlag,
                                        kRDPWheelUnitsPerPoint,
                                        kRDPWheelUnitsPerLine,
                                        &_scrollAccumulatorX);

    if (unitsY == 0 && unitsX == 0)
        return;

    lastSentMouseX = x;
    lastSentMouseY = y;

    [inputLock lock];
    if (freerdpContext && isConnected)
    {
        rdpContext *ctx = (rdpContext *)freerdpContext;
        if (ctx && ctx->input)
        {
            int remainingY = unitsY;
            while (remainingY != 0)
            {
                int chunk = remainingY;
                if (chunk > kRDPMaxWheelChunk) chunk = kRDPMaxWheelChunk;
                else if (chunk < -kRDPMaxWheelChunk) chunk = -kRDPMaxWheelChunk;
                UINT16 flags = ScrollEncodeRDPWheelFlags(PTR_FLAGS_WHEEL, chunk);
                freerdp_input_send_mouse_event(ctx->input, flags, x, y);
                remainingY -= chunk;
            }
            int remainingX = unitsX;
            while (remainingX != 0)
            {
                int chunk = remainingX;
                if (chunk > kRDPMaxWheelChunk) chunk = kRDPMaxWheelChunk;
                else if (chunk < -kRDPMaxWheelChunk) chunk = -kRDPMaxWheelChunk;
                UINT16 flags = ScrollEncodeRDPWheelFlags(PTR_FLAGS_HWHEEL, chunk);
                freerdp_input_send_mouse_event(ctx->input, flags, x, y);
                remainingX -= chunk;
            }
        }
    }
    [inputLock unlock];
}

- (void)resetScrollState
{
    _scrollAccumulatorX = 0.0;
    _scrollAccumulatorY = 0.0;
}

- (UINT32)_currentKeyboardSyncFlags
{
    UINT32 syncFlags = desiredNumLockOn ? KBD_SYNC_NUM_LOCK : 0;
    CGEventFlags localFlags = CGEventSourceFlagsState(kCGEventSourceStateCombinedSessionState);
    if ((localFlags & kCGEventFlagMaskAlphaShift) != 0)
        syncFlags |= KBD_SYNC_CAPS_LOCK;
    return syncFlags;
}

- (void)syncKeyboardLockState
{
    if (!freerdpContext || !isConnected)
        return;

    [inputLock lock];
    if (freerdpContext && isConnected)
    {
        rdpContext *ctx = (rdpContext *)freerdpContext;
        if (ctx && ctx->input)
        {
            UINT32 syncFlags = [self _currentKeyboardSyncFlags];
            freerdp_input_send_synchronize_event(ctx->input, syncFlags);
        }
    }
    [inputLock unlock];
}

- (void)handleServerKeyboardIndicators:(uint16_t)ledFlags
{
    // Called from FreeRDP's SetKeyboardIndicators callback inside freerdp_check_event_handles
    // (where inputLock is already held), so update atomically without acquiring inputLock.
    BOOL numLockOn = ((ledFlags & KBD_SYNC_NUM_LOCK) != 0);
    __atomic_store_n(&serverNumLockOn, numLockOn, __ATOMIC_RELEASE);
    __atomic_store_n(&serverNumLockKnown, YES, __ATOMIC_RELEASE);
}

- (void)sendKey:(unichar)c pressed:(BOOL)pressed
{
    if (!freerdpContext || !isConnected)
        return;

    [self _flushPendingMouseMove];

    DWORD vk = 0;
    BOOL extended = NO;
    BOOL isNumpadDigitOrDecimal = NO;

    switch (c)
    {
        case NSUpArrowFunctionKey: vk = VK_UP; extended = YES; break;
        case NSDownArrowFunctionKey: vk = VK_DOWN; extended = YES; break;
        case NSLeftArrowFunctionKey: vk = VK_LEFT; extended = YES; break;
        case NSRightArrowFunctionKey: vk = VK_RIGHT; extended = YES; break;
        case NSF1FunctionKey: vk = VK_F1; break;
        case NSF2FunctionKey: vk = VK_F2; break;
        case NSF3FunctionKey: vk = VK_F3; break;
        case NSF4FunctionKey: vk = VK_F4; break;
        case NSF5FunctionKey: vk = VK_F5; break;
        case NSF6FunctionKey: vk = VK_F6; break;
        case NSF7FunctionKey: vk = VK_F7; break;
        case NSF8FunctionKey: vk = VK_F8; break;
        case NSF9FunctionKey: vk = VK_F9; break;
        case NSF10FunctionKey: vk = VK_F10; break;
        case NSF11FunctionKey: vk = VK_F11; break;
        case NSF12FunctionKey: vk = VK_F12; break;
        case NSF13FunctionKey: vk = VK_F13; break;
        case NSF14FunctionKey: vk = VK_F14; break;
        case NSF15FunctionKey: vk = VK_F15; break;
        case NSF16FunctionKey: vk = VK_F16; break;
        case NSF17FunctionKey: vk = VK_F17; break;
        case NSF18FunctionKey: vk = VK_F18; break;
        case NSF19FunctionKey: vk = VK_F19; break;
        case NSF20FunctionKey: vk = VK_F20; break;
        case NSF21FunctionKey: vk = VK_F21; break;
        case NSF22FunctionKey: vk = VK_F22; break;
        case NSF23FunctionKey: vk = VK_F23; break;
        case NSF24FunctionKey: vk = VK_F24; break;
        case NSInsertFunctionKey: vk = VK_INSERT; extended = YES; break;
        case NSDeleteFunctionKey: vk = VK_DELETE; extended = YES; break;
        case NSHomeFunctionKey: vk = VK_HOME; extended = YES; break;
        case NSEndFunctionKey: vk = VK_END; extended = YES; break;
        case NSPageUpFunctionKey: vk = VK_PRIOR; extended = YES; break;
        case NSPageDownFunctionKey: vk = VK_NEXT; extended = YES; break;
        case NSPrintScreenFunctionKey: vk = VK_SNAPSHOT; extended = YES; break;
        case NSScrollLockFunctionKey: vk = VK_SCROLL; break;
        case NSPauseFunctionKey: vk = VK_PAUSE; break;
        case NSMenuFunctionKey: vk = VK_APPS; extended = YES; break;
        case NSClearLineFunctionKey:
        case NSClearDisplayFunctionKey: vk = VK_NUMLOCK; break; // Apple Clear / PC Num Lock
        case 0x7F:
        case 0x08: vk = VK_BACK; break;
        case 0x09: vk = VK_TAB; break;
        case 0x0D:
        case 0x03: vk = VK_RETURN; break;
        case 0x1B: vk = VK_ESCAPE; break;
        case ' ':  vk = VK_SPACE; break;

        // Numeric keypad keys (offset by 0xf600 in EventFilter)
        case 0xf603:
        case 0xf60d: vk = VK_RETURN; extended = YES; break; // Keypad Enter
        case 0xf609:
        case 0xf619: vk = VK_TAB; break;                    // Keypad Tab / Backtab
        case 0xf620: vk = VK_SPACE; break;                  // Keypad Space
        case 0xf62a: vk = VK_MULTIPLY; break;               // Keypad *
        case 0xf62b: vk = VK_ADD; break;                    // Keypad +
        case 0xf62c:
        case 0xf62e: vk = VK_DECIMAL; isNumpadDigitOrDecimal = YES; break; // Keypad . / ,
        case 0xf62d: vk = VK_SUBTRACT; break;               // Keypad -
        case 0xf62f: vk = VK_DIVIDE; extended = YES; break; // Keypad /
        case 0xf63d: vk = VK_OEM_PLUS; break;               // Keypad =
        case 0xf61b: vk = VK_NUMLOCK; break;                // Legacy Keypad Clear / Num Lock

        // Punctuation & symbols
        case ';':
        case ':': vk = VK_OEM_1; break;
        case '=':
        case '+': vk = VK_OEM_PLUS; break;
        case ',':
        case '<': vk = VK_OEM_COMMA; break;
        case '-':
        case '_': vk = VK_OEM_MINUS; break;
        case '.':
        case '>': vk = VK_OEM_PERIOD; break;
        case '/':
        case '?': vk = VK_OEM_2; break;
        case '`':
        case '~': vk = VK_OEM_3; break;
        case '[':
        case '{': vk = VK_OEM_4; break;
        case '\\':
        case '|': vk = VK_OEM_5; break;
        case ']':
        case '}': vk = VK_OEM_6; break;
        case '\'':
        case '"': vk = VK_OEM_7; break;

        default:
            if (c >= 'a' && c <= 'z')
                vk = VK_KEY_A + (c - 'a');
            else if (c >= 'A' && c <= 'Z')
                vk = VK_KEY_A + (c - 'A');
            else if (c >= '0' && c <= '9')
                vk = VK_KEY_0 + (c - '0');
            else if (c >= 0xf630 && c <= 0xf639)
            {
                vk = VK_NUMPAD0 + (c - 0xf630);
                isNumpadDigitOrDecimal = YES;
            }
            break;
    }

    [inputLock lock];
    if (freerdpContext && isConnected)
    {
        rdpContext *ctx = (rdpContext *)freerdpContext;
        if (ctx && ctx->input)
        {
            if (vk != 0)
            {
                if (vk == VK_NUMLOCK && pressed)
                {
                    desiredNumLockOn = !desiredNumLockOn;
                }
                else if (isNumpadDigitOrDecimal && pressed && desiredNumLockOn &&
                         __atomic_load_n(&serverNumLockKnown, __ATOMIC_ACQUIRE) &&
                         !__atomic_load_n(&serverNumLockOn, __ATOMIC_ACQUIRE))
                {
                    // Re-sync Num Lock if the remote server reset it (e.g. GDM/UAC handover)
                    UINT32 syncFlags = [self _currentKeyboardSyncFlags];
                    freerdp_input_send_synchronize_event(ctx->input, syncFlags);
                }

                DWORD vkLookup = extended ? (vk | KBDEXT) : vk;
                DWORD scancode = GetVirtualScanCodeFromVirtualKeyCode(vkLookup, 4);
                if (!freerdp_input_send_keyboard_event_ex(ctx->input, pressed, NO, (UINT32)scancode))
                    [self _recordInputFailureLocked:ctx action:"sendKey"];
            }
            else if (c < 0xF600 || c > 0xF7FF)
            {
                // Never forward unmapped internal numpad (0xF600-0xF6FF) or
                // Apple function key Private Use Area (0xF700-0xF7FF) codes as Unicode.
                UINT16 flags = pressed ? 0 : KBD_FLAGS_RELEASE;
                if (!freerdp_input_send_unicode_keyboard_event(ctx->input, flags, (UINT16)c))
                    [self _recordInputFailureLocked:ctx action:"sendKeyUnicode"];
            }
        }
    }
    [inputLock unlock];
    [self _recoverPausedDisplayIfNeeded];
}

- (void)sendModifier:(unsigned int)m pressed:(BOOL)pressed
{
    if (!freerdpContext || !isConnected)
        return;

    [self _flushPendingMouseMove];

    Profile *prof = [self profile];
    CARD32 keysym = XK_VoidSymbol;
    if (NSEventModifierFlagShift == m)
        keysym = prof ? [prof shiftKeyCode] : XK_Shift_L;
    else if (NSEventModifierFlagControl == m)
        keysym = prof ? [prof controlKeyCode] : XK_Control_L;
    else if (NSEventModifierFlagOption == m)
        keysym = prof ? [prof altKeyCode] : XK_Meta_L;
    else if (NSEventModifierFlagCommand == m)
        keysym = prof ? [prof commandKeyCode] : XK_Alt_L;
    else if (NSEventModifierFlagCapsLock == m)
        keysym = XK_Caps_Lock;
    else
        return;

    if (keysym == XK_VoidSymbol)
        return;

    DWORD vk = 0;
    BOOL extended = NO;
    if (rdpModifierVKForKeysym(keysym, &vk, &extended) && vk != 0)
    {
        DWORD vkLookup = extended ? (vk | KBDEXT) : vk;
        DWORD scancode = GetVirtualScanCodeFromVirtualKeyCode(vkLookup, 4);

        [inputLock lock];
        if (freerdpContext && isConnected)
        {
            rdpContext *ctx = (rdpContext *)freerdpContext;
            if (ctx && ctx->input)
            {
                if (!freerdp_input_send_keyboard_event_ex(ctx->input, pressed, NO, (UINT32)scancode))
                    [self _recordInputFailureLocked:ctx action:"sendModifier"];
            }
        }
        [inputLock unlock];
    }
}

@end

#pragma mark - FreeRDP C Callbacks Implementation

static BOOL rdp_BeginPaint(rdpContext *context)
{
    rdpGdi *gdi = context->gdi;
    if (gdi && gdi->primary && gdi->primary->hdc && gdi->primary->hdc->hwnd && gdi->primary->hdc->hwnd->invalid)
    {
        gdi->primary->hdc->hwnd->invalid->null = TRUE;
    }
    return TRUE;
}

static BOOL rdp_EndPaint(rdpContext *context)
{
    rdpGdi *gdi = context->gdi;
    if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd)
        return TRUE;

    HGDI_WND hwnd = gdi->primary->hdc->hwnd;
    if (!hwnd->invalid || hwnd->invalid->null)
        return TRUE;

    int x = hwnd->invalid->x;
    int y = hwnd->invalid->y;
    int w = hwnd->invalid->w;
    int h = hwnd->invalid->h;

    hwnd->invalid->null = TRUE;
    hwnd->ninvalid = 0;

    if (w > 0 && h > 0)
    {
        rdpChickenContext *c = (rdpChickenContext *)context;
        RDPConnection *conn = (__bridge RDPConnection *)c->connection;
        [conn notifyDirtyRect:NSMakeRect(x, y, w, h)];
        [conn notePaintCompletedOnWorkerThread];
    }
    return TRUE;
}

static BOOL rdp_SurfaceFrameAcknowledge(rdpContext *context, UINT32 frameId)
{
    if (!context)
        return TRUE;
    rdpChickenContext *c = (rdpChickenContext *)context;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    if (conn)
    {
        return [conn handleSurfaceFrameAcknowledge:frameId context:context];
    }
    if (c->original_SurfaceFrameAcknowledge)
    {
        return c->original_SurfaceFrameAcknowledge(context, frameId);
    }
    return TRUE;
}

static UINT rdp_gfx_OnOpen(RdpgfxClientContext *context, BOOL *do_caps_advertise, BOOL *send_frame_acks)
{
    (void)context;
    if (do_caps_advertise)
        *do_caps_advertise = TRUE;
    if (send_frame_acks)
        *send_frame_acks = FALSE;
    return CHANNEL_RC_OK;
}

static UINT rdp_gfx_EndFrame(RdpgfxClientContext *context, const RDPGFX_END_FRAME_PDU *endFrame)
{
    if (!context || !endFrame)
        return ERROR_BAD_ARGUMENTS;
    rdpGdi *gdi = (rdpGdi *)context->custom;
    if (gdi && gdi->context)
    {
        rdpChickenContext *c = (rdpChickenContext *)gdi->context;
        RDPConnection *conn = (__bridge RDPConnection *)c->connection;
        if (conn)
        {
            return [conn handleGfxEndFrame:endFrame gfx:context];
        }
    }
    return CHANNEL_RC_OK;
}

static BOOL rdp_SetKeyboardIndicators(rdpContext *context, UINT16 led_flags)
{
    if (!context)
        return TRUE;

    rdpChickenContext *c = (rdpChickenContext *)context;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    if (conn)
    {
        [conn handleServerKeyboardIndicators:(uint16_t)led_flags];
    }
    return TRUE;
}

static BOOL rdp_PreConnect(freerdp *instance)
{
    NSLog(@"[RDPConnection] PreConnect callback invoked");
    instance->context->update->BeginPaint = rdp_BeginPaint;
    instance->context->update->EndPaint = rdp_EndPaint;
    instance->context->update->DesktopResize = rdp_DesktopResize;
    instance->context->update->SetKeyboardIndicators = rdp_SetKeyboardIndicators;

    return TRUE;
}

static BOOL rdp_PostConnect(freerdp *instance)
{
    NSLog(@"[RDPConnection] PostConnect callback invoked! Initializing GDI...");
    rdpChickenContext *c = (rdpChickenContext *)instance->context;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;

    if (!gdi_init(instance, PIXEL_FORMAT_BGRX32))
    {
        NSLog(@"[RDPConnection] gdi_init failed!");
        return FALSE;
    }

    if (instance->context->update && instance->context->update->SurfaceFrameAcknowledge)
    {
        c->original_SurfaceFrameAcknowledge = instance->context->update->SurfaceFrameAcknowledge;
        instance->context->update->SurfaceFrameAcknowledge = rdp_SurfaceFrameAcknowledge;
    }

    rdpGdi *gdi = instance->context->gdi;
    NSLog(@"[RDPConnection] gdi_init succeeded: %ux%u", gdi->width, gdi->height);
    [conn updateFrameBufferSize:NSMakeSize(gdi->width, gdi->height)
                         buffer:gdi->primary_buffer
                         stride:gdi->stride];

    rdpPointer rdp_pointer;
    ZeroMemory(&rdp_pointer, sizeof(rdp_pointer));
    rdp_pointer.size = sizeof(rdpChickenPointer);
    rdp_pointer.New = rdp_Pointer_New;
    rdp_pointer.Free = rdp_Pointer_Free;
    rdp_pointer.Set = rdp_Pointer_Set;
    rdp_pointer.SetNull = rdp_Pointer_SetNull;
    rdp_pointer.SetDefault = rdp_Pointer_SetDefault;
    rdp_pointer.SetPosition = rdp_Pointer_SetPosition;

    graphics_register_pointer(instance->context->graphics, &rdp_pointer);

    [conn notifyConnected];
    return TRUE;
}

static BOOL rdp_Pointer_New(rdpContext *context, rdpPointer *pointer)
{
    rdpChickenPointer *cPtr = (rdpChickenPointer *)pointer;
    if (!pointer || pointer->width == 0 || pointer->height == 0)
        return TRUE;

    size_t dataSize = (size_t)pointer->width * pointer->height * 4;
    BYTE *cursor_data = (BYTE *)malloc(dataSize);
    if (!cursor_data)
        return FALSE;

    UINT32 format = PIXEL_FORMAT_RGBA32;
    if (!freerdp_image_copy_from_pointer_data(cursor_data, format, 0, 0, 0, pointer->width,
                                              pointer->height, pointer->xorMaskData,
                                              pointer->lengthXorMask, pointer->andMaskData,
                                              pointer->lengthAndMask, pointer->xorBpp, NULL))
    {
        free(cursor_data);
        return FALSE;
    }

    NSBitmapImageRep *bmiRep = [[NSBitmapImageRep alloc]
        initWithBitmapDataPlanes:NULL
                      pixelsWide:pointer->width
                      pixelsHigh:pointer->height
                   bitsPerSample:8
                 samplesPerPixel:4
                        hasAlpha:YES
                        isPlanar:NO
                  colorSpaceName:NSDeviceRGBColorSpace
                    bitmapFormat:0
                     bytesPerRow:pointer->width * 4
                    bitsPerPixel:32];

    if (bmiRep)
    {
        memcpy([bmiRep bitmapData], cursor_data, dataSize);
        free(cursor_data);

        NSImage *image = [[NSImage alloc] initWithSize:NSMakeSize(pointer->width, pointer->height)];
        [image addRepresentation:bmiRep];

        NSPoint hotSpot = NSMakePoint(pointer->xPos, pointer->yPos);
        NSCursor *cursor = [[NSCursor alloc] initWithImage:image hotSpot:hotSpot];
        cPtr->cursor = (__bridge_retained void *)cursor;
    }
    else
    {
        free(cursor_data);
    }

    return TRUE;
}

static void rdp_Pointer_Free(rdpContext *context, rdpPointer *pointer)
{
    rdpChickenPointer *cPtr = (rdpChickenPointer *)pointer;
    if (cPtr && cPtr->cursor)
    {
        NSCursor *cursor = (__bridge_transfer NSCursor *)cPtr->cursor;
        (void)cursor;
        cPtr->cursor = NULL;
    }
}

static BOOL rdp_Pointer_Set(rdpContext *context, rdpPointer *pointer)
{
    rdpChickenContext *c = (rdpChickenContext *)context;
    if (!c || !c->connection) return TRUE;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    rdpChickenPointer *cPtr = (rdpChickenPointer *)pointer;
    if (!cPtr || !cPtr->cursor) return TRUE;
    [conn notifyServerCursor:(__bridge NSCursor *)cPtr->cursor];
    return TRUE;
}

static BOOL rdp_Pointer_SetDefault(rdpContext *context)
{
    rdpChickenContext *c = (rdpChickenContext *)context;
    if (!c || !c->connection) return TRUE;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    [conn notifyServerCursor:[NSCursor arrowCursor]];
    return TRUE;
}

static BOOL rdp_Pointer_SetNull(rdpContext *context)
{
    rdpChickenContext *c = (rdpChickenContext *)context;
    if (!c || !c->connection) return TRUE;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    [conn notifyServerCursor:nil];
    return TRUE;
}

static BOOL rdp_Pointer_SetPosition(rdpContext *context, UINT32 x, UINT32 y)
{
    return TRUE;
}

static void rdp_PostDisconnect(freerdp *instance)
{
    if (instance && instance->context)
    {
        rdpChickenContext *c = (rdpChickenContext *)instance->context;
        if (c->connection)
        {
            RDPConnection *conn = (__bridge RDPConnection *)c->connection;
            [conn clearFrameBuffer];
        }
    }
    gdi_free(instance);
}

static BOOL rdp_DesktopResize(rdpContext *context)
{
    rdpChickenContext *c = (rdpChickenContext *)context;
    rdpSettings *settings = context->settings;
    UINT32 width = freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth);
    UINT32 height = freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight);

    NSLog(@"[RDPConnection] DesktopResize callback: resizing GDI to %ux%u", width, height);

    if (context->gdi)
    {
        RDPConnection *conn = (__bridge RDPConnection *)c->connection;
        [conn clearFrameBuffer];
        if (!gdi_resize(context->gdi, width, height))
        {
            NSLog(@"[RDPConnection] gdi_resize failed for %ux%u!", width, height);
            return FALSE;
        }
        [conn updateFrameBufferSize:NSMakeSize(width, height)
                             buffer:context->gdi->primary_buffer
                             stride:context->gdi->stride];
        [conn notifyDesktopResize:NSMakeSize(width, height)];
    }
    return TRUE;
}

static int rdp_VerifyX509Certificate(freerdp *instance, const BYTE *data, size_t length,
                                     const char *hostname, UINT16 port, DWORD flags)
{
    rdpChickenContext *c = (rdpChickenContext *)instance->context;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    return [conn verifyX509CertificateData:data
                                     length:length
                                       host:hostname
                                       port:port
                                      flags:flags];
}

static BOOL rdp_AuthenticateEx(freerdp *instance, char **username, char **password,
                               char **domain, rdp_auth_reason reason)
{
    NSLog(@"[RDPConnection] AuthenticateEx callback (reason=%u)", reason);
    rdpChickenContext *c = (rdpChickenContext *)instance->context;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    return [conn handleAuthenticateUser:username password:password domain:domain reason:reason];
}

static void rdp_OnChannelConnected(void *context, const ChannelConnectedEventArgs *e)
{
    rdpChickenContext *c = (rdpChickenContext *)context;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    if (e && e->name)
    {
        [conn _noteChannelConnected:e->name];
    }
    [conn handleChannelConnected:e->name pInterface:e->pInterface];
    freerdp_client_OnChannelConnectedEventHandler(context, e);
    if (e && e->name && strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0 && e->pInterface)
    {
        [conn attachGraphicsPipelinePacing:(RdpgfxClientContext *)e->pInterface];
    }
}

static void rdp_OnChannelDisconnected(void *context, const ChannelDisconnectedEventArgs *e)
{
    rdpChickenContext *c = (rdpChickenContext *)context;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    if (e && e->name)
    {
        [conn _noteChannelDisconnected:e->name];
    }
    if (e && e->name && strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0)
    {
        [conn detachGraphicsPipelinePacing];
    }
    [conn handleChannelDisconnected:e->name];
    freerdp_client_OnChannelDisconnectedEventHandler(context, e);
}

static UINT rdp_disp_DisplayControlCaps(DispClientContext *disp, UINT32 MaxNumMonitors,
                                        UINT32 MaxMonitorAreaFactorA, UINT32 MaxMonitorAreaFactorB)
{
    NSLog(@"[RDPConnection] DisplayControlCaps received: maxMonitors=%u", MaxNumMonitors);
    rdpChickenContext *c = (rdpChickenContext *)disp->custom;
    if (c && c->connection)
    {
        RDPConnection *conn = (__bridge RDPConnection *)c->connection;
        conn->dispReady = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [conn checkAndRequestDesktopResizeIfNeeded];
        });
    }
    return CHANNEL_RC_OK;
}

static UINT rdp_cliprdr_ServerCapabilities(CliprdrClientContext *cliprdr, const CLIPRDR_CAPABILITIES *capabilities)
{
    return CHANNEL_RC_OK;
}

static UINT rdp_cliprdr_MonitorReady(CliprdrClientContext *cliprdr, const CLIPRDR_MONITOR_READY *monitorReady)
{
    NSLog(@"[RDPConnection] cliprdr MonitorReady received from server");
    rdpChickenContext *c = (rdpChickenContext *)cliprdr->custom;
    RDPConnection *conn = (c && c->connection) ? (__bridge RDPConnection *)c->connection : nil;
    if (conn)
    {
        conn->cliprdrReady = YES;
    }

    CLIPRDR_GENERAL_CAPABILITY_SET generalCaps;
    CLIPRDR_CAPABILITIES caps;
    ZeroMemory(&generalCaps, sizeof(generalCaps));
    generalCaps.capabilitySetType = CB_CAPSTYPE_GENERAL;
    generalCaps.capabilitySetLength = 12;
    generalCaps.version = CB_CAPS_VERSION_2;
    generalCaps.generalFlags = CB_USE_LONG_FORMAT_NAMES;

    ZeroMemory(&caps, sizeof(caps));
    caps.cCapabilitiesSets = 1;
    caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&generalCaps;
    cliprdr->ClientCapabilities(cliprdr, &caps);

    if (conn)
    {
        dispatch_async(dispatch_get_main_queue(), ^{
            [conn handleMonitorReadyPasteboardSync];
        });
    }

    return CHANNEL_RC_OK;
}

static UINT rdp_cliprdr_ServerFormatList(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_LIST *formatList)
{
    rdpChickenContext *c = (rdpChickenContext *)cliprdr->custom;
    if (!c) c = (rdpChickenContext *)cliprdr->rdpcontext;
    if (c && c->connection)
    {
        RDPConnection *conn = (__bridge RDPConnection *)c->connection;
        [conn handleServerFormatList:formatList cliprdr:cliprdr];
        return CHANNEL_RC_OK;
    }

    CLIPRDR_FORMAT_LIST_RESPONSE resp;
    ZeroMemory(&resp, sizeof(resp));
    resp.common.msgFlags = CB_RESPONSE_OK;
    cliprdr->ClientFormatListResponse(cliprdr, &resp);
    return CHANNEL_RC_OK;
}

static UINT rdp_cliprdr_ServerFormatListResponse(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_LIST_RESPONSE *formatListResponse)
{
    rdpChickenContext *c = (rdpChickenContext *)cliprdr->custom;
    if (!c) c = (rdpChickenContext *)cliprdr->rdpcontext;
    if (c && c->connection)
    {
        RDPConnection *conn = (__bridge RDPConnection *)c->connection;
        dispatch_async(dispatch_get_main_queue(), ^{
            [conn triggerPendingAutoPasteIfNeeded];
        });
    }
    return CHANNEL_RC_OK;
}

static UINT rdp_cliprdr_ServerFormatDataRequest(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_DATA_REQUEST *formatDataRequest)
{
    rdpChickenContext *c = (rdpChickenContext *)cliprdr->custom;
    if (!c) c = (rdpChickenContext *)cliprdr->rdpcontext;
    if (!c || !c->connection) return CHANNEL_RC_OK;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;

    CLIPRDR_FORMAT_DATA_RESPONSE resp;
    ZeroMemory(&resp, sizeof(resp));

    NSData *data = [conn clipboardDataForRequestedFormatId:formatDataRequest->requestedFormatId];
    if (data && [data length] > 0)
    {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = (UINT32)[data length];
        resp.requestedFormatData = (const BYTE *)[data bytes];
        return cliprdr->ClientFormatDataResponse(cliprdr, &resp);
    }

    resp.common.msgFlags = CB_RESPONSE_FAIL;
    return cliprdr->ClientFormatDataResponse(cliprdr, &resp);
}

static UINT rdp_cliprdr_ServerFormatDataResponse(CliprdrClientContext *cliprdr, const CLIPRDR_FORMAT_DATA_RESPONSE *formatDataResponse)
{
    rdpChickenContext *c = (rdpChickenContext *)cliprdr->custom;
    if (!c) c = (rdpChickenContext *)cliprdr->rdpcontext;
    if (!c || !c->connection) return CHANNEL_RC_OK;
    RDPConnection *conn = (__bridge RDPConnection *)c->connection;
    [conn handleServerFormatDataResponse:formatDataResponse cliprdr:cliprdr];
    return CHANNEL_RC_OK;
}
