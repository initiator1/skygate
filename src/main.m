#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <ServiceManagement/ServiceManagement.h>
#import "Preferences.h"
#import "SkydiveController.h"
#import "CalibrationPanel.h"
#import "StatusToast.h"
#include <sys/file.h>

static NSString *formatDuration(double sec) {
    if (sec < 60.0) return [NSString stringWithFormat:@"%.0fs", sec];
    if (sec < 3600.0) return [NSString stringWithFormat:@"%.1fm", sec / 60.0];
    return [NSString stringWithFormat:@"%.1fh", sec / 3600.0];
}

@interface SGAppDelegate : NSObject <NSApplicationDelegate, SGSkydiveControllerDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSMenu *statusMenu;
@property (nonatomic, strong) SGSkydiveController *controller;

@property (nonatomic, strong) NSMenuItem *stateLineItem;
@property (nonatomic, strong) NSMenuItem *meterLineItem;
@property (nonatomic, strong) NSMenuItem *statsLineItem;
@property (nonatomic, strong) NSMenuItem *allowGuardedAppItem;
@property (nonatomic, strong) NSMenuItem *axStatusItem;
@property (nonatomic, strong) NSMenuItem *preRollStatusItem;
@property (nonatomic, strong) NSMenuItem *skydiveStatusItem;
@property (nonatomic, strong) NSMenuItem *pauseItem;

@property (nonatomic, strong) NSMenu *micMenu;
@property (nonatomic, strong) NSMenu *wakeModeMenu;
@property (nonatomic, strong) NSMenu *hotkeyMenu;
@property (nonatomic, strong) NSMenuItem *customHotkeyItem;
@property (nonatomic, strong) NSMenuItem *wakeWordModeItem;
@property (nonatomic, strong) NSMenuItem *anySpeechModeItem;
@property (nonatomic, strong) NSMenu *graceMenu;
@property (nonatomic, strong) NSMenu *idleMenu;
@property (nonatomic, strong) NSMenu *sensMenu;
@property (nonatomic, strong) NSMenu *suppressKeyMenu;

@property (nonatomic, strong) NSMenuItem *preRollToggleItem;
@property (nonatomic, strong) NSMenuItem *autoContinueUsageItem;
@property (nonatomic, strong) NSMenuItem *otherMicGuardItem;
@property (nonatomic, strong) NSMenuItem *ignoredAppsParentItem;
@property (nonatomic, strong) NSMenu *ignoredAppsMenu;
@property (nonatomic, strong) NSMenuItem *sysAudioGuardItem;
@property (nonatomic, strong) NSMenuItem *chimesToggleItem;
@property (nonatomic, strong) NSMenuItem *compactToggleItem;
@property (nonatomic, strong) NSMenuItem *loginToggleItem;
@property (nonatomic, strong) NSMenuItem *escFallbackItem;
@property (nonatomic, strong) NSMenuItem *customSensItem;
@property (nonatomic, strong) SGCalibrationPanelController *calibrationPanel;
@property (nonatomic, strong) SGStatusToast *statusToast;

@property (nonatomic, strong) NSString *logFilePath;
@property (nonatomic, strong) NSString *axDumpPath;
@property (nonatomic, strong) NSTimer *uiTimer;
@property (nonatomic, assign) double lastCountdown;
@end

static SGAppDelegate *gAppDelegate = nil;
static EventHotKeyRef gPauseHotKeyRef = NULL;
static int gLockFd = -1;

static OSStatus hotKeyHandler(EventHandlerCallRef nextHandler, EventRef theEvent, void *userData) {
    (void)nextHandler; (void)theEvent; (void)userData;
    dispatch_async(dispatch_get_main_queue(), ^{
        [gAppDelegate performSelector:@selector(onTogglePause:) withObject:nil];
    });
    return noErr;
}

@implementation SGAppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)notification {
    (void)notification;
    gAppDelegate = self;

    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Skygate"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    self.logFilePath = [dir stringByAppendingPathComponent:@"skygate.log"];
    self.axDumpPath  = [dir stringByAppendingPathComponent:@"ax-dump.txt"];
    [[NSFileManager defaultManager] createFileAtPath:self.logFilePath contents:nil attributes:nil];

    self.controller = [[SGSkydiveController alloc] init];
    self.controller.delegate = self;
    self.statusToast = [[SGStatusToast alloc] init];

    [self setupStatusItem];
    [self registerGlobalPauseHotkey];
    [self appendLog:@"Skygate v0.2.4 launched"];

    __weak typeof(self) weakSelf = self;
    [NSWorkspace.sharedWorkspace.notificationCenter addObserverForName:NSWorkspaceWillSleepNotification
                                                                object:nil
                                                                 queue:NSOperationQueue.mainQueue
                                                            usingBlock:^(NSNotification *n) {
        (void)n;
        [weakSelf.controller.audioEngine releaseBlackHoleRoute];
    }];

    [AVCaptureDevice requestAccessForMediaType:AVMediaTypeAudio completionHandler:^(BOOL granted) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (granted) {
                [weakSelf.controller start];
                [weakSelf appendLog:[NSString stringWithFormat:@"AXIsProcessTrusted = %@, BlackHole = %@",
                                     [weakSelf.controller isAccessibilityTrusted] ? @"YES" : @"NO",
                                     [weakSelf.controller.audioEngine isBlackHoleInstalled] ? @"YES" : @"NO"]];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                    [weakSelf showBlockerHeadsUpIncludeClosedSkydive:NO];
                });
            } else {
                [weakSelf appendLog:@"Microphone permission denied — enable Skygate in System Settings > Privacy & Security > Microphone"];
                weakSelf.statusItem.button.title = @"⚠️ Mic";
            }
            [weakSelf refreshLiveReadouts];
        });
    }];

    self.uiTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf refreshLiveReadouts];
    }];
    self.uiTimer.tolerance = 0.05;
}

- (void)applicationWillTerminate:(NSNotification *)notification {
    (void)notification;
    if (gPauseHotKeyRef) {
        UnregisterEventHotKey(gPauseHotKeyRef);
        gPauseHotKeyRef = NULL;
    }
    [self.uiTimer invalidate];
    [self.controller shutdown];
    [self appendLog:@"Skygate terminated cleanly"];
}

- (void)registerGlobalPauseHotkey {
    // Global Pause/Resume: Ctrl + Option + Shift + G (keycode 5 = 'G')
    EventTypeSpec spec = { kEventClassKeyboard, kEventHotKeyPressed };
    InstallApplicationEventHandler(&hotKeyHandler, 1, &spec, NULL, NULL);
    EventHotKeyID hkID = { 'SKYG', 1 };
    RegisterEventHotKey(5, controlKey | optionKey | shiftKey, hkID, GetApplicationEventTarget(), 0, &gPauseHotKeyRef);
}

#pragma mark - Menu Bar Construction

- (void)setupStatusItem {
    self.statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    [self updateStatusBarTitleForState:SGStatePaused countdown:0];

    NSMenu *menu = [[NSMenu alloc] init];
    menu.delegate = self;

    self.stateLineItem = [[NSMenuItem alloc] initWithTitle:@"State: Starting..." action:nil keyEquivalent:@""];
    self.stateLineItem.enabled = NO;
    [menu addItem:self.stateLineItem];

    self.meterLineItem = [[NSMenuItem alloc] initWithTitle:@"Mic: -- dBFS | Floor: -- dBFS" action:nil keyEquivalent:@""];
    self.meterLineItem.enabled = NO;
    [menu addItem:self.meterLineItem];

    self.statsLineItem = [[NSMenuItem alloc] initWithTitle:@"Saved: ~0s (0 auto-stops)" action:nil keyEquivalent:@""];
    self.statsLineItem.enabled = NO;
    [menu addItem:self.statsLineItem];

    self.allowGuardedAppItem = [[NSMenuItem alloc] initWithTitle:@"Allow Wake While App Uses Mic" action:@selector(onAllowGuardedApp:) keyEquivalent:@""];
    self.allowGuardedAppItem.target = self;
    self.allowGuardedAppItem.hidden = YES;
    [menu addItem:self.allowGuardedAppItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Setup / Health Checklist
    self.axStatusItem = [[NSMenuItem alloc] initWithTitle:@"Accessibility: Checking..." action:@selector(onRequestAccessibility:) keyEquivalent:@""];
    self.axStatusItem.target = self;
    [menu addItem:self.axStatusItem];

    self.preRollStatusItem = [[NSMenuItem alloc] initWithTitle:@"Pre-Roll: Checking..." action:@selector(onCopyBlackHoleInstall:) keyEquivalent:@""];
    self.preRollStatusItem.target = self;
    [menu addItem:self.preRollStatusItem];

    self.skydiveStatusItem = [[NSMenuItem alloc] initWithTitle:@"Skydive: Checking..." action:@selector(onLaunchSkydive:) keyEquivalent:@""];
    self.skydiveStatusItem.target = self;
    self.skydiveStatusItem.enabled = NO;
    [menu addItem:self.skydiveStatusItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Primary Control
    self.pauseItem = [[NSMenuItem alloc] initWithTitle:@"Pause Skygate  (⌃⌥⇧G · Right-Click)" action:@selector(onTogglePause:) keyEquivalent:@""];
    self.pauseItem.target = self;
    [menu addItem:self.pauseItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Submenus
    NSMenuItem *wakeModeParent = [[NSMenuItem alloc] initWithTitle:@"Wake Mode" action:nil keyEquivalent:@""];
    self.wakeModeMenu = [[NSMenu alloc] init];
    self.anySpeechModeItem = [[NSMenuItem alloc] initWithTitle:@"Any Speech (Quiet Room — Fastest)" action:@selector(onSelectWakeModeAnySpeech:) keyEquivalent:@""];
    self.anySpeechModeItem.target = self;
    [self.wakeModeMenu addItem:self.anySpeechModeItem];

    self.wakeWordModeItem = [[NSMenuItem alloc] initWithTitle:@"Wake Word Only (On-Device)" action:@selector(onSelectWakeModeWakeWord:) keyEquivalent:@""];
    self.wakeWordModeItem.target = self;
    [self.wakeModeMenu addItem:self.wakeWordModeItem];

    [self.wakeModeMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *phraseHdr = [[NSMenuItem alloc] initWithTitle:@"Wake Phrase:" action:nil keyEquivalent:@""];
    phraseHdr.enabled = NO;
    [self.wakeModeMenu addItem:phraseHdr];

    for (NSString *phrase in @[@"Skydive", @"Hey Skydive", @"Computer", @"Hey Sky"]) {
        NSMenuItem *pi = [[NSMenuItem alloc] initWithTitle:[NSString stringWithFormat:@"\"%@\"", phrase]
                                                    action:@selector(onSelectWakePhrase:)
                                             keyEquivalent:@""];
        pi.target = self;
        pi.representedObject = phrase;
        [self.wakeModeMenu addItem:pi];
    }
    NSMenuItem *customPhrase = [[NSMenuItem alloc] initWithTitle:@"Custom Wake Phrase…" action:@selector(onCustomWakePhrase:) keyEquivalent:@""];
    customPhrase.target = self;
    [self.wakeModeMenu addItem:customPhrase];
    wakeModeParent.submenu = self.wakeModeMenu;
    [menu addItem:wakeModeParent];

    NSMenuItem *micParent = [[NSMenuItem alloc] initWithTitle:@"Microphone" action:nil keyEquivalent:@""];
    self.micMenu = [[NSMenu alloc] init];
    micParent.submenu = self.micMenu;
    [menu addItem:micParent];

    NSMenuItem *hkParent = [[NSMenuItem alloc] initWithTitle:@"Skydive Launch Hotkey" action:nil keyEquivalent:@""];
    self.hotkeyMenu = [[NSMenu alloc] init];
    NSArray<NSArray *> *hkOpts = @[
        @[@"Ctrl + Space (Skydive default)", @(SGSkydiveHotkeyCtrlSpace)],
        @[@"Ctrl + Option + Space",          @(SGSkydiveHotkeyCtrlOptSpace)],
        @[@"Option + Space",                 @(SGSkydiveHotkeyOptSpace)],
        @[@"Cmd + Shift + Space",            @(SGSkydiveHotkeyCmdShiftSpace)]
    ];
    for (NSArray *o in hkOpts) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:o[0] action:@selector(onSelectHotkey:) keyEquivalent:@""];
        it.target = self; it.representedObject = o[1];
        [self.hotkeyMenu addItem:it];
    }
    self.customHotkeyItem = [[NSMenuItem alloc] initWithTitle:@"Custom" action:@selector(onSelectHotkey:) keyEquivalent:@""];
    self.customHotkeyItem.target = self;
    self.customHotkeyItem.representedObject = @(SGSkydiveHotkeyCustom);
    [self.hotkeyMenu addItem:self.customHotkeyItem];
    [self.hotkeyMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *recHk = [[NSMenuItem alloc] initWithTitle:@"Record Custom Hotkey…" action:@selector(onRecordCustomHotkey:) keyEquivalent:@""];
    recHk.target = self;
    [self.hotkeyMenu addItem:recHk];
    hkParent.submenu = self.hotkeyMenu;
    [menu addItem:hkParent];

    NSMenuItem *graceParent = [[NSMenuItem alloc] initWithTitle:@"Auto-Stop Grace Period" action:nil keyEquivalent:@""];
    self.graceMenu = [[NSMenu alloc] init];
    NSArray<NSArray *> *graceOpts = @[
        @[@"2.0 seconds (aggressive)", @(2.0)],
        @[@"3.5 seconds (default)",    @(3.5)],
        @[@"6.0 seconds (relaxed)",    @(6.0)],
        @[@"10.0 seconds",             @(10.0)],
        @[@"Off (manual stop only)",   @(0.0)]
    ];
    for (NSArray *o in graceOpts) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:o[0] action:@selector(onSelectGrace:) keyEquivalent:@""];
        it.target = self; it.representedObject = o[1];
        [self.graceMenu addItem:it];
    }
    graceParent.submenu = self.graceMenu;
    [menu addItem:graceParent];

    NSMenuItem *idleParent = [[NSMenuItem alloc] initWithTitle:@"Idle / Stuck Safety Timeout" action:nil keyEquivalent:@""];
    self.idleMenu = [[NSMenu alloc] init];
    for (NSNumber *sec in @[@6.0, @8.0, @12.0, @20.0]) {
        NSString *lbl = [NSString stringWithFormat:@"%.0f seconds%@", sec.doubleValue, sec.doubleValue == 8.0 ? @" (default)" : @""];
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:lbl action:@selector(onSelectIdle:) keyEquivalent:@""];
        it.target = self; it.representedObject = sec;
        [self.idleMenu addItem:it];
    }
    idleParent.submenu = self.idleMenu;
    [menu addItem:idleParent];

    NSMenuItem *sensParent = [[NSMenuItem alloc] initWithTitle:@"Voice Wake Sensitivity" action:nil keyEquivalent:@""];
    self.sensMenu = [[NSMenu alloc] init];
    NSArray<NSArray *> *sensOpts = @[
        @[@"Quiet Room (+10 dB / -52 dBFS)", @(SGSensitivityQuietRoom)],
        @[@"Normal (+14 dB / -46 dBFS)",     @(SGSensitivityNormal)],
        @[@"Strict (+18 dB / -38 dBFS)",     @(SGSensitivityStrict)]
    ];
    for (NSArray *o in sensOpts) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:o[0] action:@selector(onSelectSensitivity:) keyEquivalent:@""];
        it.target = self; it.representedObject = o[1];
        [self.sensMenu addItem:it];
    }
    self.customSensItem = [[NSMenuItem alloc] initWithTitle:@"Custom (Calibrated)" action:@selector(onOpenCalibration:) keyEquivalent:@""];
    self.customSensItem.target = self;
    self.customSensItem.representedObject = @(SGSensitivityCustom);
    [self.sensMenu addItem:self.customSensItem];
    [self.sensMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *calItem = [[NSMenuItem alloc] initWithTitle:@"Tune & Auto-Calibrate (Live Meter)…" action:@selector(onOpenCalibration:) keyEquivalent:@""];
    calItem.target = self;
    [self.sensMenu addItem:calItem];
    sensParent.submenu = self.sensMenu;
    [menu addItem:sensParent];

    NSMenuItem *supKeyParent = [[NSMenuItem alloc] initWithTitle:@"Hold-to-Suppress Key (Dictation)" action:nil keyEquivalent:@""];
    self.suppressKeyMenu = [[NSMenu alloc] init];
    NSArray<NSArray *> *supOpts = @[
        @[@"Right Option (default)", @(SGSuppressKeyRightOption)],
        @[@"Right Command",          @(SGSuppressKeyRightCommand)],
        @[@"Fn / Globe",             @(SGSuppressKeyFn)],
        @[@"Off",                    @(SGSuppressKeyOff)]
    ];
    for (NSArray *o in supOpts) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:o[0] action:@selector(onSelectSuppressKey:) keyEquivalent:@""];
        it.target = self; it.representedObject = o[1];
        [self.suppressKeyMenu addItem:it];
    }
    supKeyParent.submenu = self.suppressKeyMenu;
    [menu addItem:supKeyParent];

    [menu addItem:[NSMenuItem separatorItem]];

    // Feature Toggles
    self.preRollToggleItem = [[NSMenuItem alloc] initWithTitle:@"Zero-Clip Pre-Roll (BlackHole 2ch)" action:@selector(onTogglePreRoll:) keyEquivalent:@""];
    self.preRollToggleItem.target = self;
    [menu addItem:self.preRollToggleItem];

    self.autoContinueUsageItem = [[NSMenuItem alloc] initWithTitle:@"Auto-Click Usage 'Continue' Banner" action:@selector(onToggleAutoContinueUsage:) keyEquivalent:@""];
    self.autoContinueUsageItem.target = self;
    [menu addItem:self.autoContinueUsageItem];

    self.otherMicGuardItem = [[NSMenuItem alloc] initWithTitle:@"Auto-Pause During Calls & Dictation" action:@selector(onToggleOtherMicGuard:) keyEquivalent:@""];
    self.otherMicGuardItem.target = self;
    [menu addItem:self.otherMicGuardItem];

    self.ignoredAppsParentItem = [[NSMenuItem alloc] initWithTitle:@"Allowed Mic-Guard Apps" action:nil keyEquivalent:@""];
    self.ignoredAppsMenu = [[NSMenu alloc] init];
    self.ignoredAppsParentItem.submenu = self.ignoredAppsMenu;
    self.ignoredAppsParentItem.hidden = YES;
    [menu addItem:self.ignoredAppsParentItem];

    self.sysAudioGuardItem = [[NSMenuItem alloc] initWithTitle:@"Suppress Wake During System Audio" action:@selector(onToggleSysAudioGuard:) keyEquivalent:@""];
    self.sysAudioGuardItem.target = self;
    [menu addItem:self.sysAudioGuardItem];

    self.chimesToggleItem = [[NSMenuItem alloc] initWithTitle:@"Subtle Wake/Stop Sound Cues" action:@selector(onToggleChimes:) keyEquivalent:@""];
    self.chimesToggleItem.target = self;
    [menu addItem:self.chimesToggleItem];

    self.compactToggleItem = [[NSMenuItem alloc] initWithTitle:@"Compact Menu Bar Indicator" action:@selector(onToggleCompact:) keyEquivalent:@""];
    self.compactToggleItem.target = self;
    [menu addItem:self.compactToggleItem];

    self.loginToggleItem = [[NSMenuItem alloc] initWithTitle:@"Launch Skygate at Login" action:@selector(onToggleLoginItem:) keyEquivalent:@""];
    self.loginToggleItem.target = self;
    [menu addItem:self.loginToggleItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Advanced / Diagnostics Submenu
    NSMenuItem *advParent = [[NSMenuItem alloc] initWithTitle:@"Advanced & Diagnostics" action:nil keyEquivalent:@""];
    NSMenu *advMenu = [[NSMenu alloc] init];

    NSMenuItem *wakeNow = [[NSMenuItem alloc] initWithTitle:@"Test Wake Skydive Now" action:@selector(onWakeNow:) keyEquivalent:@""];
    wakeNow.target = self;
    [advMenu addItem:wakeNow];

    NSMenuItem *stopNow = [[NSMenuItem alloc] initWithTitle:@"Stop Skydive Now" action:@selector(onStopNow:) keyEquivalent:@""];
    stopNow.target = self;
    [advMenu addItem:stopNow];

    [advMenu addItem:[NSMenuItem separatorItem]];

    self.escFallbackItem = [[NSMenuItem alloc] initWithTitle:@"Allow Double-Esc Fallback Stop" action:@selector(onToggleEscFallback:) keyEquivalent:@""];
    self.escFallbackItem.target = self;
    [advMenu addItem:self.escFallbackItem];

    NSMenuItem *dumpAX = [[NSMenuItem alloc] initWithTitle:@"Dump Skydive UI Tree (AX)" action:@selector(onDumpAX:) keyEquivalent:@""];
    dumpAX.target = self;
    [advMenu addItem:dumpAX];

    NSMenuItem *openLog = [[NSMenuItem alloc] initWithTitle:@"Open Live Log" action:@selector(onOpenLog:) keyEquivalent:@""];
    openLog.target = self;
    [advMenu addItem:openLog];

    NSMenuItem *resetStats = [[NSMenuItem alloc] initWithTitle:@"Reset Lifetime Savings Stats" action:@selector(onResetStats:) keyEquivalent:@""];
    resetStats.target = self;
    [advMenu addItem:resetStats];

    advParent.submenu = advMenu;
    [menu addItem:advParent];

    [menu addItem:[NSMenuItem separatorItem]];

    NSMenuItem *about = [[NSMenuItem alloc] initWithTitle:@"Built by Douglas Baker (douglasbaker.net)" action:@selector(onOpenAuthorSite:) keyEquivalent:@""];
    about.target = self;
    [menu addItem:about];

    NSMenuItem *restart = [[NSMenuItem alloc] initWithTitle:@"Restart Skygate" action:@selector(onRestart:) keyEquivalent:@"r"];
    restart.target = self;
    [menu addItem:restart];

    NSMenuItem *quit = [[NSMenuItem alloc] initWithTitle:@"Quit Skygate" action:@selector(onQuit:) keyEquivalent:@"q"];
    quit.target = self;
    [menu addItem:quit];

    self.statusMenu = menu;
    self.statusItem.button.target = self;
    self.statusItem.button.action = @selector(onStatusItemClicked:);
    [self.statusItem.button sendActionOn:(NSEventMaskLeftMouseUp | NSEventMaskRightMouseUp)];
    self.statusItem.button.toolTip = @"Skygate - Left-click for menu, Right-click or Option-click to Pause/Resume";
    [self syncMenuState];
}

- (void)onStatusItemClicked:(id)sender {
    (void)sender;
    NSEvent *ev = NSApp.currentEvent;
    BOOL isRightClick = (ev.type == NSEventTypeRightMouseUp);
    BOOL isOptionClick = ((ev.modifierFlags & NSEventModifierFlagOption) != 0);
    if (isRightClick || isOptionClick) {
        [self onTogglePause:nil];
        return;
    }
    self.statusItem.menu = self.statusMenu;
    [self.statusItem.button performClick:nil];
}

- (void)rebuildMicMenu {
    [self.micMenu removeAllItems];
    NSString *pref = [SGPreferences shared].preferredMicName;

    NSMenuItem *autoItem = [[NSMenuItem alloc] initWithTitle:@"System Default (Auto)" action:@selector(onSelectMic:) keyEquivalent:@""];
    autoItem.target = self;
    autoItem.representedObject = @"";
    autoItem.state = (pref.length == 0) ? NSControlStateValueOn : NSControlStateValueOff;
    [self.micMenu addItem:autoItem];

    [self.micMenu addItem:[NSMenuItem separatorItem]];

    for (NSString *name in [self.controller.audioEngine availableInputDeviceNames]) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:name action:@selector(onSelectMic:) keyEquivalent:@""];
        it.target = self;
        it.representedObject = name;
        it.state = [pref isEqualToString:name] ? NSControlStateValueOn : NSControlStateValueOff;
        [self.micMenu addItem:it];
    }
}

- (void)rebuildIgnoredAppsMenu {
    [self.ignoredAppsMenu removeAllItems];
    NSArray<NSString *> *ignored = [SGPreferences shared].ignoredMicGuardApps;
    self.ignoredAppsParentItem.hidden = (ignored.count == 0);
    if (ignored.count == 0) return;

    NSMenuItem *hdr = [[NSMenuItem alloc] initWithTitle:@"Click an app to re-enable mic guard:" action:nil keyEquivalent:@""];
    hdr.enabled = NO;
    [self.ignoredAppsMenu addItem:hdr];
    [self.ignoredAppsMenu addItem:[NSMenuItem separatorItem]];

    for (NSString *appName in ignored) {
        NSMenuItem *it = [[NSMenuItem alloc] initWithTitle:appName action:@selector(onRemoveIgnoredMicGuardApp:) keyEquivalent:@""];
        it.target = self;
        it.representedObject = appName;
        it.state = NSControlStateValueOn;
        [self.ignoredAppsMenu addItem:it];
    }

    [self.ignoredAppsMenu addItem:[NSMenuItem separatorItem]];
    NSMenuItem *clearAll = [[NSMenuItem alloc] initWithTitle:@"Clear All Allowed Apps" action:@selector(onClearIgnoredMicGuardApps:) keyEquivalent:@""];
    clearAll.target = self;
    [self.ignoredAppsMenu addItem:clearAll];
}

- (NSImage *)menuBarSymbolNamed:(NSString *)symbolName {
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:14.0 weight:NSFontWeightMedium];
    NSImage *img = [NSImage imageWithSystemSymbolName:symbolName accessibilityDescription:@"Skygate"];
    if (img) {
        img = [img imageWithSymbolConfiguration:cfg] ?: img;
        img.template = YES;
    }
    return img;
}

- (void)updateStatusBarTitleForState:(SGState)state countdown:(double)countdown {
    BOOL compact = [SGPreferences shared].compactMenuBar;
    NSStatusBarButton *btn = self.statusItem.button;
    btn.imagePosition = NSImageLeft;

    switch (state) {
        case SGStatePaused:
            btn.image = [self menuBarSymbolNamed:@"pause.circle"];
            btn.title = compact ? @"" : @" Paused";
            btn.toolTip = @"Skygate Paused - Left-click for menu, Right-click or Option-click to Resume";
            self.stateLineItem.title = @"State: Paused (Mic closed)";
            break;
        case SGStateIdleArmed: {
            SGPreferences *p = [SGPreferences shared];
            SGAudioEngine *ae = self.controller.audioEngine;
            BOOL axOk = [self.controller isAccessibilityTrusted];
            if (!axOk) {
                btn.image = [self menuBarSymbolNamed:@"exclamationmark.triangle"];
                btn.title = compact ? @"" : @" Setup";
                btn.toolTip = @"Skygate needs Accessibility permission - Left-click to grant";
                self.stateLineItem.title = @"State: Needs Accessibility Permission";
            } else if (ae.isWakeSuppressed) {
                NSString *why = ae.suppressionReason.length > 0 ? ae.suppressionReason : @"Wake suppressed";
                btn.image = [self menuBarSymbolNamed:@"waveform.slash"];
                btn.title = compact ? @"" : @" Guarded";
                btn.toolTip = [NSString stringWithFormat:@"Skygate Guarded: %@ - Left-click for menu, Right-click to Pause", why];
                self.stateLineItem.title = [NSString stringWithFormat:@"State: Guarded (%@)", why];
            } else {
                btn.image = [self menuBarSymbolNamed:@"waveform"];
                btn.title = compact ? @"" : @" Skygate";
                btn.toolTip = @"Skygate Armed ($0 idle) - Left-click for menu, Right-click or Option-click to Pause";
                self.stateLineItem.title = (p.wakeMode == SGWakeModeWakeWord)
                    ? [NSString stringWithFormat:@"State: Armed - Wake Word \"%@\" ($0 burn)", p.wakeWordPhrase]
                    : @"State: Armed - Any Speech (Local VAD, $0 burn)";
            }
            break;
        }
        case SGStateWaking:
            btn.image = [self menuBarSymbolNamed:@"mic.fill"];
            btn.title = compact ? @"" : @" Waking…";
            btn.toolTip = @"Skygate Waking OpenAI Skydive";
            self.stateLineItem.title = @"State: Waking Skydive + Pre-Roll";
            break;
        case SGStateLiveListening:
            btn.image = [self menuBarSymbolNamed:@"waveform.circle.fill"];
            btn.title = compact ? @"" : @" Live";
            btn.toolTip = @"OpenAI Skydive Live (Listening)";
            self.stateLineItem.title = @"State: Skydive Live (Listening)";
            break;
        case SGStateLiveWorking:
            btn.image = [self menuBarSymbolNamed:@"gearshape.fill"];
            btn.title = compact ? @"" : @" Working";
            btn.toolTip = @"OpenAI Skydive Executing Task";
            self.stateLineItem.title = @"State: Skydive Executing Task";
            break;
        case SGStateAutoStopCountdown:
            btn.image = [self menuBarSymbolNamed:@"timer"];
            btn.title = compact
                ? [NSString stringWithFormat:@" %.0f", ceil(countdown)]
                : [NSString stringWithFormat:@" Stop %.0fs", ceil(countdown)];
            btn.toolTip = @"Skygate Auto-Stopping Skydive (speak to cancel)";
            self.stateLineItem.title = [NSString stringWithFormat:@"State: Done - Auto-Stopping in %.1fs (speak to cancel)", countdown];
            break;
    }
}

- (void)syncMenuState {
    SGPreferences *p = [SGPreferences shared];
    [self rebuildMicMenu];
    [self rebuildIgnoredAppsMenu];

    self.pauseItem.title = (self.controller.state == SGStatePaused)
        ? @"Resume Skygate  (⌃⌥⇧G · Right-Click)"
        : @"Pause Skygate  (⌃⌥⇧G · Right-Click)";

    self.preRollToggleItem.state = p.preRollEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.preRollToggleItem.enabled = [self.controller.audioEngine isBlackHoleInstalled];
    self.autoContinueUsageItem.state = p.autoContinueUsagePrompt ? NSControlStateValueOn : NSControlStateValueOff;
    self.otherMicGuardItem.state = p.suppressWhenOtherMicActive ? NSControlStateValueOn : NSControlStateValueOff;
    self.sysAudioGuardItem.state = p.suppressWhenSystemAudioActive ? NSControlStateValueOn : NSControlStateValueOff;
    self.chimesToggleItem.state  = p.audioChimesEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.compactToggleItem.state = p.compactMenuBar ? NSControlStateValueOn : NSControlStateValueOff;
    self.escFallbackItem.state   = p.allowEscFallback ? NSControlStateValueOn : NSControlStateValueOff;

    SMAppServiceStatus loginStatus = [SMAppService mainAppService].status;
    self.loginToggleItem.state = (loginStatus == SMAppServiceStatusEnabled) ? NSControlStateValueOn : NSControlStateValueOff;

    self.anySpeechModeItem.state = (p.wakeMode == SGWakeModeAnySpeech) ? NSControlStateValueOn : NSControlStateValueOff;
    self.wakeWordModeItem.state  = (p.wakeMode == SGWakeModeWakeWord) ? NSControlStateValueOn : NSControlStateValueOff;
    self.wakeWordModeItem.title  = [NSString stringWithFormat:@"Wake Word Only (\"%@\") — On-Device", p.wakeWordPhrase];
    for (NSMenuItem *it in self.wakeModeMenu.itemArray) {
        if ([it.representedObject isKindOfClass:[NSString class]]) {
            it.state = ([p.wakeWordPhrase caseInsensitiveCompare:(NSString *)it.representedObject] == NSOrderedSame)
                ? NSControlStateValueOn : NSControlStateValueOff;
        }
    }

    self.customHotkeyItem.title = [NSString stringWithFormat:@"Custom (%@)", p.customHotkeyLabel];
    for (NSMenuItem *it in self.hotkeyMenu.itemArray) {
        if (!it.representedObject) continue;
        it.state = ([it.representedObject integerValue] == p.skydiveHotkeyPreset) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    double g = p.autoStopEnabled ? p.postActionGraceSeconds : 0.0;
    for (NSMenuItem *it in self.graceMenu.itemArray) {
        it.state = (fabs([it.representedObject doubleValue] - g) < 0.05) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    for (NSMenuItem *it in self.idleMenu.itemArray) {
        it.state = (fabs([it.representedObject doubleValue] - p.idleFallbackSeconds) < 0.05) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    NSString *activeMic = self.controller.audioEngine.activeMicName;
    self.customSensItem.title = [NSString stringWithFormat:@"Custom (+%.0f dB / %.0f dBFS%@)",
                                 [p effectiveMarginAboveFloorDbForMic:activeMic],
                                 [p effectiveMinThresholdDbForMic:activeMic],
                                 [p hasCustomCalibrationForMic:activeMic] ? @" · Per-Mic" : @""];
    for (NSMenuItem *it in self.sensMenu.itemArray) {
        if (!it.representedObject) continue;
        it.state = ([it.representedObject integerValue] == p.sensitivity) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    for (NSMenuItem *it in self.suppressKeyMenu.itemArray) {
        it.state = ([it.representedObject integerValue] == p.suppressKeyMode) ? NSControlStateValueOn : NSControlStateValueOff;
    }

    [self updateStatusBarTitleForState:self.controller.state countdown:self.lastCountdown];
    [self refreshLiveReadouts];
}

- (void)refreshLiveReadouts {
    SGAudioEngine *ae = self.controller.audioEngine;
    SGPreferences *p = [SGPreferences shared];

    if (self.controller.state == SGStateIdleArmed) {
        [self updateStatusBarTitleForState:SGStateIdleArmed countdown:0];
    }

    if (ae.isCapturing) {
        NSString *tag = @"";
        if (ae.isWakeSuppressed) {
            tag = @" [GUARDED]";
        } else if (ae.isSpeechActive) {
            tag = @" [SPEECH]";
        }
        NSString *modePrefix = (p.preferredMicName.length == 0) ? @"Auto" : @"Pinned";
        self.meterLineItem.title = [NSString stringWithFormat:@"Mic (%@: %@): %.1f dBFS | Floor %.1f%@",
                                    modePrefix, ae.activeMicName, ae.lastRmsDb, ae.noiseFloorDb, tag];
    } else {
        self.meterLineItem.title = @"Mic: Closed (Paused)";
    }

    if (self.controller.state == SGStateIdleArmed && ae.isWakeSuppressed && ae.suppressionAppName.length > 0) {
        self.allowGuardedAppItem.hidden = NO;
        self.allowGuardedAppItem.title = [NSString stringWithFormat:@"Allow Wake While %@ Uses Mic", ae.suppressionAppName];
        self.allowGuardedAppItem.representedObject = ae.suppressionAppName;
    } else {
        self.allowGuardedAppItem.hidden = YES;
        self.allowGuardedAppItem.representedObject = nil;
    }

    self.statsLineItem.title = [NSString stringWithFormat:@"Saved: ~%@ (%ld auto-stops) | Active: %@",
                                formatDuration(p.lifetimeEstimatedSavedSeconds),
                                (long)p.lifetimeAutoStops,
                                formatDuration(p.lifetimeActiveSeconds)];

    BOOL axOk = [self.controller isAccessibilityTrusted];
    self.axStatusItem.title = axOk
        ? @"✓ Accessibility Granted"
        : @"⚠️ Grant Accessibility Permission…";
    self.axStatusItem.enabled = !axOk;

    BOOL bhOk = [ae isBlackHoleInstalled];
    self.preRollStatusItem.title = bhOk
        ? @"✓ Pre-Roll Ready (BlackHole 2ch)"
        : @"○ Pre-Roll Optional (Copy 'brew install blackhole-2ch')";
    self.preRollStatusItem.enabled = !bhOk;

    BOOL skyOk = [self.controller isSkydiveRunning];
    BOOL skyInstalled = [self.controller isSkydiveInstalled];
    if (skyOk) {
        self.skydiveStatusItem.title = @"✓ OpenAI Skydive Running";
        self.skydiveStatusItem.enabled = NO;
    } else if (skyInstalled) {
        self.skydiveStatusItem.title = @"○ Launch OpenAI Skydive (or auto-launches on wake)";
        self.skydiveStatusItem.enabled = YES;
    } else {
        self.skydiveStatusItem.title = @"⚠️ OpenAI Skydive Not Found";
        self.skydiveStatusItem.enabled = NO;
    }

    // Auto-dismiss an open blocker toast once that condition clears
    if (self.statusToast.isVisible) {
        NSString *tag = self.statusToast.activeTag;
        if (([tag isEqualToString:@"mic-guard"] && !ae.isWakeSuppressed) ||
            ([tag isEqualToString:@"ax"] && axOk) ||
            ([tag isEqualToString:@"skydive-closed"] && skyOk)) {
            [self.statusToast dismiss];
        }
    }
}

- (void)showBlockerHeadsUpIncludeClosedSkydive:(BOOL)includeClosedSkydive {
    if (self.controller.state != SGStateIdleArmed) return;
    SGAudioEngine *ae = self.controller.audioEngine;
    [ae refreshSuppressionStateNow];
    [self refreshLiveReadouts];

    __weak typeof(self) weakSelf = self;
    if (![self.controller isAccessibilityTrusted]) {
        [self.statusToast showAnchoredToStatusButton:self.statusItem.button
                                                 tag:@"ax"
                                          symbolName:@"exclamationmark.triangle.fill"
                                                tint:[NSColor systemOrangeColor]
                                               title:@"Accessibility Permission Needed"
                                            subtitle:@"Enable Skygate so it can wake & stop Skydive."
                                         actionTitle:@"Grant Access"
                                            duration:6.0
                                            onAction:^{
            [weakSelf onRequestAccessibility:nil];
        }];
        return;
    }

    if (ae.isWakeSuppressed) {
        NSString *app = ae.suppressionAppName;
        if (app.length > 0) {
            NSString *btnTitle = (app.length <= 12)
                ? [NSString stringWithFormat:@"Allow %@", app]
                : @"Allow App";
            [self.statusToast showAnchoredToStatusButton:self.statusItem.button
                                                     tag:@"mic-guard"
                                              symbolName:@"waveform.slash"
                                                    tint:[NSColor systemOrangeColor]
                                                   title:[NSString stringWithFormat:@"Guarded by %@", app]
                                                subtitle:[NSString stringWithFormat:@"%@ has the mic open, so wake is paused.", app]
                                             actionTitle:btnTitle
                                                duration:5.5
                                                onAction:^{
                [weakSelf allowMicGuardAppNamed:app];
            }];
        } else {
            NSString *why = ae.suppressionReason.length > 0 ? ae.suppressionReason : @"Voice wake is currently suppressed.";
            [self.statusToast showAnchoredToStatusButton:self.statusItem.button
                                                     tag:@"mic-guard"
                                              symbolName:@"waveform.slash"
                                                    tint:[NSColor systemOrangeColor]
                                                   title:@"Skygate Guarded"
                                                subtitle:why
                                             actionTitle:nil
                                                duration:4.5
                                                onAction:nil];
        }
        return;
    }

    if (![self.controller isSkydiveInstalled]) {
        [self.statusToast showAnchoredToStatusButton:self.statusItem.button
                                                 tag:@"skydive-missing"
                                          symbolName:@"exclamationmark.triangle.fill"
                                                tint:[NSColor systemOrangeColor]
                                               title:@"OpenAI Skydive Not Found"
                                            subtitle:@"Install Skydive so Skygate can wake it."
                                         actionTitle:nil
                                            duration:5.0
                                            onAction:nil];
        return;
    }

    if (includeClosedSkydive && ![self.controller isSkydiveRunning]) {
        [self.statusToast showAnchoredToStatusButton:self.statusItem.button
                                                 tag:@"skydive-closed"
                                          symbolName:@"arrow.up.forward.app"
                                                tint:[NSColor systemBlueColor]
                                               title:@"Skydive Is Closed"
                                            subtitle:@"Auto-launches on speech, or open it now."
                                         actionTitle:@"Launch"
                                            duration:4.5
                                            onAction:^{
            [weakSelf onLaunchSkydive:nil];
        }];
    }
}

- (void)allowMicGuardAppNamed:(NSString *)appName {
    if (appName.length == 0) return;
    [[SGPreferences shared] addIgnoredMicGuardApp:appName];
    [self appendLog:[NSString stringWithFormat:@"Added '%@' to mic-guard allowlist", appName]];
    [self.controller.audioEngine refreshSuppressionStateNow];
    [self syncMenuState];
    [self.statusToast showAnchoredToStatusButton:self.statusItem.button
                                             tag:@"info"
                                      symbolName:@"checkmark.circle.fill"
                                            tint:[NSColor systemGreenColor]
                                           title:[NSString stringWithFormat:@"Allowed %@", appName]
                                        subtitle:@"Skygate is now armed while this app runs."
                                     actionTitle:nil
                                        duration:2.6
                                        onAction:nil];
}

- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    [self syncMenuState];
}

- (void)menuDidClose:(NSMenu *)menu {
    (void)menu;
    self.statusItem.menu = nil;
}

#pragma mark - Actions

- (void)openAccessibilitySettingsAndPrompt {
    NSDictionary *opts = @{(__bridge id)kAXTrustedCheckOptionPrompt: @YES};
    AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef)opts);
    NSURL *url = [NSURL URLWithString:@"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"];
    if (url) [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)onRequestAccessibility:(id)sender {
    (void)sender;
    [self openAccessibilitySettingsAndPrompt];
    [self appendLog:@"Opened macOS Accessibility permission helper"];

    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.alertStyle = NSAlertStyleInformational;
    alert.messageText = @"Enable Accessibility for Skygate";
    alert.informativeText =
        @"1. In System Settings → Privacy & Security → Accessibility, turn Skygate ON.\n\n"
        @"2. Already ON, but Skygate still shows a warning? After rebuilding or updating an app, macOS can keep a stale permission entry. Click \"Reset Stale Entry\" below (or select Skygate and click the '−' button in System Settings), then re-enable Skygate and click Restart Skygate.";
    [alert addButtonWithTitle:@"Open Accessibility Settings"];
    [alert addButtonWithTitle:@"Reset Stale Entry & Re-Prompt"];
    [alert addButtonWithTitle:@"Close"];

    NSModalResponse resp = [alert runModal];
    if (resp == NSAlertFirstButtonReturn) {
        [self openAccessibilitySettingsAndPrompt];
    } else if (resp == NSAlertSecondButtonReturn) {
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"io.github.initiator1.skygate";
        NSTask *reset = [[NSTask alloc] init];
        reset.executableURL = [NSURL fileURLWithPath:@"/usr/bin/tccutil"];
        reset.arguments = @[@"reset", @"Accessibility", bid];
        [reset launchAndReturnError:NULL];
        [reset waitUntilExit];
        [self appendLog:[NSString stringWithFormat:@"Reset stale Accessibility TCC entry for %@ (exit=%d)", bid, reset.terminationStatus]];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(300 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [self openAccessibilitySettingsAndPrompt];
        });
    }
}

- (void)onCopyBlackHoleInstall:(id)sender {
    (void)sender;
    NSPasteboard *pb = [NSPasteboard generalPasteboard];
    [pb clearContents];
    [pb setString:@"brew install blackhole-2ch" forType:NSPasteboardTypeString];
    [self appendLog:@"Copied 'brew install blackhole-2ch' to clipboard"];
}

- (void)onTogglePause:(id)sender {
    (void)sender;
    BOOL willResume = (self.controller.state == SGStatePaused);
    if (!willResume) {
        [self.statusToast dismiss];
    }
    [self.controller setPaused:!willResume];
    [self syncMenuState];
    if (willResume) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(250 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [weakSelf showBlockerHeadsUpIncludeClosedSkydive:YES];
        });
    }
}

- (void)onAllowGuardedApp:(NSMenuItem *)sender {
    NSString *appName = (NSString *)sender.representedObject;
    [self allowMicGuardAppNamed:appName];
}

- (void)onRemoveIgnoredMicGuardApp:(NSMenuItem *)sender {
    NSString *appName = (NSString *)sender.representedObject;
    if (appName.length == 0) return;
    [[SGPreferences shared] removeIgnoredMicGuardApp:appName];
    [self appendLog:[NSString stringWithFormat:@"Removed '%@' from mic-guard allowlist", appName]];
    [self.controller.audioEngine refreshSuppressionStateNow];
    [self syncMenuState];
}

- (void)onClearIgnoredMicGuardApps:(id)sender {
    (void)sender;
    [SGPreferences shared].ignoredMicGuardApps = @[];
    [self appendLog:@"Cleared mic-guard allowlist"];
    [self.controller.audioEngine refreshSuppressionStateNow];
    [self syncMenuState];
}

- (void)onLaunchSkydive:(id)sender {
    (void)sender;
    [self.controller launchSkydiveApp];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        [weakSelf refreshLiveReadouts];
    });
}

- (void)onSelectMic:(NSMenuItem *)sender {
    [SGPreferences shared].preferredMicName = (NSString *)sender.representedObject ?: @"";
    [self.controller.audioEngine restartLocalCapture];
    [self syncMenuState];
}

- (void)onSelectWakeModeAnySpeech:(id)sender {
    (void)sender;
    [SGPreferences shared].wakeMode = SGWakeModeAnySpeech;
    [self.controller.wakeWordEngine cancel];
    [self appendLog:@"Wake Mode set to Any Speech (Quiet Room VAD)"];
    [self syncMenuState];
}

- (void)onSelectWakeModeWakeWord:(id)sender {
    (void)sender;
    SGWakeWordEngine *ww = self.controller.wakeWordEngine;
    if (![ww isOnDeviceRecognitionAvailable]) {
        [NSApp activateIgnoringOtherApps:YES];
        NSAlert *a = [[NSAlert alloc] init];
        a.messageText = @"On-Device Speech Recognition Unavailable";
        a.informativeText = @"Enable Dictation or download an on-device English speech model in macOS System Settings → Keyboard → Dictation to use Wake-Word Mode.";
        [a runModal];
        return;
    }
    if (![ww isAuthorized]) {
        __weak typeof(self) weakSelf = self;
        [ww requestAuthorization:^(BOOL granted) {
            if (granted) {
                [SGPreferences shared].wakeMode = SGWakeModeWakeWord;
                [weakSelf appendLog:[NSString stringWithFormat:@"Wake Mode enabled: On-Device Wake Word '%@'", [SGPreferences shared].wakeWordPhrase]];
            } else {
                [weakSelf appendLog:@"Speech Recognition permission denied — remaining in Any Speech mode"];
            }
            [weakSelf syncMenuState];
        }];
        return;
    }
    [SGPreferences shared].wakeMode = SGWakeModeWakeWord;
    [self appendLog:[NSString stringWithFormat:@"Wake Mode set to On-Device Wake Word '%@'", [SGPreferences shared].wakeWordPhrase]];
    [self syncMenuState];
}

- (void)onSelectWakePhrase:(NSMenuItem *)sender {
    NSString *phrase = (NSString *)sender.representedObject;
    if (phrase.length > 0) {
        [SGPreferences shared].wakeWordPhrase = phrase;
        [self appendLog:[NSString stringWithFormat:@"Wake phrase set to '%@'", phrase]];
        if ([SGPreferences shared].wakeMode != SGWakeModeWakeWord) {
            [self onSelectWakeModeWakeWord:nil];
        } else {
            [self syncMenuState];
        }
    }
}

- (void)onCustomWakePhrase:(id)sender {
    (void)sender;
    [NSApp activateIgnoringOtherApps:YES];
    NSAlert *alert = [[NSAlert alloc] init];
    alert.messageText = @"Custom Wake Phrase";
    alert.informativeText = @"Enter the wake word or short phrase Skygate should listen for locally before waking Skydive (e.g. \"Skydive\", \"Hey Computer\", \"Jarvis\"):";
    [alert addButtonWithTitle:@"Save & Enable"];
    [alert addButtonWithTitle:@"Cancel"];

    NSTextField *input = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 0, 260, 24)];
    input.stringValue = [SGPreferences shared].wakeWordPhrase;
    alert.accessoryView = input;
    alert.window.initialFirstResponder = input;

    if ([alert runModal] == NSAlertFirstButtonReturn) {
        NSString *val = [input.stringValue stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (val.length > 0) {
            [SGPreferences shared].wakeWordPhrase = val;
            [self appendLog:[NSString stringWithFormat:@"Custom wake phrase set to '%@'", val]];
            [self onSelectWakeModeWakeWord:nil];
        }
    }
}

static NSString *formatHotkeyLabel(CGEventFlags flags, unsigned short keyCode, NSString *chars) {
    NSMutableString *s = [NSMutableString string];
    if (flags & kCGEventFlagMaskControl)   [s appendString:@"Ctrl + "];
    if (flags & kCGEventFlagMaskAlternate) [s appendString:@"Option + "];
    if (flags & kCGEventFlagMaskShift)     [s appendString:@"Shift + "];
    if (flags & kCGEventFlagMaskCommand)   [s appendString:@"Cmd + "];

    NSString *keyName = nil;
    if (keyCode == 49) keyName = @"Space";
    else if (keyCode == 36) keyName = @"Return";
    else if (keyCode == 48) keyName = @"Tab";
    else if (keyCode == 51) keyName = @"Delete";
    else if (chars.length > 0) keyName = [chars uppercaseString];
    else keyName = [NSString stringWithFormat:@"Key#%u", keyCode];

    [s appendString:keyName];
    return s;
}

- (void)onRecordCustomHotkey:(id)sender {
    (void)sender;
    [NSApp activateIgnoringOtherApps:YES];

    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 380, 124)
                                                styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.title = @"Record Custom Skydive Hotkey";
    panel.level = NSFloatingWindowLevel;

    NSTextField *lbl = [[NSTextField alloc] initWithFrame:NSMakeRect(20, 44, 340, 56)];
    lbl.stringValue = @"Press your desired Skydive shortcut now\n(must include Ctrl, Option, or Cmd — press Esc to cancel)";
    lbl.alignment = NSTextAlignmentCenter;
    lbl.editable = NO; lbl.bezeled = NO; lbl.drawsBackground = NO;
    lbl.font = [NSFont systemFontOfSize:13 weight:NSFontWeightMedium];
    [panel.contentView addSubview:lbl];

    [panel center];

    __block id monitor = nil;
    __weak typeof(self) weakSelf = self;
    monitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskKeyDown handler:^NSEvent *(NSEvent *ev) {
        if (ev.keyCode == 53) { // Escape cancels
            [NSApp stopModalWithCode:NSModalResponseCancel];
            return nil;
        }
        NSEventModifierFlags m = ev.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
        CGEventFlags cgFlags = 0;
        if (m & NSEventModifierFlagControl) cgFlags |= kCGEventFlagMaskControl;
        if (m & NSEventModifierFlagOption)  cgFlags |= kCGEventFlagMaskAlternate;
        if (m & NSEventModifierFlagShift)   cgFlags |= kCGEventFlagMaskShift;
        if (m & NSEventModifierFlagCommand) cgFlags |= kCGEventFlagMaskCommand;
        if ((cgFlags & (kCGEventFlagMaskControl | kCGEventFlagMaskAlternate | kCGEventFlagMaskCommand)) == 0) {
            return nil; // Require at least one primary modifier
        }

        NSString *label = formatHotkeyLabel(cgFlags, ev.keyCode, ev.charactersIgnoringModifiers);
        SGPreferences *p = [SGPreferences shared];
        p.customHotkeyKeyCode = ev.keyCode;
        p.customHotkeyFlags   = (uint64_t)cgFlags;
        p.customHotkeyLabel   = label;
        p.skydiveHotkeyPreset = SGSkydiveHotkeyCustom;
        [weakSelf appendLog:[NSString stringWithFormat:@"Recorded custom Skydive hotkey: %@ (code=%u)", label, ev.keyCode]];
        [NSApp stopModalWithCode:NSModalResponseOK];
        return nil;
    }];

    [NSApp runModalForWindow:panel];
    if (monitor) [NSEvent removeMonitor:monitor];
    [panel close];
    [self syncMenuState];
}

- (void)onSelectHotkey:(NSMenuItem *)sender {
    [SGPreferences shared].skydiveHotkeyPreset = (SGSkydiveHotkeyPreset)[sender.representedObject integerValue];
    [self appendLog:[NSString stringWithFormat:@"Skydive hotkey set to %@", [[SGPreferences shared] skydiveHotkeyDisplayName]]];
    [self syncMenuState];
}

- (void)onSelectGrace:(NSMenuItem *)sender {
    double v = [sender.representedObject doubleValue];
    if (v <= 0.0) {
        [SGPreferences shared].autoStopEnabled = NO;
    } else {
        [SGPreferences shared].autoStopEnabled = YES;
        [SGPreferences shared].postActionGraceSeconds = v;
    }
    [self syncMenuState];
}

- (void)onSelectIdle:(NSMenuItem *)sender {
    [SGPreferences shared].idleFallbackSeconds = [sender.representedObject doubleValue];
    [self syncMenuState];
}

- (void)onSelectSensitivity:(NSMenuItem *)sender {
    [[SGPreferences shared] applySensitivityPreset:(SGSensitivity)[sender.representedObject integerValue]];
    [self.controller.audioEngine reloadPreferences];
    [self syncMenuState];
}

- (void)onOpenCalibration:(id)sender {
    (void)sender;
    if (!self.calibrationPanel) {
        __weak typeof(self) weakSelf = self;
        self.calibrationPanel = [[SGCalibrationPanelController alloc] initWithAudioEngine:self.controller.audioEngine
                                                                                 onUpdate:^{
            [weakSelf syncMenuState];
        }];
    }
    [self.calibrationPanel showPanel];
}

- (void)onSelectSuppressKey:(NSMenuItem *)sender {
    [SGPreferences shared].suppressKeyMode = (SGSuppressKeyMode)[sender.representedObject integerValue];
    [self syncMenuState];
}

- (void)onTogglePreRoll:(id)sender {
    (void)sender;
    [SGPreferences shared].preRollEnabled = ![SGPreferences shared].preRollEnabled;
    [self.controller.audioEngine reloadPreferences];
    [self syncMenuState];
}

- (void)onToggleAutoContinueUsage:(id)sender {
    (void)sender;
    SGPreferences *p = [SGPreferences shared];
    p.autoContinueUsagePrompt = !p.autoContinueUsagePrompt;
    [self appendLog:[NSString stringWithFormat:@"Auto-Click Usage 'Continue' Banner: %@", p.autoContinueUsagePrompt ? @"ON" : @"OFF"]];
    [self syncMenuState];
}

- (void)onToggleOtherMicGuard:(id)sender {
    (void)sender;
    [SGPreferences shared].suppressWhenOtherMicActive = ![SGPreferences shared].suppressWhenOtherMicActive;
    [self syncMenuState];
}

- (void)onToggleSysAudioGuard:(id)sender {
    (void)sender;
    [SGPreferences shared].suppressWhenSystemAudioActive = ![SGPreferences shared].suppressWhenSystemAudioActive;
    [self syncMenuState];
}

- (void)onToggleChimes:(id)sender {
    (void)sender;
    [SGPreferences shared].audioChimesEnabled = ![SGPreferences shared].audioChimesEnabled;
    [self syncMenuState];
}

- (void)onToggleCompact:(id)sender {
    (void)sender;
    [SGPreferences shared].compactMenuBar = ![SGPreferences shared].compactMenuBar;
    [self syncMenuState];
}

- (void)onToggleLoginItem:(id)sender {
    (void)sender;
    SMAppService *svc = [SMAppService mainAppService];
    NSError *err = nil;
    if (svc.status == SMAppServiceStatusEnabled) {
        [svc unregisterAndReturnError:&err];
    } else {
        [svc registerAndReturnError:&err];
    }
    if (err) {
        [self appendLog:[NSString stringWithFormat:@"Launch-at-Login update failed: %@", err.localizedDescription]];
    }
    [self syncMenuState];
}

- (void)onToggleEscFallback:(id)sender {
    (void)sender;
    [SGPreferences shared].allowEscFallback = ![SGPreferences shared].allowEscFallback;
    [self syncMenuState];
}

- (void)onWakeNow:(id)sender { (void)sender; [self.controller triggerManualWake]; }
- (void)onStopNow:(id)sender { (void)sender; [self.controller triggerManualStop]; }

- (void)onDumpAX:(id)sender {
    (void)sender;
    NSString *dump = [self.controller dumpSkydiveAXTree];
    [dump writeToFile:self.axDumpPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:self.axDumpPath]];
}

- (void)onOpenLog:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL fileURLWithPath:self.logFilePath]];
}

- (void)onResetStats:(id)sender {
    (void)sender;
    SGPreferences *p = [SGPreferences shared];
    p.lifetimeActiveSeconds = 0;
    p.lifetimeAutoStops = 0;
    p.lifetimeEstimatedSavedSeconds = 0;
    [self refreshLiveReadouts];
}

- (void)onOpenAuthorSite:(id)sender {
    (void)sender;
    NSURL *url = [NSURL URLWithString:@"https://douglasbaker.net"];
    if (url) [NSWorkspace.sharedWorkspace openURL:url];
}

- (void)onRestart:(id)sender {
    (void)sender;
    NSString *bundlePath = NSBundle.mainBundle.bundlePath;
    [self appendLog:[NSString stringWithFormat:@"Restarting Skygate (%@)...", bundlePath]];
    [self.controller shutdown];
    if (gLockFd >= 0) {
        flock(gLockFd, LOCK_UN);
        close(gLockFd);
        gLockFd = -1;
    }
    NSTask *relaunch = [[NSTask alloc] init];
    relaunch.executableURL = [NSURL fileURLWithPath:@"/bin/sh"];
    relaunch.arguments = @[@"-c", @"sleep 0.35; /usr/bin/open \"$1\"", @"--", bundlePath];
    [relaunch launchAndReturnError:NULL];
    [NSApp terminate:nil];
}

- (void)onQuit:(id)sender {
    (void)sender;
    [NSApp terminate:nil];
}

#pragma mark - SGSkydiveControllerDelegate

- (void)controllerDidChangeState:(SGState)state countdownSec:(double)countdownSec {
    self.lastCountdown = countdownSec;
    [self updateStatusBarTitleForState:state countdown:countdownSec];
}

- (void)controllerDidLog:(NSString *)line {
    [self appendLog:line];
}

- (void)appendLog:(NSString *)msg {
    static NSDateFormatter *df = nil;
    if (!df) {
        df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm:ss.SSS";
    }
    NSString *entry = [NSString stringWithFormat:@"[%@] %@\n", [df stringFromDate:[NSDate date]], msg];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:self.logFilePath];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
}

@end

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc >= 2 && strcmp(argv[1], "--stop-skydive") == 0) {
            SGSkydiveController *c = [[SGSkydiveController alloc] init];
            if ([c isSkydiveLiveViaAX]) {
                [c triggerManualStop];
                printf("Sent Stop Skydive via AX\n");
            } else {
                printf("Skydive already in standby\n");
            }
            return 0;
        }

        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Skygate"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        NSString *lockPath = [dir stringByAppendingPathComponent:@"skygate.lock"];
        gLockFd = open(lockPath.fileSystemRepresentation, O_CREAT | O_RDWR | O_CLOEXEC, 0600);
        if (gLockFd < 0 || flock(gLockFd, LOCK_EX | LOCK_NB) != 0) {
            return 0; // Single-instance guard
        }

        NSApplication *app = [NSApplication sharedApplication];
        app.activationPolicy = NSApplicationActivationPolicyAccessory;
        SGAppDelegate *delegate = [[SGAppDelegate alloc] init];
        app.delegate = delegate;

        static dispatch_source_t sigTermSrc;
        signal(SIGTERM, SIG_IGN);
        sigTermSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, dispatch_get_main_queue());
        dispatch_source_set_event_handler(sigTermSrc, ^{ [NSApp terminate:nil]; });
        dispatch_resume(sigTermSrc);

        [app run];
    }
    return 0;
}
