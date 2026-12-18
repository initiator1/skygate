#import "Preferences.h"

static NSString *const kPrefMicName               = @"preferredMicName";
static NSString *const kPrefSensitivity           = @"sensitivity";
static NSString *const kPrefCustomMinDb           = @"customMinThresholdDb";
static NSString *const kPrefCustomMarginDb        = @"customMarginAboveFloorDb";
static NSString *const kPrefPerMicCalibrations    = @"perMicCalibrations";
static NSString *const kPrefPostActionGrace       = @"postActionGraceSeconds";
static NSString *const kPrefIdleFallback          = @"idleFallbackSeconds";
static NSString *const kPrefAutoStopEnabled       = @"autoStopEnabled";
static NSString *const kPrefPreRollEnabled        = @"preRollEnabled";
static NSString *const kPrefSuppressOtherMic      = @"suppressWhenOtherMicActive";
static NSString *const kPrefSuppressSystemAudio   = @"suppressWhenSystemAudioActive";
static NSString *const kPrefSuppressKeyMode       = @"suppressKeyMode";
static NSString *const kPrefSkydiveHotkeyPreset   = @"skydiveHotkeyPreset";
static NSString *const kPrefCustomHotkeyKeyCode   = @"customHotkeyKeyCode";
static NSString *const kPrefCustomHotkeyFlags     = @"customHotkeyFlags";
static NSString *const kPrefCustomHotkeyLabel     = @"customHotkeyLabel";
static NSString *const kPrefWakeMode              = @"wakeMode";
static NSString *const kPrefWakeWordPhrase        = @"wakeWordPhrase";
static NSString *const kPrefAllowEscFallback      = @"allowEscFallback";
static NSString *const kPrefAutoContinueUsage     = @"autoContinueUsagePrompt";
static NSString *const kPrefAudioChimesEnabled    = @"audioChimesEnabled";
static NSString *const kPrefCompactMenuBar        = @"compactMenuBar";
static NSString *const kPrefReplaySettleDelayMs   = @"replaySettleDelayMs";
static NSString *const kPrefIgnoredMicGuardApps   = @"ignoredMicGuardApps";
static NSString *const kPrefLifetimeActiveSec     = @"lifetimeActiveSeconds";
static NSString *const kPrefLifetimeAutoStops     = @"lifetimeAutoStops";
static NSString *const kPrefLifetimeSavedSec      = @"lifetimeEstimatedSavedSeconds";

@implementation SGPreferences

+ (instancetype)shared {
    static SGPreferences *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[SGPreferences alloc] init];
    });
    return inst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        [[NSUserDefaults standardUserDefaults] registerDefaults:@{
            kPrefMicName: @"",
            kPrefSensitivity: @(SGSensitivityNormal),
            kPrefCustomMinDb: @(-46.0),
            kPrefCustomMarginDb: @(14.0),
            kPrefPostActionGrace: @(3.5),
            kPrefIdleFallback: @(8.0),
            kPrefAutoStopEnabled: @YES,
            kPrefPreRollEnabled: @YES,
            kPrefSuppressOtherMic: @YES,
            kPrefSuppressSystemAudio: @NO,
            kPrefSuppressKeyMode: @(SGSuppressKeyRightOption),
            kPrefSkydiveHotkeyPreset: @(SGSkydiveHotkeyCtrlSpace),
            kPrefCustomHotkeyKeyCode: @(49),
            kPrefCustomHotkeyFlags: @((uint64_t)(kCGEventFlagMaskControl | kCGEventFlagMaskAlternate)),
            kPrefCustomHotkeyLabel: @"Ctrl + Option + Space",
            kPrefWakeMode: @(SGWakeModeAnySpeech),
            kPrefWakeWordPhrase: @"Skydive",
            kPrefAllowEscFallback: @YES,
            kPrefAutoContinueUsage: @YES,
            kPrefAudioChimesEnabled: @NO,
            kPrefCompactMenuBar: @NO,
            kPrefReplaySettleDelayMs: @(120),
            kPrefIgnoredMicGuardApps: @[],
            kPrefLifetimeActiveSec: @(0.0),
            kPrefLifetimeAutoStops: @(0),
            kPrefLifetimeSavedSec: @(0.0)
        }];
    }
    return self;
}

- (NSUserDefaults *)ud { return [NSUserDefaults standardUserDefaults]; }

- (NSString *)preferredMicName { return [self.ud stringForKey:kPrefMicName] ?: @""; }
- (void)setPreferredMicName:(NSString *)v { [self.ud setObject:(v ?: @"") forKey:kPrefMicName]; }

- (SGSensitivity)sensitivity { return (SGSensitivity)[self.ud integerForKey:kPrefSensitivity]; }
- (void)setSensitivity:(SGSensitivity)v { [self.ud setInteger:v forKey:kPrefSensitivity]; }

- (double)customMinThresholdDb { return [self.ud doubleForKey:kPrefCustomMinDb]; }
- (void)setCustomMinThresholdDb:(double)v {
    double clamped = fmax(-65.0, fmin(-20.0, v));
    [self.ud setDouble:clamped forKey:kPrefCustomMinDb];
}

- (double)customMarginAboveFloorDb { return [self.ud doubleForKey:kPrefCustomMarginDb]; }
- (void)setCustomMarginAboveFloorDb:(double)v {
    double clamped = fmax(6.0, fmin(24.0, v));
    [self.ud setDouble:clamped forKey:kPrefCustomMarginDb];
}

- (double)effectiveMinThresholdDb {
    return [self effectiveMinThresholdDbForMic:nil];
}

- (double)effectiveMarginAboveFloorDb {
    return [self effectiveMarginAboveFloorDbForMic:nil];
}

- (NSDictionary *)calibrationEntryForMic:(NSString *)micName {
    if (!micName.length) return nil;
    NSDictionary *all = [self.ud dictionaryForKey:kPrefPerMicCalibrations];
    id entry = all[micName];
    return [entry isKindOfClass:[NSDictionary class]] ? (NSDictionary *)entry : nil;
}

- (BOOL)hasCustomCalibrationForMic:(NSString *)micName {
    return [self calibrationEntryForMic:micName] != nil;
}

- (double)effectiveMinThresholdDbForMic:(NSString *)micName {
    switch (self.sensitivity) {
        case SGSensitivityQuietRoom: return -52.0;
        case SGSensitivityNormal:    return -46.0;
        case SGSensitivityStrict:    return -38.0;
        case SGSensitivityCustom: {
            NSDictionary *entry = [self calibrationEntryForMic:micName];
            NSNumber *n = entry[@"minDb"];
            return n ? n.doubleValue : self.customMinThresholdDb;
        }
    }
    return -46.0;
}

- (double)effectiveMarginAboveFloorDbForMic:(NSString *)micName {
    switch (self.sensitivity) {
        case SGSensitivityQuietRoom: return 10.0;
        case SGSensitivityNormal:    return 14.0;
        case SGSensitivityStrict:    return 18.0;
        case SGSensitivityCustom: {
            NSDictionary *entry = [self calibrationEntryForMic:micName];
            NSNumber *n = entry[@"marginDb"];
            return n ? n.doubleValue : self.customMarginAboveFloorDb;
        }
    }
    return 14.0;
}

- (void)saveCalibrationMinDb:(double)minDb marginDb:(double)marginDb forMic:(NSString *)micName {
    double cMin = fmax(-65.0, fmin(-20.0, minDb));
    double cMargin = fmax(6.0, fmin(24.0, marginDb));
    self.sensitivity = SGSensitivityCustom;
    self.customMinThresholdDb = cMin;
    self.customMarginAboveFloorDb = cMargin;
    if (micName.length > 0) {
        NSMutableDictionary *all = [[self.ud dictionaryForKey:kPrefPerMicCalibrations] mutableCopy] ?: [NSMutableDictionary dictionary];
        all[micName] = @{ @"minDb": @(cMin), @"marginDb": @(cMargin) };
        [self.ud setObject:all forKey:kPrefPerMicCalibrations];
    }
}

- (void)applySensitivityPreset:(SGSensitivity)preset {
    self.sensitivity = preset;
    if (preset == SGSensitivityQuietRoom) {
        self.customMinThresholdDb = -52.0;
        self.customMarginAboveFloorDb = 10.0;
    } else if (preset == SGSensitivityNormal) {
        self.customMinThresholdDb = -46.0;
        self.customMarginAboveFloorDb = 14.0;
    } else if (preset == SGSensitivityStrict) {
        self.customMinThresholdDb = -38.0;
        self.customMarginAboveFloorDb = 18.0;
    }
}

- (double)postActionGraceSeconds { return [self.ud doubleForKey:kPrefPostActionGrace]; }
- (void)setPostActionGraceSeconds:(double)v { [self.ud setDouble:v forKey:kPrefPostActionGrace]; }

- (double)idleFallbackSeconds { return [self.ud doubleForKey:kPrefIdleFallback]; }
- (void)setIdleFallbackSeconds:(double)v { [self.ud setDouble:v forKey:kPrefIdleFallback]; }

- (BOOL)autoStopEnabled { return [self.ud boolForKey:kPrefAutoStopEnabled]; }
- (void)setAutoStopEnabled:(BOOL)v { [self.ud setBool:v forKey:kPrefAutoStopEnabled]; }

- (BOOL)preRollEnabled { return [self.ud boolForKey:kPrefPreRollEnabled]; }
- (void)setPreRollEnabled:(BOOL)v { [self.ud setBool:v forKey:kPrefPreRollEnabled]; }

- (BOOL)suppressWhenOtherMicActive { return [self.ud boolForKey:kPrefSuppressOtherMic]; }
- (void)setSuppressWhenOtherMicActive:(BOOL)v { [self.ud setBool:v forKey:kPrefSuppressOtherMic]; }

- (BOOL)suppressWhenSystemAudioActive { return [self.ud boolForKey:kPrefSuppressSystemAudio]; }
- (void)setSuppressWhenSystemAudioActive:(BOOL)v { [self.ud setBool:v forKey:kPrefSuppressSystemAudio]; }

- (SGSuppressKeyMode)suppressKeyMode { return (SGSuppressKeyMode)[self.ud integerForKey:kPrefSuppressKeyMode]; }
- (void)setSuppressKeyMode:(SGSuppressKeyMode)v { [self.ud setInteger:v forKey:kPrefSuppressKeyMode]; }

- (SGSkydiveHotkeyPreset)skydiveHotkeyPreset { return (SGSkydiveHotkeyPreset)[self.ud integerForKey:kPrefSkydiveHotkeyPreset]; }
- (void)setSkydiveHotkeyPreset:(SGSkydiveHotkeyPreset)v { [self.ud setInteger:v forKey:kPrefSkydiveHotkeyPreset]; }

- (NSInteger)customHotkeyKeyCode { return [self.ud integerForKey:kPrefCustomHotkeyKeyCode]; }
- (void)setCustomHotkeyKeyCode:(NSInteger)v { [self.ud setInteger:v forKey:kPrefCustomHotkeyKeyCode]; }

- (uint64_t)customHotkeyFlags { return (uint64_t)[[self.ud objectForKey:kPrefCustomHotkeyFlags] unsignedLongLongValue]; }
- (void)setCustomHotkeyFlags:(uint64_t)v { [self.ud setObject:@(v) forKey:kPrefCustomHotkeyFlags]; }

- (NSString *)customHotkeyLabel { return [self.ud stringForKey:kPrefCustomHotkeyLabel] ?: @"Custom"; }
- (void)setCustomHotkeyLabel:(NSString *)v { [self.ud setObject:(v ?: @"Custom") forKey:kPrefCustomHotkeyLabel]; }

- (SGWakeMode)wakeMode { return (SGWakeMode)[self.ud integerForKey:kPrefWakeMode]; }
- (void)setWakeMode:(SGWakeMode)v { [self.ud setInteger:v forKey:kPrefWakeMode]; }

- (NSString *)wakeWordPhrase {
    NSString *s = [[self.ud stringForKey:kPrefWakeWordPhrase] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return s.length ? s : @"Skydive";
}
- (void)setWakeWordPhrase:(NSString *)v {
    NSString *trimmed = [(v ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    [self.ud setObject:(trimmed.length ? trimmed : @"Skydive") forKey:kPrefWakeWordPhrase];
}

- (BOOL)allowEscFallback { return [self.ud boolForKey:kPrefAllowEscFallback]; }
- (void)setAllowEscFallback:(BOOL)v { [self.ud setBool:v forKey:kPrefAllowEscFallback]; }

- (BOOL)autoContinueUsagePrompt { return [self.ud boolForKey:kPrefAutoContinueUsage]; }
- (void)setAutoContinueUsagePrompt:(BOOL)v { [self.ud setBool:v forKey:kPrefAutoContinueUsage]; }

- (BOOL)audioChimesEnabled { return [self.ud boolForKey:kPrefAudioChimesEnabled]; }
- (void)setAudioChimesEnabled:(BOOL)v { [self.ud setBool:v forKey:kPrefAudioChimesEnabled]; }

- (BOOL)compactMenuBar { return [self.ud boolForKey:kPrefCompactMenuBar]; }
- (void)setCompactMenuBar:(BOOL)v { [self.ud setBool:v forKey:kPrefCompactMenuBar]; }

- (int)replaySettleDelayMs { return (int)[self.ud integerForKey:kPrefReplaySettleDelayMs]; }
- (void)setReplaySettleDelayMs:(int)v { [self.ud setInteger:v forKey:kPrefReplaySettleDelayMs]; }

- (NSArray<NSString *> *)ignoredMicGuardApps {
    NSArray *raw = [self.ud arrayForKey:kPrefIgnoredMicGuardApps];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (id item in raw) {
        if ([item isKindOfClass:[NSString class]]) {
            NSString *trimmed = [(NSString *)item stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (trimmed.length > 0) [out addObject:trimmed];
        }
    }
    return [out copy];
}

- (void)setIgnoredMicGuardApps:(NSArray<NSString *> *)apps {
    [self.ud setObject:(apps ?: @[]) forKey:kPrefIgnoredMicGuardApps];
}

- (BOOL)isMicGuardAppIgnored:(NSString *)appName {
    if (appName.length == 0) return NO;
    for (NSString *entry in self.ignoredMicGuardApps) {
        if ([entry caseInsensitiveCompare:appName] == NSOrderedSame) return YES;
    }
    return NO;
}

- (void)addIgnoredMicGuardApp:(NSString *)appName {
    NSString *trimmed = [(appName ?: @"") stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0 || [self isMicGuardAppIgnored:trimmed]) return;
    NSMutableArray<NSString *> *next = [self.ignoredMicGuardApps mutableCopy];
    [next addObject:trimmed];
    [next sortUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
    self.ignoredMicGuardApps = next;
}

- (void)removeIgnoredMicGuardApp:(NSString *)appName {
    if (appName.length == 0) return;
    NSMutableArray<NSString *> *next = [NSMutableArray array];
    for (NSString *entry in self.ignoredMicGuardApps) {
        if ([entry caseInsensitiveCompare:appName] != NSOrderedSame) {
            [next addObject:entry];
        }
    }
    self.ignoredMicGuardApps = next;
}

- (double)lifetimeActiveSeconds { return [self.ud doubleForKey:kPrefLifetimeActiveSec]; }
- (void)setLifetimeActiveSeconds:(double)v { [self.ud setDouble:v forKey:kPrefLifetimeActiveSec]; }

- (NSInteger)lifetimeAutoStops { return [self.ud integerForKey:kPrefLifetimeAutoStops]; }
- (void)setLifetimeAutoStops:(NSInteger)v { [self.ud setInteger:v forKey:kPrefLifetimeAutoStops]; }

- (double)lifetimeEstimatedSavedSeconds { return [self.ud doubleForKey:kPrefLifetimeSavedSec]; }
- (void)setLifetimeEstimatedSavedSeconds:(double)v { [self.ud setDouble:v forKey:kPrefLifetimeSavedSec]; }

- (CGKeyCode)skydiveHotkeyKeyCode {
    if (self.skydiveHotkeyPreset == SGSkydiveHotkeyCustom) {
        return (CGKeyCode)self.customHotkeyKeyCode;
    }
    return 49; // Space bar across built-in presets
}

- (CGEventFlags)skydiveHotkeyFlags {
    switch (self.skydiveHotkeyPreset) {
        case SGSkydiveHotkeyCtrlSpace:     return kCGEventFlagMaskControl;
        case SGSkydiveHotkeyCtrlOptSpace:  return kCGEventFlagMaskControl | kCGEventFlagMaskAlternate;
        case SGSkydiveHotkeyOptSpace:      return kCGEventFlagMaskAlternate;
        case SGSkydiveHotkeyCmdShiftSpace: return kCGEventFlagMaskCommand | kCGEventFlagMaskShift;
        case SGSkydiveHotkeyCustom:        return (CGEventFlags)self.customHotkeyFlags;
    }
    return kCGEventFlagMaskControl;
}

- (NSString *)skydiveHotkeyDisplayName {
    switch (self.skydiveHotkeyPreset) {
        case SGSkydiveHotkeyCtrlSpace:     return @"Ctrl + Space";
        case SGSkydiveHotkeyCtrlOptSpace:  return @"Ctrl + Option + Space";
        case SGSkydiveHotkeyOptSpace:      return @"Option + Space";
        case SGSkydiveHotkeyCmdShiftSpace: return @"Cmd + Shift + Space";
        case SGSkydiveHotkeyCustom:        return self.customHotkeyLabel;
    }
    return @"Ctrl + Space";
}

- (CGKeyCode)suppressKeyCode {
    switch (self.suppressKeyMode) {
        case SGSuppressKeyOff:          return UINT16_MAX;
        case SGSuppressKeyRightOption:  return 61;
        case SGSuppressKeyRightCommand: return 54;
        case SGSuppressKeyFn:           return 63;
    }
    return UINT16_MAX;
}

@end
