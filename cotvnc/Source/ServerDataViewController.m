//
//  ServerDataViewController.m
//  Chicken of the VNC
//
//  Created by Jared McIntyre on Sun May 1 2004.
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License
// along with this program; if not, write to the Free Software
// Foundation, Inc., 59 Temple Place, Suite 330, Boston, MA  02111-1307  USA
//


#import "ServerDataViewController.h"
#import "AppDelegate.h"
#import "ConnectionWaiter.h"
#import "IServerData.h"
#import "KeyEquivalentManager.h"
#import "ProfileDataManager.h"
#import "ProfileManager.h"
#import "ProtectedSecret.h"
#import "RFBConnectionManager.h"
#import "ServerBase.h"
#import "ServerDataManager.h"
#import "ServerStandAlone.h"
#import "ServerFromPrefs.h"
#import "Session.h"
#import "SshWaiter.h"

#define DISPLAY_MAX 50 // numbers >= this are interpreted as a port

@implementation ServerDataViewController

- (id)init
{
	if (self = [super init])
	{
		NSArray *tlo = nil;
		[NSBundle.mainBundle loadNibNamed:@"ServerDisplay" owner:self topLevelObjects:&tlo];
		for (id obj in tlo) {
			if ([obj isKindOfClass:[NSWindow class]])
				[(NSWindow *)obj setReleasedWhenClosed:NO];
		}
		topLevelObjects = tlo;
		
		selfTerminate = NO;
		removedSaveCheckbox = NO;
		
		[connectIndicatorText setStringValue:@""];
		[box setTransparent:YES];

        connectionWaiter = nil;
		
		[self loadProfileIntoView];
		
		[shortcutRecorder setDelegate:self];
		[useShortcut setTitle:NSLocalizedString(@"ConnectionShortcutLabel", nil)];
		[shortcutConflictLabel setHidden:YES];
		[shortcutConflictLabel setStringValue:@""];
		[self applyStaticTooltips];
		[self layoutForProtocol:RemoteProtocolARD];
		
		NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
		[nc addObserver:self
		       selector:@selector(updateProfileView:)
		           name:ProfileListChangeMsg
		         object:(id)[ProfileDataManager sharedInstance]];
		[nc addObserver:self
		       selector:@selector(shortcutEnvironmentChanged:)
		           name:ServerShortcutChangeMsg
		         object:nil];
		[nc addObserver:self
		       selector:@selector(shortcutEnvironmentChanged:)
		           name:ServerListChangeMsg
		         object:nil];
		[nc addObserver:self
		       selector:@selector(shortcutEnvironmentChanged:)
		           name:KeyEquivalentsDidChangeNotification
		         object:nil];
	}
	
	return self;
}

- (id)initWithServer:(id<IServerData>)server
{
	if (self = [self init])
	{
		[self setServer:server];
	}
	
	return self;
}

static NSMutableSet *sSelfTerminatingControllers = nil;

- (id)initWithReleaseOnCloseOrConnect
{
	if (self = [self init])
	{
		selfTerminate = YES;
		if (!sSelfTerminatingControllers)
			sSelfTerminatingControllers = [[NSMutableSet alloc] init];
		[sSelfTerminatingControllers addObject:self];
		
		[[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(windowClose:)
                                                     name:NSWindowWillCloseNotification
                                                   object:(id)[self window]];
	}
	
	return self;
}

- (void)dealloc
{
    [connectionWaiter cancel];
	[[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)setServer:(id<IServerData>)server
{
	if( nil != mServer )
	{
		[[NSNotificationCenter defaultCenter] removeObserver:self
														name:ServerChangeMsg
													  object:(id)mServer];
	}
	
	mServer = server;
    hostAutoFilledLocalhost = NO;
	[[NSNotificationCenter defaultCenter] addObserver:self
											 selector:@selector(updateView:)
												 name:ServerChangeMsg
											   object:(id)mServer];
	
	[self updateView:nil];
}
	
- (RemoteProtocol)selectedProtocol
{
    NSMenuItem *item = [protocolControl selectedItem];
    if (item) {
        return (RemoteProtocol)[item tag];
    }
    return RemoteProtocolARD;
}

- (void)applyStaticTooltips
{
    for (NSMenuItem *item in [protocolControl itemArray]) {
        NSInteger tag = [item tag];
        if (tag == RemoteProtocolARD) {
            [item setTitle:NSLocalizedString(@"ProtocolMenuARD", nil)];
            [item setToolTip:NSLocalizedString(@"ConnTip_ProtocolARD", nil)];
        } else if (tag == RemoteProtocolRDP) {
            [item setTitle:NSLocalizedString(@"ProtocolMenuRDP", nil)];
            [item setToolTip:NSLocalizedString(@"ConnTip_ProtocolRDP", nil)];
        } else if (tag == RemoteProtocolVNC) {
            [item setTitle:NSLocalizedString(@"ProtocolMenuVNC", nil)];
            [item setToolTip:NSLocalizedString(@"ConnTip_ProtocolVNC", nil)];
        }
    }
    NSString *protoTip = NSLocalizedString(@"ConnTip_ProtocolLabel", nil);
    [protocolControl setToolTip:protoTip];
    [protocolLabel setToolTip:protoTip];

    NSString *displayTip = NSLocalizedString(@"ConnTip_Display", nil);
    [display setToolTip:displayTip];
    [displayLabel setToolTip:displayTip];

    [rememberPwd setToolTip:NSLocalizedString(@"ConnTip_RememberPassword", nil)];

    NSString *qualityTip = NSLocalizedString(@"ConnTip_Quality", nil);
    [ardQualityPopup setToolTip:qualityTip];
    [ardQualityLabel setToolTip:qualityTip];

    [viewOnly setToolTip:NSLocalizedString(@"ConnTip_ViewOnly", nil)];
    [shared setToolTip:NSLocalizedString(@"ConnTip_Shared", nil)];
    [fullscreen setToolTip:NSLocalizedString(@"ConnTip_Fullscreen", nil)];
    [useAllScreens setToolTip:NSLocalizedString(@"ConnTip_UseAllScreens", nil)];
    [useRetina setToolTip:NSLocalizedString(@"ConnTip_UseRetina", nil)];

    NSString *rdpScaleTip = NSLocalizedString(@"ConnTip_RDPScale", nil);
    [rdpScalePopup setToolTip:rdpScaleTip];
    [rdpScaleLabel setToolTip:rdpScaleTip];

    NSString *ardDisplayTip = NSLocalizedString(@"ConnTip_ARDDisplayMode", nil);
    [ardDisplayPopup setToolTip:ardDisplayTip];
    [ardDisplayLabel setToolTip:ardDisplayTip];

    [useSshTunnel setToolTip:NSLocalizedString(@"ConnTip_UseSSHTunnel", nil)];

    NSString *sshHostTip = NSLocalizedString(@"ConnTip_SSHHost", nil);
    [sshHost setToolTip:sshHostTip];
    [sshHostLabel setToolTip:sshHostTip];

    [useShortcut setToolTip:NSLocalizedString(@"ConnTip_Shortcut", nil)];
    [shortcutRecorder setToolTip:NSLocalizedString(@"ConnTip_ShortcutRecorder", nil)];
    [save setToolTip:NSLocalizedString(@"ConnTip_SaveServer", nil)];
    [connectBtn setToolTip:NSLocalizedString(@"ConnTip_Connect", nil)];
}

- (void)applyProtocolTooltips:(RemoteProtocol)proto
{
    NSString *hostTip = (proto == RemoteProtocolARD)
        ? NSLocalizedString(@"ConnTip_HostARD", nil)
        : (proto == RemoteProtocolRDP
            ? NSLocalizedString(@"ConnTip_HostRDP", nil)
            : NSLocalizedString(@"ConnTip_HostVNC", nil));
    [hostName setToolTip:hostTip];
    [hostLabel setToolTip:hostTip];

    NSString *userTip = (proto == RemoteProtocolARD)
        ? NSLocalizedString(@"ConnTip_UsernameARD", nil)
        : NSLocalizedString(@"ConnTip_UsernameRDP", nil);
    [username setToolTip:userTip];
    [usernameLabel setToolTip:userTip];

    NSString *pwdTip = (proto == RemoteProtocolARD)
        ? NSLocalizedString(@"ConnTip_PasswordARD", nil)
        : (proto == RemoteProtocolRDP
            ? NSLocalizedString(@"ConnTip_PasswordRDP", nil)
            : NSLocalizedString(@"ConnTip_PasswordVNC", nil));
    [password setToolTip:pwdTip];
    [passwordLabel setToolTip:pwdTip];

    NSString *profileTip = (proto == RemoteProtocolRDP)
        ? NSLocalizedString(@"ConnTip_ProfileRDP", nil)
        : NSLocalizedString(@"ConnTip_ProfileRFB", nil);
    [profilePopup setToolTip:profileTip];
    [profileLabel setToolTip:profileTip];
}

- (void)layoutForProtocol:(RemoteProtocol)proto
{
    [self applyProtocolTooltips:proto];
    BOOL isVNC = (proto == RemoteProtocolVNC);
    BOOL isARD = (proto == RemoteProtocolARD);
    BOOL isRDP = (proto == RemoteProtocolRDP);

    [display setHidden:!isVNC];
    [displayLabel setHidden:!isVNC];
    [displayDescription setHidden:!isVNC];
    [username setHidden:isVNC];
    [usernameLabel setHidden:isVNC];
    [shared setHidden:!isVNC];
    [viewOnly setHidden:isRDP];

    [useAllScreens setHidden:!isRDP];
    [useRetina setHidden:!isRDP];
    [rdpScaleLabel setHidden:!isRDP];
    [rdpScalePopup setHidden:!isRDP];

    [ardDisplayLabel setHidden:!isARD];
    [ardDisplayPopup setHidden:!isARD];
    BOOL showQuality = (isARD || isVNC);
    [ardQualityLabel setHidden:!showQuality];
    [ardQualityPopup setHidden:!showQuality];

    NSTextField *leftLabels[] = {
        protocolLabel, hostLabel, displayLabel, usernameLabel,
        passwordLabel, profileLabel, ardQualityLabel, ardDisplayLabel, sshHostLabel
    };
    CGFloat maxLabelW = 0.0;
    for (size_t i = 0; i < sizeof(leftLabels) / sizeof(leftLabels[0]); i++) {
        NSTextField *lbl = leftLabels[i];
        if (!lbl || [lbl isHidden]) {
            continue;
        }
        NSFont *font = [lbl font] ?: [NSFont systemFontOfSize:[NSFont systemFontSize]];
        NSString *title = [lbl stringValue] ?: @"";
        CGFloat w = ceil([title sizeWithAttributes:@{ NSFontAttributeName: font }].width);
        if (w > maxLabelW) {
            maxLabelW = w;
        }
    }
    CGFloat labelW = MIN(126.0, MAX(64.0, maxLabelW + 6.0));
    CGFloat contentW = box ? [[box contentView] frame].size.width : 386.0;
    CGFloat rightEdge = contentW - 6.0;
    CGFloat ctrlX = 4.0 + labelW + 6.0;
    CGFloat fieldW = rightEdge - ctrlX;

    NSRect f;
#define SET_POS(v, yVal) do { if (v) { f = [v frame]; f.origin.y = (yVal); [v setFrame:f]; } } while(0)
#define SET_RECT_XWY(v, xVal, wVal, yVal) do { if (v) { f = [v frame]; f.origin.x = (xVal); f.size.width = (wVal); f.origin.y = (yVal); [v setFrame:f]; } } while(0)
#define SET_POS_XY(v, xVal, yVal) do { if (v) { f = [v frame]; f.origin.x = (xVal); f.origin.y = (yVal); [v setFrame:f]; } } while(0)

    for (size_t i = 0; i < sizeof(leftLabels) / sizeof(leftLabels[0]); i++) {
        NSTextField *lbl = leftLabels[i];
        if (lbl) {
            f = [lbl frame];
            f.origin.x = 4.0;
            f.size.width = labelW;
            [lbl setFrame:f];
        }
    }

    SET_RECT_XWY(protocolControl, ctrlX - 3.0, fieldW + 6.0, 415);
    SET_POS(protocolLabel, 419);
    SET_RECT_XWY(hostName, ctrlX, fieldW, 385);
    SET_POS(hostLabel, 387);
    SET_RECT_XWY(username, ctrlX, fieldW, 351);
    SET_POS(usernameLabel, 353);
    SET_POS_XY(display, ctrlX, 351);
    SET_POS(displayLabel, 347);
    SET_RECT_XWY(displayDescription, ctrlX + 66.0, MAX(80.0, rightEdge - (ctrlX + 66.0) + 2.0), 354);
    SET_RECT_XWY(password, ctrlX, fieldW, 321);
    SET_POS(passwordLabel, 324);
    SET_RECT_XWY(rememberPwd, ctrlX - 2.0, fieldW + 4.0, 297);
    [self _syncQualityPopupItemsForProtocol:proto];
    SET_RECT_XWY(profilePopup, ctrlX - 3.0, fieldW + 6.0, 267);
    SET_POS(profileLabel, 274);
    SET_RECT_XWY(viewOnly, ctrlX - 2.0, fieldW + 4.0, 239);
    SET_RECT_XWY(shared, ctrlX - 2.0, fieldW + 4.0, 218);
    SET_RECT_XWY(fullscreen, ctrlX - 2.0, fieldW + 4.0, isVNC ? 196 : (isARD ? 218 : 235));
    SET_RECT_XWY(useAllScreens, ctrlX + 16.0, fieldW - 14.0, 214);
    SET_RECT_XWY(useRetina, ctrlX - 2.0, fieldW + 4.0, 192);
    SET_POS_XY(rdpScaleLabel, ctrlX + 14.0, 170);
    SET_POS_XY(rdpScalePopup, ctrlX + 94.0, 165);
    SET_POS(ardDisplayLabel, 190);
    SET_RECT_XWY(ardDisplayPopup, ctrlX - 3.0, fieldW + 6.0, 185);
    SET_POS(ardQualityLabel, isVNC ? 168 : 160);
    SET_RECT_XWY(ardQualityPopup, ctrlX - 3.0, fieldW + 6.0, isVNC ? 163 : 155);
    SET_RECT_XWY(useSshTunnel, ctrlX - 2.0, fieldW + 4.0, 128);
    SET_RECT_XWY(sshHost, ctrlX, fieldW, 100);
    SET_POS(sshHostLabel, 105);
    CGFloat recorderW = 126.0;
    CGFloat recorderX = rightEdge - recorderW;
    SET_RECT_XWY(useShortcut, ctrlX - 2.0, MAX(80.0, recorderX - 4.0 - (ctrlX - 2.0)), 72);
    SET_RECT_XWY(shortcutRecorder, recorderX, recorderW, 70);
    SET_RECT_XWY(shortcutConflictLabel, ctrlX, fieldW, 52);
#undef SET_POS_XY
#undef SET_RECT_XWY
#undef SET_POS

    [hostName setNextKeyView: isVNC ? display : username];
    [display setNextKeyView: password];
    [username setNextKeyView: password];
    [password setNextKeyView: rememberPwd];
    [rememberPwd setNextKeyView: profilePopup];
    [profilePopup setNextKeyView: isRDP ? (NSView *)fullscreen : (NSView *)viewOnly];
    [viewOnly setNextKeyView: isVNC ? shared : fullscreen];
    [shared setNextKeyView: fullscreen];
    if (isRDP) {
        if ([mServer fullscreen]) {
            [fullscreen setNextKeyView: useAllScreens];
            [useAllScreens setNextKeyView: useRetina];
        } else {
            [fullscreen setNextKeyView: useRetina];
        }
        if ([mServer useRetina]) {
            [useRetina setNextKeyView: rdpScalePopup];
            [rdpScalePopup setNextKeyView: useSshTunnel];
        } else {
            [useRetina setNextKeyView: useSshTunnel];
        }
    } else if (isARD) {
        if (![mServer viewOnly]) {
            [fullscreen setNextKeyView: ardDisplayPopup];
            [ardDisplayPopup setNextKeyView: ardQualityPopup];
        } else {
            [fullscreen setNextKeyView: ardQualityPopup];
        }
        [ardQualityPopup setNextKeyView: useSshTunnel];
    } else {
        [fullscreen setNextKeyView: ardQualityPopup];
        [ardQualityPopup setNextKeyView: useSshTunnel];
    }
    [useSshTunnel setNextKeyView: [useSshTunnel state] ? sshHost : useShortcut];
    [sshHost setNextKeyView: useShortcut];
    [useShortcut setNextKeyView: [useShortcut state] ? (NSView *)shortcutRecorder : (NSView *)connectBtn];
    [shortcutRecorder setNextKeyView: connectBtn];
}

- (void)updateView:(id)notification
{	
	// Set properties in dialog box
    if (mServer != nil)
	{
        RemoteProtocol proto = [mServer remoteProtocol];
        if (![protocolControl selectItemWithTag:(NSInteger)proto]) {
            [protocolControl selectItemWithTag:(NSInteger)RemoteProtocolARD];
        }
        [self layoutForProtocol:proto];

        [protocolControl setEnabled: YES];
        [username setEnabled: (proto != RemoteProtocolVNC)];
		[hostName setEnabled: YES];
		[password setEnabled: YES];
		[shared setEnabled: (proto == RemoteProtocolVNC)];
		[profilePopup setEnabled: YES];

        int port = [mServer port];
        NSString *str = nil;

        if( NO == removedSaveCheckbox && NO == [mServer respondsToSelector:@selector(setAddToServerListOnConnect:)] )
		{
            [self setSaveCheckboxIsVisible: NO];
		}
		
        if (proto == RemoteProtocolRDP || proto == RemoteProtocolARD) {
            int defaultPort = (proto == RemoteProtocolRDP) ? 3389 : PORT_BASE;
            if (port > 0 && port != defaultPort) {
                NSString *host = [mServer host] ? [mServer host] : @"";
                NSRange colon = [host rangeOfString:@":"];
                NSString *fmt = colon.location == NSNotFound ? @"%@:%d" : @"[%@]:%d";
                [hostName setStringValue:[NSString stringWithFormat:fmt, host, port]];
            } else {
                [hostName setStringValue:[mServer host] ? [mServer host] : @""];
            }
            [display setStringValue:@""];
            [displayDescription setStringValue:@""];
        } else {
            if (port >= 0 && port < DISPLAY_MAX) {
                // Low port numbers have to be encoded as host:port so they won't be
                // interpreted as display numbers
                NSString *host = [mServer host] ? [mServer host] : @"";
                NSRange  colon = [host rangeOfString:@":"];
                NSString *fmt;
                NSString *hostAndPort;

                fmt = colon.location == NSNotFound ? @"%@:%d" : @"[%@]:%d";
                hostAndPort = [NSString stringWithFormat:fmt, host, port];
                [hostName setStringValue:hostAndPort];
                [display setStringValue:@" "];
                [display setEnabled:NO];
                str = [NSString stringWithFormat:NSLocalizedString(@"PortNum", nil),
                        port];
            } else {
                [hostName setStringValue:[mServer host] ? [mServer host] : @""];
                if (port < 0) { // port is not yet known for Rendezvous servers
                    [display setStringValue:@" "];
                    str = @"";
                } else if (port >= PORT_BASE && port < PORT_BASE + DISPLAY_MAX) {
                    NSString    *fmt = NSLocalizedString(@"DisplayIsPort", nil);

                    [display setIntValue:port - PORT_BASE];
                    str = [NSString stringWithFormat:fmt, port - PORT_BASE, port];
                } else {
                    [display setIntValue:port];
                    str = [NSString stringWithFormat:NSLocalizedString(@"PortNum", nil),
                            port];
                }
                [display setEnabled:[mServer doYouSupport:EDIT_PORT]];
            }
            [displayDescription setStringValue:str];
        }

        [username setStringValue:[mServer username] ? [mServer username] : @""];

        BOOL remembersPassword = [mServer rememberPassword];
        [rememberPwd setIntValue:remembersPassword];
        if (remembersPassword) {
            // Never read Keychain passwords into NSSecureTextField on selection;
            // show a placeholder instead and fetch on-demand when connecting.
            [password setStringValue:@""];
            BOOL hasSaved = [mServer respondsToSelector:@selector(hasSavedKeychainPassword)]
                ? [mServer hasSavedKeychainPassword]
                : YES;
            [[password cell] setPlaceholderString:hasSaved
                ? NSLocalizedString(@"SavedInKeychainPlaceholder", nil)
                : @""];
        } else {
            [[password cell] setPlaceholderString:@""];
            ProtectedSecret *pwdSecret = [mServer passwordSecret];
            if (pwdSecret && ![pwdSecret isEmpty]) {
                [pwdSecret withString:^(NSString *plaintext) {
                    [self->password setStringValue:plaintext];
                }];
            } else {
                [password setStringValue:@""];
            }
        }
        [shared setIntValue:[mServer shared]];

		[viewOnly setIntValue:[mServer viewOnly]];
		[fullscreen setIntValue:[mServer fullscreen]];
		[useAllScreens setIntValue:[mServer useAllScreens]];
		[useRetina setIntValue:[mServer useRetina]];
		if (![rdpScalePopup selectItemWithTag:[mServer rdpScaleFactor]]) {
			[rdpScalePopup selectItemWithTag:0];
		}
		if (![ardDisplayPopup selectItemWithTag:[mServer ardDisplayMode]]) {
			[ardDisplayPopup selectItemWithTag:ARDDisplayModePhysical];
		}
		[self _syncQualityPopupItemsForProtocol:proto];
		if (![ardQualityPopup selectItemWithTag:[mServer ardQualityMode]]) {
			[ardQualityPopup selectItemWithTag:0];
		}
		[self setProfilePopupToProfile: [mServer profile]];
        if ([mServer sshHost] == nil) {
            [useSshTunnel setIntValue:NO];
            [sshHost setStringValue:@""];
        } else {
            [useSshTunnel setIntValue:YES];
            [sshHost setStringValue:[mServer sshString]];
        }
		
		[hostName    setEnabled: [mServer doYouSupport:EDIT_ADDRESS]];
		[password    setEnabled: [mServer doYouSupport:EDIT_PASSWORD]];
		[rememberPwd setEnabled: [mServer respondsToSelector:@selector(setRememberPassword:)]];
        [useSshTunnel setEnabled: YES];
        [sshHost     setEnabled: [mServer sshHost] != nil];
		[connectBtn  setEnabled: [mServer doYouSupport:CONNECT]];

        [viewOnly setEnabled:(proto != RemoteProtocolRDP)];
        [fullscreen setEnabled: YES];
        [useAllScreens setEnabled:(proto == RemoteProtocolRDP && [mServer fullscreen])];
        [useRetina setEnabled:(proto == RemoteProtocolRDP)];
        [rdpScaleLabel setEnabled:(proto == RemoteProtocolRDP && [mServer useRetina])];
        [rdpScalePopup setEnabled:(proto == RemoteProtocolRDP && [mServer useRetina])];

        BOOL ardInteractive = (proto == RemoteProtocolARD && ![mServer viewOnly]);
        [ardDisplayLabel setEnabled:ardInteractive];
        [ardDisplayPopup setEnabled:ardInteractive];
        BOOL supportsQuality = (proto == RemoteProtocolARD || proto == RemoteProtocolVNC);
        [ardQualityLabel setEnabled:supportsQuality];
        [ardQualityPopup setEnabled:supportsQuality];

        BOOL canConfigureShortcut = removedSaveCheckbox || ([save state] == NSControlStateValueOn);
        BOOL scEnabled = [mServer shortcutEnabled];
        [useShortcut setState:(scEnabled ? NSControlStateValueOn : NSControlStateValueOff)];
        [useShortcut setEnabled:canConfigureShortcut];
        [shortcutRecorder setShortcutCharacters:[mServer shortcutCharacters] modifiers:[mServer shortcutModifiers]];
        [shortcutRecorder setEnabled:(canConfigureShortcut && scEnabled)];
        [self refreshShortcutConflictState];

    }
	else
	{
        [protocolControl setEnabled: NO];
        [username setEnabled: NO];
		[hostName setEnabled: NO];
		[password setEnabled: NO];
		[rememberPwd setEnabled: NO];
		[display setEnabled: NO];
		[shared setEnabled: NO];
		[fullscreen setEnabled: NO];
		[useAllScreens setEnabled: NO];
		[useRetina setEnabled: NO];
		[rdpScaleLabel setEnabled: NO];
		[rdpScalePopup setEnabled: NO];
		[ardDisplayLabel setEnabled: NO];
		[ardDisplayPopup setEnabled: NO];
		[ardQualityLabel setEnabled: NO];
		[ardQualityPopup setEnabled: NO];
		[profilePopup setEnabled: NO];
		[connectBtn setEnabled: NO];
        [useSshTunnel setEnabled: NO];
        [sshHost setEnabled: NO];
        [useShortcut setEnabled: NO];
        [shortcutRecorder setEnabled: NO];

        [username setStringValue:@""];
		[hostName setStringValue:@""];
		[password setStringValue:@""];
		[[password cell] setPlaceholderString:@""];
		[rememberPwd setIntValue:0];
		[display setStringValue:@""];
		[shared setIntValue:0];
		[fullscreen setIntValue:0];
		[useAllScreens setIntValue:0];
		[useRetina setIntValue:0];
		[rdpScalePopup selectItemWithTag:0];
		[ardDisplayPopup selectItemWithTag:ARDDisplayModePhysical];
		[ardQualityPopup selectItemWithTag:0];

		[viewOnly setIntValue:0];
        [useSshTunnel setIntValue:0];
        [sshHost setStringValue:@""];
        [useShortcut setState:NSControlStateValueOff];
        [shortcutRecorder setShortcutCharacters:nil modifiers:0];
        [shortcutRecorder setHasConflict:NO];
        [shortcutConflictLabel setHidden:YES];
        [shortcutConflictLabel setStringValue:@""];
		[self setProfilePopupToProfile: nil];

        [displayDescription setStringValue:@""];
	}
	[self refreshConnectionState];
}

- (void)refreshConnectionState
{
    if ([self isConnecting] || !connectBtn) {
        return;
    }

    Session *existingSession = mServer ? [[RFBConnectionManager sharedManager] activeSessionForServer:mServer] : nil;
    NSString *title = existingSession ? NSLocalizedString(@"ShowWindow", nil) : NSLocalizedString(@"Connect", nil);
    NSString *tooltip = existingSession ? NSLocalizedString(@"ConnTip_ShowWindow", nil) : NSLocalizedString(@"ConnTip_Connect", nil);
    [connectBtn setTitle:title];
    [connectBtn setToolTip:tooltip];

    NSRect frame = [connectBtn frame];
    CGFloat rightEdge = NSMaxX(frame);
    CGFloat fitW = ceil([connectBtn fittingSize].width);
    CGFloat newW = MAX(120.0, MIN(170.0, fitW));
    if (fabs(newW - frame.size.width) > 0.5) {
        frame.origin.x = rightEdge - newW;
        frame.size.width = newW;
        [connectBtn setFrame:frame];
    }
}

- (void)shortcutEnvironmentChanged:(NSNotification *)notification
{
    [self refreshShortcutConflictState];
}

- (void)refreshShortcutConflictState
{
    if (!mServer) {
        [shortcutRecorder setHasConflict:NO];
        [shortcutConflictLabel setHidden:YES];
        [shortcutConflictLabel setStringValue:@""];
        return;
    }

    NSString *conflict = [[ServerDataManager sharedInstance] conflictDescriptionForServer:mServer];
    [shortcutRecorder setHasConflict:(conflict != nil)];
    if (conflict) {
        [shortcutConflictLabel setStringValue:conflict];
        [shortcutConflictLabel setToolTip:conflict];
        [shortcutConflictLabel setHidden:NO];
        [shortcutRecorder setToolTip:conflict];
    } else {
        [shortcutConflictLabel setHidden:YES];
        [shortcutConflictLabel setStringValue:@""];
        [shortcutRecorder setToolTip:NSLocalizedString(@"ConnectionShortcutTooltip", nil)];
    }
}


- (void)updateProfileView:(id)notification
{
	[self loadProfileIntoView];
}

- (void)setProfilePopupToProfile: (Profile *)profile
{
	if ( profile )
		[profilePopup selectItemWithTitle: [profile profileName]];
	else {
        ProfileDataManager *profiles = [ProfileDataManager sharedInstance];
		[profilePopup selectItemWithTitle: [profiles defaultProfileName]];
    }
}

- (void)loadProfileIntoView
{
	[profilePopup removeAllItems];
	
	NSArray* profileKeys = [NSArray arrayWithArray:[[ProfileDataManager sharedInstance] sortedKeyArray]];
	
	[profilePopup addItemsWithTitles:profileKeys];
    [[profilePopup menu] addItem: [NSMenuItem separatorItem]];
    [profilePopup addItemWithTitle:NSLocalizedString(@"EditProfiles", nil)];
	
	[self setProfilePopupToProfile: [mServer profile]];
}

- (void)setSaveCheckboxIsVisible:(BOOL)visible
{
    if ( visible && removedSaveCheckbox )
    {
        removedSaveCheckbox = NO;
        [[box contentView] addSubview: save];
    }
    else if ( ! visible && ! removedSaveCheckbox )
    {
        removedSaveCheckbox = YES;
        [save removeFromSuperview];
        [(NSView *)[box contentView] display];
    }
}

- (void)setSuperController:(RFBConnectionManager *)aSuperController
{
    superController = aSuperController;
}

- (id<IServerData>)server
{
	return mServer;
}

/* Updates the display description after the user has changed the current port.
 */
- (void)descriptionFromPort
{
    int         port = [mServer port];
    NSString    *str;
    
    if (port >= PORT_BASE && port < PORT_BASE + DISPLAY_MAX) {
        NSString    *fmt = NSLocalizedString(@"PortIsDisplay", nil);

        str = [NSString stringWithFormat:fmt, port, port - PORT_BASE];
    } else {
        NSString    *fmt = NSLocalizedString(@"PortNum", nil);

        str = [NSString stringWithFormat:fmt, port];
    }
    [displayDescription setStringValue:str];
}

/* Use the current value of the display box to set the server port, and update
 * the description string. */
- (void)takePortFromDisplay
{
    int         val = [display intValue];

    if (val >= DISPLAY_MAX) {
        [mServer setPort:val];
        [self descriptionFromPort];
    } else {
        NSString    *fmt = NSLocalizedString(@"DisplayIsPort", nil);
        NSString    *str;

        str = [NSString stringWithFormat:fmt, val, val + PORT_BASE];
        [mServer setDisplay:val];
        [displayDescription setStringValue:str];
    }
}

- (IBAction)protocolChanged:(id)sender
{
    if (nil != mServer)
    {
        RemoteProtocol newProto = [self selectedProtocol];
        [mServer setRemoteProtocol:newProto];
        [self updateView:nil];
    }
}

- (IBAction)usernameChanged:(id)sender
{
    if (nil != mServer)
    {
        [mServer setUsername:[sender stringValue]];
    }
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-implementations"
- (void)controlTextDidChange:(NSNotification *)aNotification
{
	NSControl* sender = [aNotification object];
	
	if( display == sender )
	{
		if( nil != mServer && [mServer doYouSupport:EDIT_PORT] )
		{
            [self takePortFromDisplay];
		}
	}
    else if( username == sender )
    {
        if( nil != mServer )
        {
            [mServer setUsername:[sender stringValue]];
        }
    }
	else if( hostName == sender )
	{
		if( nil != mServer && [mServer doYouSupport:EDIT_ADDRESS] )
		{
            hostAutoFilledLocalhost = NO;
            NSString *prevSsh = [mServer sshString];
            BOOL setSsh = (prevSsh != nil && [prevSsh length] > 0 && [prevSsh isEqualToString:[mServer host]]);
			BOOL portSpec = [mServer setHostAndPort:[sender stringValue]];

            if ([mServer remoteProtocol] == RemoteProtocolRDP || [mServer remoteProtocol] == RemoteProtocolARD)
            {
                // RDP and ARD do not use X11 display numbers; host:port already handled
            }
            else
            {
                if (portSpec) {
                    [self descriptionFromPort];
                    [display setStringValue:@" "];
                } else {
                    if (![display isEnabled])
                        [display setStringValue:@"0"];
                    [self takePortFromDisplay];
                }
                [display setEnabled:!portSpec];
            }

            if (setSsh) {
                [mServer setSshHost:[mServer host]];
                [sshHost setStringValue:[mServer host]];
            }
		}
	}
}
#pragma clang diagnostic pop

- (IBAction)passwordChanged:(id)sender
{
    if ([mServer doYouSupport:EDIT_PASSWORD]) {
        NSString *str = [sender stringValue];

        if ([str length] > 0) {
            ProtectedSecret *secret = [ProtectedSecret secretWithString:str];
            [mServer setPasswordSecret:secret];
            if ([mServer rememberPassword]) {
                [sender setStringValue:@""];
                [[password cell] setPlaceholderString:NSLocalizedString(@"SavedInKeychainPlaceholder", nil)];
            } else {
                [[password cell] setPlaceholderString:@""];
            }
        } else if (![rememberPwd state]) {
            /* Treat blank, non-saved password as no password: this means
             * that we'll prompt for a password if one is required, rather
             * than trying the empty string and presumably failing. */
            [mServer setPasswordSecret:nil];
        }
    }
}


- (IBAction)rememberPwdChanged:(id)sender
{
	if( nil != mServer )
	{
        if ([mServer respondsToSelector:@selector(setRememberPassword:)]) {
            BOOL remember = ([sender state] == NSControlStateValueOn);
            if (remember) {
                NSString *typed = [password stringValue];
                if ([typed length] > 0) {
                    [mServer setPasswordSecret:[ProtectedSecret secretWithString:typed]];
                }
            }
            [mServer setRememberPassword:remember];
            if (remember && [mServer rememberPassword]) {
                [password setStringValue:@""];
                BOOL hasSaved = [mServer respondsToSelector:@selector(hasSavedKeychainPassword)]
                    ? [mServer hasSavedKeychainPassword]
                    : YES;
                [[password cell] setPlaceholderString:hasSaved
                    ? NSLocalizedString(@"SavedInKeychainPlaceholder", nil)
                    : @""];
            } else {
                [[password cell] setPlaceholderString:@""];
            }
        }
	}
}


- (IBAction)profileSelectionChanged:(id)sender
{
    if ([sender indexOfSelectedItem] == [sender numberOfItems] - 1) {
        Profile *profile = [mServer profile];

        // :TORESOLVE: this flickers the popup in the "Edit" state
        //          how to prevent this? some way to reject selection change?
        [self setProfilePopupToProfile:profile];

        [[ProfileManager sharedManager] showWindowWithProfile:[profile profileName]];
    }
    else if( nil != mServer )
	{
		[mServer setProfileName:[sender titleOfSelectedItem]];
	}
}

- (IBAction)sharedChanged:(id)sender
{
	if( nil != mServer )
	{
		[mServer setShared:![mServer shared]];
	}
}

- (IBAction)viewOnlyChanged:(id)sender
{
	if( nil != mServer )
	{
		[mServer setViewOnly:![mServer viewOnly]];
		if ([mServer remoteProtocol] == RemoteProtocolARD) {
			BOOL ardInteractive = ![mServer viewOnly];
			[ardDisplayLabel setEnabled:ardInteractive];
			[ardDisplayPopup setEnabled:ardInteractive];
			[self layoutForProtocol:RemoteProtocolARD];
		}
	}
}

- (IBAction)fullscreenChanged:(id)sender
{
	if( nil != mServer )
	{
		[mServer setFullscreen:![mServer fullscreen]];
		BOOL isRDP = ([mServer remoteProtocol] == RemoteProtocolRDP);
		[useAllScreens setEnabled:(isRDP && [mServer fullscreen])];
		if (isRDP && [mServer fullscreen]) {
			[fullscreen setNextKeyView: useAllScreens];
			[useAllScreens setNextKeyView: useRetina];
		} else if (isRDP) {
			[fullscreen setNextKeyView: useRetina];
		} else {
			[fullscreen setNextKeyView: useSshTunnel];
		}
	}
}

- (IBAction)useAllScreensChanged:(id)sender
{
	if( nil != mServer )
	{
		[mServer setUseAllScreens:![mServer useAllScreens]];
	}
}

- (IBAction)useRetinaChanged:(id)sender
{
	if( nil != mServer )
	{
		BOOL enabled = ![mServer useRetina];
		[mServer setUseRetina:enabled];
		BOOL isRDP = ([mServer remoteProtocol] == RemoteProtocolRDP);
		[rdpScaleLabel setEnabled:(isRDP && enabled)];
		[rdpScalePopup setEnabled:(isRDP && enabled)];
		if (isRDP && enabled) {
			[useRetina setNextKeyView: rdpScalePopup];
			[rdpScalePopup setNextKeyView: useSshTunnel];
		} else {
			[useRetina setNextKeyView: useSshTunnel];
		}
	}
}

- (IBAction)rdpScaleChanged:(id)sender
{
	if( nil != mServer )
	{
		NSInteger tag = [[sender selectedItem] tag];
		[mServer setRdpScaleFactor:(int)tag];
	}
}

- (void)_syncQualityPopupItemsForProtocol:(RemoteProtocol)proto
{
	if (!ardQualityPopup) {
		return;
	}
	BOOL useHP = (proto == RemoteProtocolARD &&
	              mServer != nil &&
	              ![mServer viewOnly] &&
	              [mServer ardDisplayMode] == ARDDisplayModeHighPerformance);

	NSInteger selectedTag = mServer ? [mServer ardQualityMode] : [[ardQualityPopup selectedItem] tag];
	NSMenu *menu = [ardQualityPopup menu];
	[menu removeAllItems];

	NSArray<NSArray *> *items = useHP
		? @[
			@[ @(ARDQualityModeProfile),  NSLocalizedString(@"ARDHPQuality_Auto60", nil) ],
			@[ @(ARDQualityModeHigh),     NSLocalizedString(@"ARDHPQuality_High40", nil) ],
			@[ @(ARDQualityModeBalanced), NSLocalizedString(@"ARDHPQuality_Balanced20", nil) ],
			@[ @(ARDQualityModeFast),     NSLocalizedString(@"ARDHPQuality_Constrained6", nil) ],
		]
		: @[
			@[ @(ARDQualityModeProfile),  NSLocalizedString(@"ARDQuality_Profile", nil) ],
			@[ @(ARDQualityModeHigh),     NSLocalizedString(@"ARDQuality_High", nil) ],
			@[ @(ARDQualityModeBalanced), NSLocalizedString(@"ARDQuality_Balanced", nil) ],
			@[ @(ARDQualityModeFast),     NSLocalizedString(@"ARDQuality_Fast", nil) ],
		];

	for (NSArray *spec in items) {
		NSMenuItem *item = [[NSMenuItem alloc] initWithTitle:spec[1] action:nil keyEquivalent:@""];
		[item setTag:[spec[0] integerValue]];
		[menu addItem:item];
	}
	if (![ardQualityPopup selectItemWithTag:selectedTag]) {
		[ardQualityPopup selectItemWithTag:ARDQualityModeProfile];
	}

	NSString *tip = NSLocalizedString(useHP ? @"ConnTip_QualityHP" : @"ConnTip_Quality", nil);
	[ardQualityPopup setToolTip:tip];
	[ardQualityLabel setToolTip:tip];
}

- (IBAction)ardDisplayModeChanged:(id)sender
{
	if( nil != mServer )
	{
		NSInteger tag = [[sender selectedItem] tag];
		[mServer setArdDisplayMode:(int)tag];
		[self _syncQualityPopupItemsForProtocol:[mServer remoteProtocol]];
	}
}

- (IBAction)ardQualityChanged:(id)sender
{
	if( nil != mServer )
	{
		NSInteger tag = [[sender selectedItem] tag];
		[mServer setArdQualityMode:(int)tag];
	}
}

- (IBAction)useSshTunnelChanged:(id)sender
{
    BOOL enabled = ([sender state] == NSControlStateValueOn);
    if (enabled) {
        NSString *currentHost = [mServer host];
        NSString *trimmedHost = currentHost ? [currentHost stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] : @"";
        hostAutoFilledLocalhost = ([trimmedHost length] == 0);
        [mServer setSshTunnel:YES];
    } else {
        [mServer setSshTunnel:NO];
        if (hostAutoFilledLocalhost && [[mServer host] isEqualToString:@"localhost"]) {
            [mServer setHost:@""];
        }
        hostAutoFilledLocalhost = NO;
    }
    [hostName setStringValue:[mServer host] ? [mServer host] : @""];
    [sshHost setEnabled:enabled];
    [sshHost setStringValue:enabled ? ([mServer sshString] ? [mServer sshString] : @"") : @""];
    [useSshTunnel setNextKeyView:enabled ? sshHost : useShortcut];
    if (enabled && [[sshHost stringValue] length] == 0) {
        [[sshHost window] makeFirstResponder:sshHost];
    }
}

- (IBAction)sshHostChanged:(id)sender
{
    [mServer setSshString:[sender stringValue]];
}

- (IBAction)useShortcutChanged:(id)sender
{
    if (!mServer) {
        return;
    }

    BOOL enabled = ([sender state] == NSControlStateValueOn);
    [mServer setShortcutEnabled:enabled];

    BOOL shouldStartRecording = NO;
    if (enabled && (![mServer shortcutCharacters] || [[mServer shortcutCharacters] length] == 0)) {
        NSString *pickedChars = nil;
        NSEventModifierFlags pickedMods = 0;
        if ([[ServerDataManager sharedInstance] nextAvailableDefaultShortcutCharacters:&pickedChars
                                                                           modifiers:&pickedMods
                                                                     excludingServer:mServer]) {
            [mServer setShortcutCharacters:pickedChars];
            [mServer setShortcutModifiers:pickedMods];
        } else {
            shouldStartRecording = YES;
        }
    }

    [shortcutRecorder setShortcutCharacters:[mServer shortcutCharacters] modifiers:[mServer shortcutModifiers]];
    [shortcutRecorder setEnabled:enabled];
    [useShortcut setNextKeyView:enabled ? (NSView *)shortcutRecorder : (NSView *)connectBtn];

    if (!enabled) {
        [shortcutRecorder stopRecording];
    } else if (shouldStartRecording) {
        [shortcutRecorder startRecording];
    }

    [[ServerDataManager sharedInstance] save];
    [[NSNotificationCenter defaultCenter] postNotificationName:ServerShortcutChangeMsg object:mServer];
    [self refreshShortcutConflictState];
}

- (void)shortcutRecorderDidChange:(ConnectionShortcutRecorderView *)recorder
{
    if (!mServer) {
        return;
    }
    [mServer setShortcutCharacters:recorder.shortcutCharacters];
    [mServer setShortcutModifiers:recorder.shortcutModifiers];
    [[ServerDataManager sharedInstance] save];
    [[NSNotificationCenter defaultCenter] postNotificationName:ServerShortcutChangeMsg object:mServer];
    [self refreshShortcutConflictState];
}

- (IBAction)addServerChanged:(id)sender
{
    if ([sender state]) {
        [rememberPwd setEnabled:YES];
        [useShortcut setEnabled:YES];
        [shortcutRecorder setEnabled:[mServer shortcutEnabled]];
    } else {
        [rememberPwd setState:NSControlStateValueOff];
        [rememberPwd setEnabled:NO];
        [mServer setShortcutEnabled:NO];
        [useShortcut setState:NSControlStateValueOff];
        [useShortcut setEnabled:NO];
        [shortcutRecorder stopRecording];
        [shortcutRecorder setEnabled:NO];
        [self refreshShortcutConflictState];
    }
}

- (IBAction)showProfileManager:(id)sender
{
    NSString    *name = [[mServer profile] profileName];
    [[ProfileManager sharedManager] showWindowWithProfile:name];
}

- (NSBox*)box
{
	return box;
}

- (IBAction)connectToServer:(id)sender
{
    NSWindow *window;
    ServerBase  *server;

    window = superController ? [superController window] : [self window];

    // needed so that any changes being made now are reflected in server
    [window makeFirstResponder:nil];

    RFBConnectionManager *connMgr = [RFBConnectionManager sharedManager];
    Session *existingSession = [connMgr activeSessionForServer:mServer];
    if (existingSession) {
        if (superController) {
            [superController connectionDone];
        } else if (selfTerminate) {
            [[self window] close];
        }
        [connMgr activateSession:existingSession];
        return;
    }

    AppDelegate *appDelegate = (AppDelegate *)[NSApp delegate];
    if ([appDelegate hasPendingDockConnectionForServer:mServer]) {
        if (superController) {
            [superController connectionDone];
        }
        return;
    }

    if ([mServer doYouSupport:EDIT_ADDRESS]) {
        NSString *trimmedHost = [[hostName stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([trimmedHost length] == 0) {
            NSBeep();
            [window makeFirstResponder:hostName];
            return;
        }
        [mServer setHostAndPort:[hostName stringValue]];
    }
    if ([useSshTunnel state] == NSControlStateValueOn) {
        NSString *trimmedSshHost = [[sshHost stringValue] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([trimmedSshHost length] == 0) {
            NSBeep();
            [window makeFirstResponder:sshHost];
            return;
        }
        [mServer setSshString:[sshHost stringValue]];
    }
    if ([mServer remoteProtocol] != RemoteProtocolVNC && [username stringValue]) {
        [mServer setUsername:[username stringValue]];
    }
    if ([mServer doYouSupport:EDIT_PASSWORD]) {
        NSString *pwd = [password stringValue];
        if ([pwd length] > 0) {
            [mServer setPasswordSecret:[ProtectedSecret secretWithString:pwd]];
            if ([mServer rememberPassword]) {
                [password setStringValue:@""];
                [[password cell] setPlaceholderString:NSLocalizedString(@"SavedInKeychainPlaceholder", nil)];
            }
        } else if (![rememberPwd state]) {
            [mServer setPasswordSecret:nil];
        }
    }

    saveCheckboxWasVisible = !removedSaveCheckbox;
    [self setSaveCheckboxIsVisible: NO];
	[connectIndicator startAnimation:self];
	[connectIndicatorText setStringValue:NSLocalizedString(@"Connecting...", @"Connect in process notification string")];
	[connectIndicatorText display];

    [self disableControls];
    [connectBtn setTitle: NSLocalizedString(@"Cancel", nil)];
    [connectBtn setAction: @selector(cancelConnect:)];
    [connectBtn setKeyEquivalent:@"."];
    [connectBtn setKeyEquivalentModifierMask:NSEventModifierFlagCommand];

    if( [save state] )
    {
        ServerFromPrefs *s = [[ServerDataManager sharedInstance] addServer:mServer];
        [s setRememberPassword:([rememberPwd state] == NSControlStateValueOn)];
        server = s;
    } else
        server = mServer;
	
    // Asynchronously creates a connection to the server
    connectionWaiter = [ConnectionWaiter waiterForServer:server
                                                delegate:self
                                                  window:window];
    [[ServerDataManager sharedInstance] save]; // just in case we crash
    [[NSUserDefaults standardUserDefaults] synchronize];
    if (connectionWaiter == nil)
        [self connectionFailed];
}

- (IBAction)cancelConnect: (id)sender
{
    [connectionWaiter cancel];
    [self connectionAttemptEnded];
}

- (void)connectionSucceeded: (id<RemoteConnection>)theConnection
{
    if ([mServer remoteProtocol] != RemoteProtocolRDP && ![mServer rememberPassword]) {
        [mServer setPasswordSecret:nil];
        [password setStringValue:@""];
    }
    [[RFBConnectionManager sharedManager] successfulConnection:theConnection];

    [superController connectionDone];
    [self connectionAttemptEnded];

    if( YES == selfTerminate )
    {
        [[self window] close];
    }
}

- (void)connectionFailed
{
    [self connectionAttemptEnded];
}

/* Update the interface to indicate the end of the connection attempt. */
- (void)connectionAttemptEnded
{
	[connectIndicator stopAnimation:self];
	[connectIndicatorText setStringValue:@""];
	[connectIndicatorText display];
    [self setSaveCheckboxIsVisible: saveCheckboxWasVisible];

    connectionWaiter = nil;
    [self updateView:nil];
    [superController setControlsEnabled: YES];
    [connectBtn setAction: @selector(connectToServer:)];
    [connectBtn setKeyEquivalent:@"\r"];
    [connectBtn setKeyEquivalentModifierMask:0];
}

/* Disables or enables controls as part of connection attempt */
- (void)disableControls
{
    [protocolControl setEnabled: NO];
    [username setEnabled: NO];
    [display setEnabled: NO];
    [hostName setEnabled: NO];
    [password setEnabled: NO];
    [profilePopup setEnabled: NO];
    [rememberPwd setEnabled: NO];

    [shared setEnabled: NO];
    [viewOnly setEnabled: NO];
    [fullscreen setEnabled: NO];
    [useAllScreens setEnabled: NO];
    [useRetina setEnabled: NO];
    [rdpScaleLabel setEnabled: NO];
    [rdpScalePopup setEnabled: NO];
    [ardDisplayLabel setEnabled: NO];
    [ardDisplayPopup setEnabled: NO];
    [ardQualityLabel setEnabled: NO];
    [ardQualityPopup setEnabled: NO];
    [useSshTunnel setEnabled: NO];
    [sshHost setEnabled: NO];
    [shortcutRecorder stopRecording];
    [useShortcut setEnabled: NO];
    [shortcutRecorder setEnabled: NO];
    [superController setControlsEnabled: NO];
}

- (BOOL)isConnecting
{
    return connectionWaiter != nil;
}

- (void)windowClose:(id)notification
{	
	if([notification object] == [self window])
	{
		if( YES == selfTerminate )
		{
			selfTerminate = NO;
			id keepAlive = self;
			(void)keepAlive;
			[sSelfTerminatingControllers removeObject:self];
		}
	}
}

@end
