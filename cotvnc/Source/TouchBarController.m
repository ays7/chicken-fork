//
//  TouchBarController.m
//  Chicken of the VNC
//

#import "TouchBarController.h"
#import "RFBConnectionManager.h"
#import "ServerDataManager.h"
#import "ServerDataViewController.h"
#import "ServerBase.h"
#import "Session.h"

NSString * const cotvncTouchBarNeedsUpdateNotification = @"cotvncTouchBarNeedsUpdateNotification";

static NSTouchBarCustomizationIdentifier cotvncTouchBarCustomization = @"net.sourceforge.chicken.touchbar";
static NSTouchBarItemIdentifier cotvncTouchBarShowConnections = @"net.sourceforge.chicken.touchbar.showConnections";
static NSTouchBarItemIdentifier cotvncTouchBarServerScrubber = @"net.sourceforge.chicken.touchbar.serverScrubber";

@interface TouchBarScrubberEntry : NSObject
@property (nonatomic, copy) NSString *label;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy, nullable) NSString *serverName;
@property (nonatomic, weak, nullable) Session *session;
@end

@implementation TouchBarScrubberEntry
@end

@interface TouchBarController ()
{
    NSHashTable<NSTouchBar *> *mTouchBars;
    NSHashTable<NSScrubber *> *mScrubbers;
    NSArray<TouchBarScrubberEntry *> *mEntries;
    BOOL mUpdatePending;
    NSInteger mLastActionIndex;
    NSTimeInterval mLastActionTime;
}
@end

@implementation TouchBarController

+ (TouchBarController *)sharedController
{
    static TouchBarController *sInstance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sInstance = [[TouchBarController alloc] init];
    });
    return sInstance;
}

- (id)init
{
    self = [super init];
    if (self) {
        mTouchBars = [NSHashTable weakObjectsHashTable];
        mScrubbers = [NSHashTable weakObjectsHashTable];
        mEntries = nil;
        mUpdatePending = NO;
        mLastActionIndex = -1;
        mLastActionTime = 0;
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(updateTouchBar) name:NSWindowDidBecomeKeyNotification object:nil];
        [nc addObserver:self selector:@selector(updateTouchBar) name:NSWindowWillCloseNotification object:nil];
        [nc addObserver:self selector:@selector(updateTouchBar) name:cotvncTouchBarNeedsUpdateNotification object:nil];
        [nc addObserver:self selector:@selector(updateTouchBar) name:ServerListChangeMsg object:nil];
    }
    return self;
}

- (void)dealloc
{
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (NSTouchBar *)makeTouchBar
{
    NSTouchBar *touchBar = [[NSTouchBar alloc] init];
    touchBar.customizationIdentifier = cotvncTouchBarCustomization;
    touchBar.delegate = self;
    touchBar.defaultItemIdentifiers = @[
        cotvncTouchBarShowConnections,
        cotvncTouchBarServerScrubber
    ];
    touchBar.customizationAllowedItemIdentifiers = touchBar.defaultItemIdentifiers;
    
    [mTouchBars addObject:touchBar];
    
    return touchBar;
}

- (void)updateTouchBar
{
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self updateTouchBar];
        });
        return;
    }
    if (mUpdatePending) {
        return;
    }
    mUpdatePending = YES;
    dispatch_async(dispatch_get_main_queue(), ^{
        self->mUpdatePending = NO;
        self->mEntries = [self _buildScrubberEntries];
        NSArray<NSScrubber *> *scrubbers = [self->mScrubbers allObjects];
        if ([scrubbers count] > 0) {
            for (NSScrubber *scrubber in scrubbers) {
                [scrubber.scrubberLayout invalidateLayout];
                [scrubber reloadData];
            }
        }
        else {
            for (NSTouchBar *touchBar in [self->mTouchBars allObjects]) {
                NSArray *items = touchBar.defaultItemIdentifiers;
                touchBar.defaultItemIdentifiers = @[];
                touchBar.defaultItemIdentifiers = items;
            }
        }
    });
}

- (Session *)activeSessionForServerName:(NSString *)serverName
{
    if (!serverName || [serverName length] == 0) {
        return nil;
    }
    NSArray *sessions = [[RFBConnectionManager sharedManager] sessions];
    for (Session *sess in sessions) {
        if ([sess isConnected]) {
            NSString *pName = [sess serverProfileName];
            if (pName && [pName isEqualToString:serverName]) {
                return sess;
            }
        }
    }
    return nil;
}

#pragma mark - NSTouchBarDelegate

- (nullable NSTouchBarItem *)touchBar:(NSTouchBar *)touchBar makeItemForIdentifier:(NSTouchBarItemIdentifier)identifier
{
    if ([identifier isEqualToString:cotvncTouchBarShowConnections]) {
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.customizationLabel = NSLocalizedString(@"TouchBarConnectionWindow", nil);
        
        NSImage *icon = nil;
        if (@available(macOS 11.0, *)) {
            icon = [NSImage imageWithSystemSymbolName:@"network" accessibilityDescription:NSLocalizedString(@"TouchBarConnectionsAccessibility", nil)];
        }
        if (!icon) {
            icon = [NSImage imageNamed:NSImageNameNetwork];
        }
        
        NSButton *btn = [NSButton buttonWithImage:icon target:self action:@selector(showConnectionWindowPressed:)];
        btn.imagePosition = NSImageOnly;
        item.view = btn;
        return item;
    }
    else if ([identifier isEqualToString:cotvncTouchBarServerScrubber]) {
        NSCustomTouchBarItem *item = [[NSCustomTouchBarItem alloc] initWithIdentifier:identifier];
        item.customizationLabel = NSLocalizedString(@"TouchBarServerConnections", nil);
        
        NSScrubber *scrubber = [[NSScrubber alloc] initWithFrame:NSMakeRect(0, 0, 400, 30)];
        scrubber.dataSource = self;
        scrubber.delegate = self;
        scrubber.mode = NSScrubberModeFree;
        scrubber.showsAdditionalContentIndicators = YES;
        scrubber.selectionBackgroundStyle = nil;
        scrubber.selectionOverlayStyle = nil;
        
        NSScrubberFlowLayout *layout = [[NSScrubberFlowLayout alloc] init];
        layout.itemSpacing = 6.0;
        scrubber.scrubberLayout = layout;
        
        [scrubber registerClass:[NSScrubberTextItemView class] forItemIdentifier:@"ServerItem"];
        
        if (!mEntries) {
            mEntries = [self _buildScrubberEntries];
        }
        [mScrubbers addObject:scrubber];
        [self updateTouchBar];
        
        item.view = scrubber;
        return item;
    }
    
    return nil;
}

#pragma mark - Scrubber Entries

- (NSArray<TouchBarScrubberEntry *> *)_buildScrubberEntries
{
    NSMutableArray<TouchBarScrubberEntry *> *activeEntries = [NSMutableArray array];
    NSMutableSet<NSString *> *activeProfileNames = [NSMutableSet set];

    for (Session *sess in [[RFBConnectionManager sharedManager] sessions]) {
        if (![sess isConnected]) {
            continue;
        }
        NSString *pName = [sess serverProfileName];
        if (pName && [pName length] > 0) {
            [activeProfileNames addObject:pName];
        }
        NSString *label = [sess switcherDisplayTitle];
        if (!label || [label length] == 0) {
            label = NSLocalizedString(@"SessionBarFallbackTitle", @"Session");
        }
        TouchBarScrubberEntry *entry = [[TouchBarScrubberEntry alloc] init];
        entry.label = label;
        entry.title = [NSString stringWithFormat:@"🟢 %@", label];
        entry.session = sess;
        [activeEntries addObject:entry];
    }

    [activeEntries sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(TouchBarScrubberEntry *a, TouchBarScrubberEntry *b) {
        return [a.label caseInsensitiveCompare:b.label];
    }];

    NSMutableArray<TouchBarScrubberEntry *> *entries = [NSMutableArray arrayWithArray:activeEntries];

    NSArray<NSString *> *serverNames = [[ServerDataManager sharedInstance] sortedServerNames];
    for (NSString *serverName in serverNames) {
        if ([activeProfileNames containsObject:serverName]) {
            continue;
        }
        TouchBarScrubberEntry *entry = [[TouchBarScrubberEntry alloc] init];
        entry.label = serverName;
        entry.title = [NSString stringWithFormat:@"⚡️ %@", serverName];
        entry.serverName = serverName;
        [entries addObject:entry];
    }

    return [entries copy];
}

#pragma mark - NSScrubberDataSource

- (NSInteger)numberOfItemsForScrubber:(NSScrubber *)scrubber
{
    if (!mEntries) {
        mEntries = [self _buildScrubberEntries];
    }
    return (NSInteger)[mEntries count];
}

- (NSScrubberItemView *)scrubber:(NSScrubber *)scrubber viewForItemAtIndex:(NSInteger)index
{
    NSScrubberTextItemView *itemView = [scrubber makeItemWithIdentifier:@"ServerItem" owner:nil];
    if (!itemView) {
        itemView = [[NSScrubberTextItemView alloc] initWithFrame:NSMakeRect(0, 0, 100, 30)];
        itemView.identifier = @"ServerItem";
    }
    
    NSArray<TouchBarScrubberEntry *> *entries = mEntries;
    if (index >= 0 && index < (NSInteger)[entries count]) {
        itemView.textField.stringValue = entries[index].title ?: @"";
    } else {
        itemView.textField.stringValue = @"";
    }
    
    return itemView;
}

#pragma mark - NSScrubberDelegate & NSScrubberDelegateFlowLayout

- (NSSize)scrubber:(NSScrubber *)scrubber layout:(NSScrubberFlowLayout *)layout sizeForItemAtIndex:(NSInteger)index
{
    NSArray<TouchBarScrubberEntry *> *entries = mEntries;
    if (index < 0 || index >= (NSInteger)[entries count]) {
        return NSMakeSize(80.0, 30.0);
    }
    
    NSString *title = entries[index].title ?: @"";
    NSDictionary *attributes = @{ NSFontAttributeName: [NSFont systemFontOfSize:15.0] };
    NSSize textSize = [title sizeWithAttributes:attributes];
    CGFloat width = ceil(textSize.width) + 32.0;
    
    return NSMakeSize(MAX(width, 60.0), 30.0);
}

- (void)scrubber:(NSScrubber *)scrubber didSelectItemAtIndex:(NSInteger)index
{
    [self handleScrubberActionAtIndex:index];
}

- (void)scrubber:(NSScrubber *)scrubber didHighlightItemAtIndex:(NSInteger)index
{
    [self handleScrubberActionAtIndex:index];
}

- (void)handleScrubberActionAtIndex:(NSInteger)index
{
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (index == mLastActionIndex && (now - mLastActionTime) < 0.3) {
        return;
    }
    mLastActionIndex = index;
    mLastActionTime = now;
    
    NSArray<TouchBarScrubberEntry *> *entries = mEntries;
    if (index >= 0 && index < (NSInteger)[entries count]) {
        TouchBarScrubberEntry *entry = entries[index];
        Session *sess = entry.session;
        if (sess) {
            if ([sess isConnected]) {
                [[RFBConnectionManager sharedManager] activateSession:sess];
            } else {
                [self updateTouchBar];
            }
        } else if (entry.serverName) {
            NSString *serverName = entry.serverName;
            if ([[ServerDataManager sharedInstance] getServerWithName:serverName]) {
                [[RFBConnectionManager sharedManager] connectToSavedServerByName:serverName];
            } else {
                [self updateTouchBar];
            }
        } else {
            [self updateTouchBar];
        }
    }
}

#pragma mark - Touch Bar Actions

- (void)showConnectionWindowPressed:(id)sender
{
    [[RFBConnectionManager sharedManager] showConnectionDialog:nil];
    [NSApp activateIgnoringOtherApps:YES];
}

@end
