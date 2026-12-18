#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

typedef NS_ENUM(NSInteger, SGSensitivity) {
    SGSensitivityQuietRoom = 0, // +10 dB above floor, min -52 dBFS
    SGSensitivityNormal    = 1, // +14 dB above floor, min -46 dBFS
    SGSensitivityStrict    = 2, // +18 dB above floor, min -38 dBFS
    SGSensitivityCustom    = 3  // User-tuned or auto-calibrated dB values
};

typedef NS_ENUM(NSInteger, SGSkydiveHotkeyPreset) {
    SGSkydiveHotkeyCtrlSpace      = 0, // Control + Space (OpenAI default)
    SGSkydiveHotkeyCtrlOptSpace   = 1, // Control + Option + Space
    SGSkydiveHotkeyOptSpace       = 2, // Option + Space
    SGSkydiveHotkeyCmdShiftSpace  = 3, // Command + Shift + Space
    SGSkydiveHotkeyCustom         = 4  // User-recorded arbitrary key combo
};

typedef NS_ENUM(NSInteger, SGWakeMode) {
    SGWakeModeAnySpeech = 0, // Quiet-room VAD (instant, zero speech-recognition CPU)
    SGWakeModeWakeWord  = 1  // On-device Apple SFSpeechRecognizer wake phrase gate
};

typedef NS_ENUM(NSInteger, SGSuppressKeyMode) {
    SGSuppressKeyOff          = 0,
    SGSuppressKeyRightOption  = 1, // Keycode 61 (common dictation push-to-talk)
    SGSuppressKeyRightCommand = 2, // Keycode 54
    SGSuppressKeyFn           = 3  // Keycode 63
};

@interface SGPreferences : NSObject

+ (instancetype)shared;

@property (nonatomic, copy) NSString *preferredMicName; // Empty string = System Default (Auto)
@property (nonatomic, assign) SGSensitivity sensitivity;
@property (nonatomic, assign) double customMinThresholdDb;    // -65 to -20 dBFS (default -46)
@property (nonatomic, assign) double customMarginAboveFloorDb;// +6 to +24 dB (default +14)
@property (nonatomic, assign) double postActionGraceSeconds;
@property (nonatomic, assign) double idleFallbackSeconds;
@property (nonatomic, assign) BOOL autoStopEnabled;
@property (nonatomic, assign) BOOL preRollEnabled;
@property (nonatomic, assign) BOOL suppressWhenOtherMicActive;
@property (nonatomic, assign) BOOL suppressWhenSystemAudioActive;
@property (nonatomic, assign) SGSuppressKeyMode suppressKeyMode;
@property (nonatomic, assign) SGSkydiveHotkeyPreset skydiveHotkeyPreset;
@property (nonatomic, assign) NSInteger customHotkeyKeyCode;
@property (nonatomic, assign) uint64_t customHotkeyFlags;
@property (nonatomic, copy) NSString *customHotkeyLabel;
@property (nonatomic, assign) SGWakeMode wakeMode;
@property (nonatomic, copy) NSString *wakeWordPhrase;
@property (nonatomic, assign) BOOL allowEscFallback;
@property (nonatomic, assign) BOOL autoContinueUsagePrompt;
@property (nonatomic, assign) BOOL audioChimesEnabled;
@property (nonatomic, assign) BOOL compactMenuBar;
@property (nonatomic, assign) int replaySettleDelayMs;
@property (nonatomic, copy) NSArray<NSString *> *ignoredMicGuardApps;

// Lifetime persisted stats
@property (nonatomic, assign) double lifetimeActiveSeconds;
@property (nonatomic, assign) NSInteger lifetimeAutoStops;
@property (nonatomic, assign) double lifetimeEstimatedSavedSeconds;

- (CGKeyCode)skydiveHotkeyKeyCode;
- (CGEventFlags)skydiveHotkeyFlags;
- (NSString *)skydiveHotkeyDisplayName;
- (CGKeyCode)suppressKeyCode; // Returns UINT16_MAX when Off
- (double)effectiveMinThresholdDb;
- (double)effectiveMarginAboveFloorDb;
- (double)effectiveMinThresholdDbForMic:(NSString *)micName;
- (double)effectiveMarginAboveFloorDbForMic:(NSString *)micName;
- (BOOL)hasCustomCalibrationForMic:(NSString *)micName;
- (void)saveCalibrationMinDb:(double)minDb marginDb:(double)marginDb forMic:(NSString *)micName;
- (void)applySensitivityPreset:(SGSensitivity)preset;
- (BOOL)isMicGuardAppIgnored:(NSString *)appName;
- (void)addIgnoredMicGuardApp:(NSString *)appName;
- (void)removeIgnoredMicGuardApp:(NSString *)appName;

@end
