#import <Cocoa/Cocoa.h>
#import <AVFoundation/AVFoundation.h>
#import <ApplicationServices/ApplicationServices.h>
#import <Carbon/Carbon.h>
#import <ServiceManagement/ServiceManagement.h>
#import "Preferences.h"
#import "SkydiveController.h"
#import "CalibrationPanel.h"
#include <sys/file.h>

static NSString *formatDuration(double sec) {
    if (sec < 60.0) return [NSString stringWithFormat:@"%.0fs", sec];
    if (sec < 3600.0) return [NSString stringWithFormat:@"%.1fm", sec / 60.0];
    return [NSString stringWithFormat:@"%.1fh", sec / 3600.0];
}

@interface SGAppDelegate : NSObject <NSApplicationDelegate, SGSkydiveControllerDelegate, NSMenuDelegate>
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) SGSkydiveController *controller;

@property (nonatomic, strong) NSMenuItem *stateLineItem;
@property (nonatomic, strong) NSMenuItem *meterLineItem;
@property (nonatomic, strong) NSMenuItem *statsLineItem;
@property (nonatomic, strong) NSMenuItem *axStatusItem;
@property (nonatomic, strong) NSMenuItem *preRollStatusItem;
@property (nonatomic, strong) NSMenuItem *skydiveStatusItem;
@property (nonatomic, strong) NSMenuItem *pauseItem;

@property (nonatomic, strong) NSMenu *micMenu;
@property (nonatomic, strong) NSMenu *hotkeyMenu;
@property (nonatomic, strong) NSMenu *graceMenu;
@property (nonatomic, strong) NSMenu *idleMenu;
@property (nonatomic, strong) NSMenu *sensMenu;
@property (nonatomic, strong) NSMenu *suppressKeyMenu;

@property (nonatomic, strong) NSMenuItem *preRollToggleItem;
@property (nonatomic, strong) NSMenuItem *otherMicGuardItem;
@property (nonatomic, strong) NSMenuItem *sysAudioGuardItem;
@property (nonatomic, strong) NSMenuItem *chimesToggleItem;
@property (nonatomic, strong) NSMenuItem *compactToggleItem;
@property (nonatomic, strong) NSMenuItem *loginToggleItem;
@property (nonatomic, strong) NSMenuItem *escFallbackItem;
@property (nonatomic, strong) NSMenuItem *customSensItem;
@property (nonatomic, strong) SGCalibrationPanelController *calibrationPanel;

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

    [self setupStatusItem];
    [self registerGlobalPauseHotkey];
    [self appendLog:@"Skygate v0.1.0 launched"];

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

    [menu addItem:[NSMenuItem separatorItem]];

    // Setup / Health Checklist
    self.axStatusItem = [[NSMenuItem alloc] initWithTitle:@"Accessibility: Checking..." action:@selector(onRequestAccessibility:) keyEquivalent:@""];
    self.axStatusItem.target = self;
    [menu addItem:self.axStatusItem];

    self.preRollStatusItem = [[NSMenuItem alloc] initWithTitle:@"Pre-Roll: Checking..." action:@selector(onCopyBlackHoleInstall:) keyEquivalent:@""];
    self.preRollStatusItem.target = self;
    [menu addItem:self.preRollStatusItem];

    self.skydiveStatusItem = [[NSMenuItem alloc] initWithTitle:@"Skydive: Checking..." action:nil keyEquivalent:@""];
    self.skydiveStatusItem.enabled = NO;
    [menu addItem:self.skydiveStatusItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Primary Control
    self.pauseItem = [[NSMenuItem alloc] initWithTitle:@"Pause Skygate  (⌃⌥⇧G)" action:@selector(onTogglePause:) keyEquivalent:@""];
    self.pauseItem.target = self;
    [menu addItem:self.pauseItem];

    [menu addItem:[NSMenuItem separatorItem]];

    // Submenus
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

    self.otherMicGuardItem = [[NSMenuItem alloc] initWithTitle:@"Auto-Pause During Calls & Dictation" action:@selector(onToggleOtherMicGuard:) keyEquivalent:@""];
    self.otherMicGuardItem.target = self;
    [menu addItem:self.otherMicGuardItem];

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

    self.statusItem.menu = menu;
    [self syncMenuState];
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
            self.stateLineItem.title = @"State: Paused (Mic closed)";
            break;
        case SGStateIdleArmed:
            btn.image = [self menuBarSymbolNamed:@"waveform"];
            btn.title = compact ? @"" : @" Skygate";
            self.stateLineItem.title = @"State: Armed (Local VAD, $0 burn)";
            break;
        case SGStateWaking:
            btn.image = [self menuBarSymbolNamed:@"mic.fill"];
            btn.title = compact ? @"" : @" Waking…";
            self.stateLineItem.title = @"State: Waking Skydive + Pre-Roll";
            break;
        case SGStateLiveListening:
            btn.image = [self menuBarSymbolNamed:@"waveform.circle.fill"];
            btn.title = compact ? @"" : @" Live";
            self.stateLineItem.title = @"State: Skydive Live (Listening)";
            break;
        case SGStateLiveWorking:
            btn.image = [self menuBarSymbolNamed:@"gearshape.fill"];
            btn.title = compact ? @"" : @" Working";
            self.stateLineItem.title = @"State: Skydive Executing Task";
            break;
        case SGStateAutoStopCountdown:
            btn.image = [self menuBarSymbolNamed:@"timer"];
            btn.title = compact
                ? [NSString stringWithFormat:@" %.0f", ceil(countdown)]
                : [NSString stringWithFormat:@" Stop %.0fs", ceil(countdown)];
            self.stateLineItem.title = [NSString stringWithFormat:@"State: Done — Auto-Stopping in %.1fs (speak to cancel)", countdown];
            break;
    }
}

- (void)syncMenuState {
    SGPreferences *p = [SGPreferences shared];
    [self rebuildMicMenu];

    self.pauseItem.title = (self.controller.state == SGStatePaused)
        ? @"Resume Skygate  (⌃⌥⇧G)"
        : @"Pause Skygate  (⌃⌥⇧G)";

    self.preRollToggleItem.state = p.preRollEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.preRollToggleItem.enabled = [self.controller.audioEngine isBlackHoleInstalled];
    self.otherMicGuardItem.state = p.suppressWhenOtherMicActive ? NSControlStateValueOn : NSControlStateValueOff;
    self.sysAudioGuardItem.state = p.suppressWhenSystemAudioActive ? NSControlStateValueOn : NSControlStateValueOff;
    self.chimesToggleItem.state  = p.audioChimesEnabled ? NSControlStateValueOn : NSControlStateValueOff;
    self.compactToggleItem.state = p.compactMenuBar ? NSControlStateValueOn : NSControlStateValueOff;
    self.escFallbackItem.state   = p.allowEscFallback ? NSControlStateValueOn : NSControlStateValueOff;

    SMAppServiceStatus loginStatus = [SMAppService mainAppService].status;
    self.loginToggleItem.state = (loginStatus == SMAppServiceStatusEnabled) ? NSControlStateValueOn : NSControlStateValueOff;

    for (NSMenuItem *it in self.hotkeyMenu.itemArray) {
        it.state = ([it.representedObject integerValue] == p.skydiveHotkeyPreset) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    double g = p.autoStopEnabled ? p.postActionGraceSeconds : 0.0;
    for (NSMenuItem *it in self.graceMenu.itemArray) {
        it.state = (fabs([it.representedObject doubleValue] - g) < 0.05) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    for (NSMenuItem *it in self.idleMenu.itemArray) {
        it.state = (fabs([it.representedObject doubleValue] - p.idleFallbackSeconds) < 0.05) ? NSControlStateValueOn : NSControlStateValueOff;
    }
    self.customSensItem.title = [NSString stringWithFormat:@"Custom (+%.0f dB / %.0f dBFS)",
                                 p.customMarginAboveFloorDb, p.customMinThresholdDb];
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

    if (ae.isCapturing) {
        if (ae.isWakeSuppressed && ae.suppressionReason.length > 0) {
            self.meterLineItem.title = [NSString stringWithFormat:@"Guarded: %@", ae.suppressionReason];
        } else {
            NSString *tag = ae.isSpeechActive ? @" [SPEECH]" : @"";
            self.meterLineItem.title = [NSString stringWithFormat:@"Mic (%@): %.1f dBFS | Floor %.1f%@",
                                        ae.activeMicName, ae.lastRmsDb, ae.noiseFloorDb, tag];
        }
    } else {
        self.meterLineItem.title = @"Mic: Closed (Paused)";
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
    self.skydiveStatusItem.title = skyOk
        ? @"✓ OpenAI Skydive Detected"
        : @"○ OpenAI Skydive Not Running";
}

- (void)menuWillOpen:(NSMenu *)menu {
    (void)menu;
    [self syncMenuState];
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
    [self.controller setPaused:(self.controller.state != SGStatePaused)];
    [self syncMenuState];
}

- (void)onSelectMic:(NSMenuItem *)sender {
    [SGPreferences shared].preferredMicName = (NSString *)sender.representedObject ?: @"";
    [self.controller.audioEngine restartLocalCapture];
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
