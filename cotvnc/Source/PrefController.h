//
//  PrefController.h
//  Chicken of the VNC
//
//  Created by Jason Harris on 8/18/04.
//  Copyright 2004 Geekspiff. All rights reserved.
//

#import <Cocoa/Cocoa.h>
#import "rfbproto.h"

extern NSString * const cotvncFullScreenBarPrefsDidChangeNotification;
extern NSString * const cotvncLowPowerModeDidChangeNotification;

typedef NS_ENUM(NSInteger, LowPowerModeSetting) {
	LowPowerModeSettingOff = 0,
	LowPowerModeSettingAuto = 1,
	LowPowerModeSettingOn = 2,
};

typedef NS_ENUM(NSInteger, FullScreenControlBarEdge) {
	FullScreenControlBarEdgeTop = 0,
	FullScreenControlBarEdgeBottom = 1,
	FullScreenControlBarEdgeLeft = 2,
	FullScreenControlBarEdgeRight = 3,
};

@interface PrefController : NSObject {
	IBOutlet NSWindow *mWindow;

	IBOutlet NSSlider *mFrontInverseCPUSlider;
	IBOutlet NSSlider *mOtherInverseCPUSlider;
	IBOutlet NSButton *mShowFullScreenBarCheckbox;
	IBOutlet NSButton *mAutoCollapseFullScreenBarCheckbox;
	IBOutlet NSPopUpButton *mLowPowerModePopup;
	IBOutlet NSButton *mLowPowerOnBatteryCheckbox;
	CFRunLoopSourceRef mPowerSourceRunLoopSource;
	BOOL mLastEffectiveLowPowerMode;
	NSArray *mTopLevelObjects;
}

	// Creation
+ (id)sharedController;

	// Settings

- (float)frontFrameBufferUpdateSeconds;
- (float)otherFrameBufferUpdateSeconds;
- (float)gammaCorrection;
- (void)getLocalPixelFormat:(rfbPixelFormat*)pf;
- (id)defaultFrameBufferClass;
- (float)maxPossibleFrameBufferUpdateSeconds;
- (NSDictionary *)hostInfo;
- (void)setHostInfo: (NSDictionary *)hostInfo;
- (NSDictionary *)profileDict;
- (NSDictionary *)defaultProfileDict;
- (void)setProfileDict: (NSDictionary *)dict;
- (BOOL)autoReconnect;
- (NSTimeInterval)intervalBeforeReconnect;
- (BOOL)showFullScreenControlBar;
- (void)setShowFullScreenControlBar:(BOOL)show;
- (BOOL)autoCollapseFullScreenControlBar;
- (void)setAutoCollapseFullScreenControlBar:(BOOL)autoCollapse;
- (BOOL)fullScreenControlBarOnBottomEdge;
- (void)setFullScreenControlBarOnBottomEdge:(BOOL)bottomEdge;
- (FullScreenControlBarEdge)fullScreenControlBarEdge;
- (void)setFullScreenControlBarEdge:(FullScreenControlBarEdge)edge;
- (double)fullScreenControlBarNormalizedX;
- (void)setFullScreenControlBarNormalizedX:(double)normalizedX;
- (FullScreenControlBarEdge)fullScreenControlBarEdgeForScreenKey:(nullable NSString *)screenKey;
- (void)setFullScreenControlBarEdge:(FullScreenControlBarEdge)edge forScreenKey:(nullable NSString *)screenKey;
- (double)fullScreenControlBarNormalizedPositionForScreenKey:(nullable NSString *)screenKey;
- (void)setFullScreenControlBarNormalizedPosition:(double)normalizedPos forScreenKey:(nullable NSString *)screenKey;
- (LowPowerModeSetting)lowPowerModeSetting;
- (void)setLowPowerModeSetting:(LowPowerModeSetting)setting;
- (BOOL)lowPowerOnBattery;
- (void)setLowPowerOnBattery:(BOOL)enabled;
- (BOOL)isLowPowerModeEffective;
- (float)lowPowerFrontFrameInterval;
- (float)lowPowerBoostFrameInterval;
- (float)lowPowerOtherFrameInterval;

	// Preferences Window
- (void)showWindow;

	// Action Methods
- (IBAction)frontInverseCPUSliderChanged: (NSSlider *)sender;
- (IBAction)otherInverseCPUSliderChanged: (NSSlider *)sender;
- (IBAction)showFullScreenBarChanged:(NSButton *)sender;
- (IBAction)autoCollapseFullScreenBarChanged:(NSButton *)sender;
- (IBAction)lowPowerModeSettingChanged:(id)sender;
- (IBAction)lowPowerOnBatteryChanged:(NSButton *)sender;

@end
