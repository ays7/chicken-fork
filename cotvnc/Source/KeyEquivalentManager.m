//
//  KeyEquivalentManager.m
//  Chicken of the VNC
//
//  Created by Jason Harris on Sun Mar 21 2004.
//  Copyright (c) 2004 __MyCompanyName__. All rights reserved.
//

#import "KeyEquivalentManager.h"
#import "AppDelegate.h"
#import "KeyEquivalent.h"
#import "KeyEquivalentEntry.h"
#import "KeyEquivalentPrefsController.h"
#import "KeyEquivalentScenario.h"
#import "RFBConnection.h"
#import "RFBView.h"
#import "Session.h"


// Scenarios
NSString *kNonConnectionWindowFrontmostScenario = @"NonConnectionWindowFrontmostScenario";
NSString *kConnectionWindowFrontmostScenario = @"ConnectionWindowFrontmostScenario";
NSString * const KeyEquivalentsDidChangeNotification = @"KeyEquivalentsDidChangeNotification";
static NSString * const kKeyEquivalentsCmd0MigratedKey = @"KeyEquivalentsCmd0Migrated";


@interface KeyEquivalentManager(Private)

- (void)loadScenarios;
- (void)migrateLegacyCmd0ShortcutIfNeeded;

@end


@implementation KeyEquivalentManager

#pragma mark -
#pragma mark Private


- (void)makeAllScenariosInactive
{
	NSEnumerator *scenarioEnumerator = [mScenarioDict keyEnumerator];
	NSString *scenarioName;
	
	while ( scenarioName = [scenarioEnumerator nextObject] )
	{
		KeyEquivalentScenario *scenario = [mScenarioDict objectForKey: scenarioName];
		[scenario makeActive: NO];
	}
}


- (void)rfbViewDidBecomeKey: (RFBView *)view
{
	mKeyRFBView = view;
	Session *session = [[view delegate] session];
	if (session)
	{
        if ([session viewOnly])
            [self setCurrentScenarioToName: kNonConnectionWindowFrontmostScenario];
		else
			[self setCurrentScenarioToName: kConnectionWindowFrontmostScenario];
	}
}


- (void)windowDidBecomeKey:(NSNotification *)aNotification
{
	Class RFBViewClass = [RFBView class];
	Class NSScrollViewClass = [NSScrollView class];
	
	NSWindow *window = [aNotification object];
    if ([[window className] isEqualToString: @"NSCarbonMenuWindow"]) {
        /* Opening the help menu causes an NSCarbonMenuWindow to become key, but
         * then when it closes, we don't get windowDidBecomeKey for the
         * frontmost window. So, we ignore events for NSCarbonMenuWindow
         * instances. Since NSCarbonMenuWindow is not part of the public API, we
         * we can't do [NSCarbonMenuWindow class], so we have to a string
         * compare. */
        return;
    }

	NSView *contentView = [window contentView];
	if ( [contentView isKindOfClass: NSScrollViewClass] )
		contentView = [(NSScrollView *)contentView documentView];
	if ( [contentView isKindOfClass: RFBViewClass] )
	{
		[self rfbViewDidBecomeKey: (RFBView *)contentView];
 		return;
	}
	
	NSEnumerator *subviewEnumerator = [[contentView subviews] objectEnumerator];
	NSView *subview;
	
	while ( subview = [subviewEnumerator nextObject] )
	{
		if ( [subview isKindOfClass: NSScrollViewClass] )
			subview = [(NSScrollView *)subview documentView];
		if ( [subview isKindOfClass: RFBViewClass] )
		{
			[self rfbViewDidBecomeKey: (RFBView *)subview];
			return;
		}
	}
	mKeyRFBView = nil;
	if (window)
		[self setCurrentScenarioToName: kNonConnectionWindowFrontmostScenario];
}


- (void)windowWillClose:(NSNotification *)aNotification
{
	NSWindow *closingWindow = [aNotification object];

    // remove window from KeyEquivalentScenarios if necessary
    [self removeEquivalentForWindow:[closingWindow title]];

    // if all windows now closed, go to non-connection window scenario
	NSEnumerator *windowEnumerator = [[NSApp windows] objectEnumerator];
	NSWindow *window;
	while ( window = [windowEnumerator nextObject] )
    {
		if ( window != closingWindow && [window isVisible] )
        {
			return;
        }
	}
	[self setCurrentScenarioToName: kNonConnectionWindowFrontmostScenario];
}


- (NSString *)description
{  return [mScenarioDict description];  }


#pragma mark -
#pragma mark Obtaining An Instance

+ (id)defaultManager
{
	static id sDefaultManager = nil;
	
	if ( ! sDefaultManager )
	{
		sDefaultManager = [[self alloc] init];
		NSParameterAssert( sDefaultManager != nil );
	}
	return sDefaultManager;
}


- (id)init
{
	if ( self = [super init] )
	{
        /* Get the unaltered key equivalents, which form the basis for our
         * defaults. */
        standardKeyEquivalents = [[KeyEquivalentScenario alloc] initFromMainMenu];
        [self loadScenarios];

		NSNotificationCenter *notificationCenter = [NSNotificationCenter defaultCenter];
		[notificationCenter addObserver: self selector: @selector(windowDidBecomeKey:) name: NSWindowDidBecomeKeyNotification object: nil];
		[notificationCenter addObserver: self selector: @selector(windowWillClose:) name: NSWindowWillCloseNotification object: nil];
	}
	return self;
}


- (void)dealloc
{
	[[NSNotificationCenter defaultCenter] removeObserver: self];
}


#pragma mark -
#pragma mark Persistent Scenarios


- (void)loadScenarios
{
	[self loadScenariosFromPreferences];
	if ( ! mScenarioDict || [mScenarioDict count] == 0 )
		[self loadScenariosFromDefaults];
	else
		[self migrateLegacyCmd0ShortcutIfNeeded];
	NSParameterAssert( mScenarioDict && [mScenarioDict count] > 0 );
}


- (void)migrateLegacyCmd0ShortcutIfNeeded
{
	NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
	if ([defaults boolForKey:kKeyEquivalentsCmd0MigratedKey])
		return;

	NSMenuItem *openItem = [KeyEquivalentScenario menuItemWithAction:@selector(showConnectionDialog:)
	                                                        inMenu:[NSApp mainMenu]];
	if (!openItem)
		return;

	BOOL changed = NO;

	KeyEquivalentScenario *nonConn = [mScenarioDict objectForKey:kNonConnectionWindowFrontmostScenario];
	if (nonConn)
	{
		KeyEquivalent *existing = [nonConn keyEquivalentForMenuItem:openItem];
		if (existing)
		{
			NSEventModifierFlags existingMods = 0;
			NSString *existingChars = [KeyEquivalent canonicalCharacters:[existing characters]
			                                                   modifiers:[existing modifiers]
			                                         normalizedModifiers:&existingMods];
			if (existingChars && [existingChars isEqualToString:@"o"] &&
				existingMods == NSEventModifierFlagCommand &&
				[nonConn menuItemMatchingCanonicalCharacters:@"0" modifiers:NSEventModifierFlagCommand] == nil)
			{
				KeyEquivalentEntry *entry = [nonConn entryForKeyEquivalent:existing];
				if (entry)
				{
					[nonConn removeEntry:entry];
					KeyEquivalent *cmd0 = [[KeyEquivalent alloc] initWithCharacters:@"0"
					                                                      modifiers:NSEventModifierFlagCommand];
					[nonConn setEntry:entry forEquivalent:cmd0];
					changed = YES;
				}
			}
		}
	}

	KeyEquivalentScenario *conn = [mScenarioDict objectForKey:kConnectionWindowFrontmostScenario];
	if (!conn)
	{
		conn = [[KeyEquivalentScenario alloc] init];
		[mScenarioDict setObject:conn forKey:kConnectionWindowFrontmostScenario];
		changed = YES;
	}
	if ([conn keyEquivalentForMenuItem:openItem] == nil &&
		[conn menuItemMatchingCanonicalCharacters:@"0" modifiers:NSEventModifierFlagCommand] == nil)
	{
		KeyEquivalentEntry *entry = [[KeyEquivalentEntry alloc] initWithMenuItem:openItem];
		KeyEquivalent *cmd0 = [[KeyEquivalent alloc] initWithCharacters:@"0"
		                                                      modifiers:NSEventModifierFlagCommand];
		[conn setEntry:entry forEquivalent:cmd0];
		changed = YES;
	}

	if (changed)
		[self makeScenariosPersistant];
	[defaults setBool:YES forKey:kKeyEquivalentsCmd0MigratedKey];
}


- (void)loadScenariosFromPreferences
{
	NSUserDefaults *defaults;
	NSDictionary *foundDict;
	
	defaults = [NSUserDefaults standardUserDefaults];
	[defaults synchronize];
	foundDict = [defaults objectForKey: @"KeyEquivalentScenarios"];
	if ( foundDict )
		[self takeScenariosFromPropertyList: foundDict];
}


/* Load default settings for key equivalent scenarios. */
- (void)loadScenariosFromDefaults
{
    KeyEquivalentScenario   *minimal;
    
    minimal = [[KeyEquivalentScenario alloc] init];
    NSMenuItem *openItem = [KeyEquivalentScenario menuItemWithAction:@selector(showConnectionDialog:)
                                                              inMenu:[NSApp mainMenu]];
    if (openItem)
    {
        KeyEquivalent *cmd0 = [[KeyEquivalent alloc] initWithCharacters:@"0"
                                                              modifiers:NSEventModifierFlagCommand];
        KeyEquivalentEntry *openEntry = [[KeyEquivalentEntry alloc] initWithMenuItem:openItem];
        [minimal setEntry:openEntry forEquivalent:cmd0];
        [[NSUserDefaults standardUserDefaults] setBool:YES forKey:kKeyEquivalentsCmd0MigratedKey];
    }

    mScenarioDict = [[NSMutableDictionary alloc] init];
    [mScenarioDict setObject:[standardKeyEquivalents copy]
                      forKey:kNonConnectionWindowFrontmostScenario];
    [mScenarioDict setObject:minimal forKey:kConnectionWindowFrontmostScenario];
}


- (void)makeScenariosPersistant
{
	NSUserDefaults *defaults;
	
	defaults = [NSUserDefaults standardUserDefaults];
	[defaults setObject: [self propertyList] forKey: @"KeyEquivalentScenarios"];
}


- (void)restoreDefaults
{
	NSUserDefaults *defaults;
	
	defaults = [NSUserDefaults standardUserDefaults];
	[defaults removeObjectForKey: @"KeyEquivalentScenarios"];
	[self loadScenariosFromDefaults];
}


- (NSDictionary *)propertyList
{
	NSMutableDictionary *dict = [NSMutableDictionary dictionary];
	NSEnumerator *scenarioNameEnumerator = [mScenarioDict keyEnumerator];
	NSString *scenarioName;
	
	while ( scenarioName = [scenarioNameEnumerator nextObject] )
	{
		NSArray *scenarioArray = [[mScenarioDict objectForKey: scenarioName] propertyList];
		[dict setObject: scenarioArray forKey: scenarioName];
	}
	return dict;
}


- (void)takeScenariosFromPropertyList: (NSDictionary *)propertyList
{
	if ( ! mScenarioDict )
		mScenarioDict = [[NSMutableDictionary alloc] init];
	NSEnumerator *scenarioNameEnumerator = [propertyList keyEnumerator];
	NSString *scenarioName;
	while ( scenarioName = [scenarioNameEnumerator nextObject] )
	{
		KeyEquivalentScenario *scenario = [[KeyEquivalentScenario alloc] initWithPropertyList: [propertyList objectForKey: scenarioName]];
		[mScenarioDict setObject: scenario forKey: scenarioName];
	}
}


#pragma mark -
#pragma mark Dealing With The Current Scenario


- (void)setCurrentScenarioToName: (NSString *)scenario
{
	if (scenario == mCurrentScenarioName)
		return;
	mCurrentScenario = [mScenarioDict objectForKey: scenario];
	[self makeAllScenariosInactive];
	[mCurrentScenario makeActive: YES];
	mCurrentScenarioName = scenario;
}


- (NSString *)currentScenarioName
{  return mCurrentScenarioName;  }


#pragma mark -
#pragma mark Obtaining Scenario Equivalents


- (KeyEquivalentScenario *)keyEquivalentsForScenarioName: (NSString *)scenario
{  return [mScenarioDict objectForKey: scenario];  }


#pragma mark -
#pragma mark Performing Key Equivalants


- (BOOL)performEquivalentWithCharacters: (NSString *)characters modifiers: (unsigned int)modifiers
{
	NSEventModifierFlags normMods = 0;
	NSString *normChars = [KeyEquivalent canonicalCharacters:characters
	                                               modifiers:modifiers
	                                     normalizedModifiers:&normMods];
	if (!normChars)
		return NO;
	NSMenuItem *menuItem = [mCurrentScenario menuItemMatchingCanonicalCharacters:normChars modifiers:normMods];
	if ( menuItem )
	{
		[NSApp sendAction: [menuItem action] to: [menuItem target] from: menuItem];
		return YES;
	}
	return NO;
}

- (nullable NSString *)menuItemTitleConflictingWithCharacters:(NSString *)characters
                                                     modifiers:(NSEventModifierFlags)modifiers
{
	NSEventModifierFlags normMods = 0;
	NSString *normChars = [KeyEquivalent canonicalCharacters:characters modifiers:modifiers normalizedModifiers:&normMods];
	if (!normChars)
		return nil;

	NSArray<NSString *> *scenariosToCheck = @[
		kNonConnectionWindowFrontmostScenario,
		kConnectionWindowFrontmostScenario
	];
	for (NSString *scenarioName in scenariosToCheck)
	{
		KeyEquivalentScenario *scenario = [mScenarioDict objectForKey:scenarioName];
		NSMenuItem *item = [scenario menuItemMatchingCanonicalCharacters:normChars modifiers:normMods];
		if (item)
		{
			NSString *title = [item title];
			if (title && [title length] > 0)
				return title;
		}
	}
	return nil;
}

- (BOOL)hasActiveMenuEquivalentForCharacters:(NSString *)characters
                                   modifiers:(NSEventModifierFlags)modifiers
{
	if (!mCurrentScenario)
		return NO;
	NSEventModifierFlags normMods = 0;
	NSString *normChars = [KeyEquivalent canonicalCharacters:characters modifiers:modifiers normalizedModifiers:&normMods];
	if (!normChars)
		return NO;
	return ([mCurrentScenario menuItemMatchingCanonicalCharacters:normChars modifiers:normMods] != nil);
}


#pragma mark -
#pragma mark Performing Key Equivalants


- (RFBView *)keyRFBView
{  return mKeyRFBView;  }


- (void)removeEquivalentForWindow:(NSString *)title
{
    KeyEquivalentEntry      *entry;
    NSEnumerator            *e = [mScenarioDict objectEnumerator];
    KeyEquivalentScenario   *scen;
    
    entry = [[KeyEquivalentEntry alloc] initWithTitle: title];
    while (scen = [e nextObject])
        [scen removeEntry: entry];
    [[KeyEquivalentPrefsController sharedController] menusChanged];
}

@end
