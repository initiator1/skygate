#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
#import "Preferences.h"

typedef NS_ENUM(NSInteger, SGOutputMode) {
    SGOutputModeIdle = 0,
    SGOutputModeArmedSilence,
    SGOutputModeReplayCatchup,
    SGOutputModeLivePassthrough
};

@protocol SGAudioEngineDelegate <NSObject>
- (void)audioEngineDidDetectSpeechOnset;
- (void)audioEngineDidUpdateSpeechActive:(BOOL)active;
- (void)audioEngineDidLog:(NSString *)message;
@end

@interface SGAudioEngine : NSObject

@property (nonatomic, weak) id<SGAudioEngineDelegate> delegate;
@property (nonatomic, readonly) BOOL isCapturing;
@property (nonatomic, readonly) BOOL isRoutingToBlackHole;
@property (nonatomic, readonly) BOOL isSpeechActive;
@property (nonatomic, readonly) BOOL isWakeSuppressed;
@property (nonatomic, readonly, copy) NSString *suppressionReason;
@property (nonatomic, readonly, copy) NSString *suppressionAppName;
@property (nonatomic, readonly, copy) NSString *activeMicName;
@property (nonatomic, readonly) SGOutputMode outputMode;
@property (nonatomic, assign) BOOL calibrationSuppressionActive;
@property (nonatomic, readonly) float lastRmsDb;
@property (nonatomic, readonly) float noiseFloorDb;
@property (nonatomic, readonly) float activeThresholdDb;

- (BOOL)isBlackHoleInstalled;
- (NSArray<NSString *> *)availableInputDeviceNames;
- (void)reloadPreferences;
- (void)refreshSuppressionStateNow;

- (BOOL)startLocalCapture;
- (void)stopLocalCapture;
- (void)restartLocalCapture;

// Pre-roll BlackHole routing (automatic when BlackHole 2ch is installed & preRollEnabled)
- (BOOL)armBlackHoleRoute;
- (void)beginPreRollReplayWithDelayMs:(int)delayMs;
- (void)releaseBlackHoleRoute;

// CoreAudio state queries
- (BOOL)isReplaydReadingInput;
- (BOOL)isReplaydReadingBlackHole;
- (BOOL)isSkydivePlayingOutputForPid:(pid_t)skydivePid;
- (void)restoreInputIfMarked;

// Read-only RAM ring buffer access for on-device WakeWordEngine
- (double)inputSampleRate;
- (uint64_t)currentWriteFrame;
- (uint64_t)lastSpeechOnsetFrame;
- (NSUInteger)copyMonoFramesFrom:(uint64_t)startFrame maxFrames:(NSUInteger)maxFrames intoBuffer:(float *)dst;

@end
