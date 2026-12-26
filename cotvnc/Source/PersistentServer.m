/* PersistentServer.m
 * Copyright (C) 2011 Dustin Cartwright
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

#import "PersistentServer.h"
#import "KeyChain.h"
#import "KeyEquivalent.h"
#import "Profile.h"
#import "ProfileDataManager.h"
#import "ProtectedSecret.h"
#import "ServerDataManager.h"

@implementation PersistentServer

- (id)init
{
    if (self = [super init]) {
        _name = @"new server";
    }
    return self;
}

- (id)initFromDictionary: (NSDictionary *)dict
{
    if (self = [super init]) {
        _rememberPassword = [[dict objectForKey:@"rememberPassword"] boolValue];
        _shared = [[dict objectForKey:@"shared"] boolValue];
        _fullscreen = [[dict objectForKey:@"fullscreen"] boolValue];
        _useAllScreens = [[dict objectForKey:@"useAllScreens"] boolValue];
        _useRetina = [[dict objectForKey:@"useRetina"] boolValue];
        _rdpScaleFactor = [[dict objectForKey:@"rdpScaleFactor"] intValue];

        NSNumber *protoNum = [dict objectForKey:@"remoteProtocol"];
        if (protoNum) {
            _remoteProtocol = (RemoteProtocol)[protoNum integerValue];
        } else {
            _remoteProtocol = RemoteProtocolVNC;
        }
        _username = [[dict objectForKey:@"username"] copy];

        NSNumber *displayModeObj = [dict objectForKey:@"ardDisplayMode"];
        NSNumber *legacyCurtainObj = [dict objectForKey:@"ardCurtainEnabled"];
        if (displayModeObj != nil) {
            int dMode = [displayModeObj intValue];
            _ardDisplayMode = (dMode >= ARDDisplayModePhysical && dMode <= ARDDisplayModeHighPerformance) ? dMode : ARDDisplayModePhysical;
        } else if ([legacyCurtainObj boolValue]) {
            // Migrate legacy saved ARD Curtain Mode preference to Virtual Display.
            _ardDisplayMode = ARDDisplayModeVirtual;
        } else {
            _ardDisplayMode = ARDDisplayModePhysical;
        }
        int qMode = [[dict objectForKey:@"ardQualityMode"] intValue];
        _ardQualityMode = (qMode >= ARDQualityModeProfile && qMode <= ARDQualityModeFast) ? qMode : ARDQualityModeProfile;

        // One-time migration: existing saved VNC servers with a saved username predate
        // RemoteProtocolARD and represent macOS ARD servers. Promote them once to ARD.
        if (_remoteProtocol == RemoteProtocolVNC && displayModeObj == nil && legacyCurtainObj == nil && _username != nil) {
            NSString *trimmedUser = [_username stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([trimmedUser length] > 0) {
                _remoteProtocol = RemoteProtocolARD;
                _shared = YES;
            }
        }

        _viewOnly = [[dict objectForKey:@"viewOnly"] boolValue];
        // ServerBase's init already selected the default profile. Keep it when
        // the entry names no profile, or one that no longer exists: a server
        // without a profile announces no encodings at all.
        Profile *savedProfile = [[ProfileDataManager sharedInstance]
                            profileForKey:[dict objectForKey:@"lastProfile"]];
        if (savedProfile)
            _profile = savedProfile;

        _sshHost = [dict objectForKey:@"sshHost"];
        _sshPort = (in_port_t)[[dict objectForKey:@"sshPort"] intValue];
        _sshUser = [dict objectForKey:@"sshUser"];

        _shortcutEnabled = [[dict objectForKey:@"shortcutEnabled"] boolValue];
        NSString *scChars = [dict objectForKey:@"shortcutCharacters"];
        NSEventModifierFlags scMods = (NSEventModifierFlags)[[dict objectForKey:@"shortcutModifiers"] unsignedIntegerValue];
        NSEventModifierFlags normMods = 0;
        NSString *normChars = [KeyEquivalent canonicalCharacters:scChars
                                                       modifiers:scMods
                                             normalizedModifiers:&normMods];
        if (normChars && [normChars length] > 0) {
            _shortcutCharacters = [normChars copy];
            _shortcutModifiers = normMods;
        }
    }
    return self;
}

- (NSMutableDictionary *)propertyDict
{
	NSMutableDictionary* propertyDict = [NSMutableDictionary dictionaryWithObjectsAndKeys:
		[NSNumber numberWithBool:_rememberPassword],	@"rememberPassword",
		[NSNumber numberWithBool:_shared],				@"shared",
		[NSNumber numberWithBool:_fullscreen],			@"fullscreen",
		[NSNumber numberWithBool:_useAllScreens],		@"useAllScreens",
		[NSNumber numberWithBool:_useRetina],			@"useRetina",
		[NSNumber numberWithInt:_rdpScaleFactor],		@"rdpScaleFactor",

		[NSNumber numberWithBool:_viewOnly],            @"viewOnly", 
		nil,											nil];

    // Values that can be nil are set one by one: inside the list above a nil
    // would end it and silently drop every entry after it.
    if ([_profile profileName])
        [propertyDict setObject:[_profile profileName] forKey:@"lastProfile"];
    if (_sshHost)
        [propertyDict setObject:_sshHost forKey:@"sshHost"];
    if (_sshUser)
        [propertyDict setObject:_sshUser forKey:@"sshUser"];
    
    if (_sshHost && _sshPort)
        [propertyDict setObject:[NSNumber numberWithInt:_sshPort]
                         forKey:@"sshPort"];

    [propertyDict setObject:[NSNumber numberWithInteger:_remoteProtocol] forKey:@"remoteProtocol"];
    if (_username) {
        [propertyDict setObject:_username forKey:@"username"];
    }
    [propertyDict setObject:[NSNumber numberWithBool:_shortcutEnabled] forKey:@"shortcutEnabled"];
    if (_shortcutCharacters && [_shortcutCharacters length] > 0) {
        [propertyDict setObject:_shortcutCharacters forKey:@"shortcutCharacters"];
        [propertyDict setObject:[NSNumber numberWithUnsignedInteger:(NSUInteger)_shortcutModifiers]
                         forKey:@"shortcutModifiers"];
    }
    [propertyDict setObject:[NSNumber numberWithInt:_ardDisplayMode] forKey:@"ardDisplayMode"];
    [propertyDict setObject:[NSNumber numberWithInt:_ardQualityMode] forKey:@"ardQualityMode"];

    return propertyDict;
}

- (NSString*)name
{
	return _name;
}

- (ProtectedSecret *)passwordSecret
{
    if (_rememberPassword) {
        NSString        *service = [self keychainServiceName];
        ProtectedSecret *pass;
        pass = [[KeyChain defaultKeyChain] genericSecretForService:service
                                                           account:[self saveName]];
        if (pass)
            return pass;
        else {
            _rememberPassword = NO;
            [super setPasswordSecret:nil];
            return [super passwordSecret];
        }
    } else
        return [super passwordSecret];
}


- (BOOL)rememberPassword
{
	return _rememberPassword;
}

- (BOOL)hasSavedKeychainPassword
{
    if (!_rememberPassword)
        return NO;
    return [[KeyChain defaultKeyChain] hasGenericPasswordForService:[self keychainServiceName]
                                                            account:[self saveName]];
}

- (void)setName: (NSString*)name
{
    if ([name isEqualToString:_name])
        return;

    // we do this so that the password gets deleted from the old name and
    // created at the new name
    BOOL    rememberPassword = _rememberPassword;
    [self setRememberPassword:NO];

	if (name) {
		NSMutableString *nameHelper = [NSMutableString stringWithString:name];
		
		[[ServerDataManager sharedInstance] validateNameChange:nameHelper
                                                     forServer:self];
		
		_name = nameHelper;
	} else {
		_name = @"localhost";
	}

    [self setRememberPassword:rememberPassword];

    ServerDataManager *manager = [ServerDataManager sharedInstance];
    if ([manager getServerWithName:_name] == self) {
        [[NSNotificationCenter defaultCenter] postNotificationName:ServerListChangeMsg
                                                            object:manager];
    }
}
- (void)setPasswordSecret: (ProtectedSecret*)passwordSecret
{
	if (_rememberPassword) {
        BOOL    saved;

		saved = [[KeyChain defaultKeyChain] setGenericSecret:passwordSecret
                                                  forService:[self keychainServiceName]
                                                     account:[self saveName]];
        if (!saved) {
            _rememberPassword = NO;
            [super setPasswordSecret:passwordSecret];
        }
    } else
        [super setPasswordSecret:passwordSecret];
}

- (void)setRememberPassword: (BOOL)rememberPassword
{
	if (rememberPassword && !_rememberPassword) {
        if ([[KeyChain defaultKeyChain] setGenericSecret:_passwordSecret
                                              forService:[self keychainServiceName]
                                                 account:[self saveName]]) {
            [_passwordSecret clear];
            _passwordSecret = nil;
            _rememberPassword = YES;
        }
	} else if (!rememberPassword && _rememberPassword) {
        ProtectedSecret *loaded = [self passwordSecret];
        [_passwordSecret clear];
        _passwordSecret = [loaded copy];
		[[KeyChain defaultKeyChain] removeGenericPasswordForService:[self keychainServiceName]
                            account:[self saveName]];
        _rememberPassword = NO;
	}
}

- (void)copyServer:(PersistentServer *)server
{
	// remember password must come after setting the password so that the
    // appropriate save logic works
    [super copyServer:server];
	[self setRememberPassword:[server rememberPassword]];
}

- (NSString *)keychainServiceName
{
    if (_remoteProtocol == RemoteProtocolRDP) {
        return @"Chicken-RDP";
    }
    return @"Chicken";
}

/* Name under which the keychain password and the server settings are stored. */
- (NSString *)saveName
{
    return _name;
}

@end
