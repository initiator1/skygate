#import <Foundation/Foundation.h>
#import "AudioEngine.h"
#import "WakeWordEngine.h"

typedef NS_ENUM(NSInteger, SGState) {
    SGStatePaused = 0,
    SGStateIdleArmed,
    SGStateWaking,
    SGStateLiveListening,
    SGStateLiveWorking,
    SGStateAutoStopCountdown
};

@protocol SGSkydiveControllerDelegate <NSObject>
- (void)controllerDidChangeState:(SGState)state countdownSec:(double)countdownSec;
- (void)controllerDidLog:(NSString *)line;
@end

@interface SGSkydiveController : NSObject <SGAudioEngineDelegate, SGWakeWordEngineDelegate>

@property (nonatomic, weak) id<SGSkydiveControllerDelegate> delegate;
@property (nonatomic, readonly) SGAudioEngine *audioEngine;
@property (nonatomic, readonly) SGWakeWordEngine *wakeWordEngine;
@property (nonatomic, readonly) SGState state;
@property (nonatomic, readonly) double sessionActiveSeconds;
@property (nonatomic, readonly) NSInteger sessionAutoStops;
@property (nonatomic, readonly) double sessionEstimatedSavedSeconds;

- (void)start;
- (void)shutdown;
- (void)setPaused:(BOOL)paused;
- (void)triggerManualWake;
- (void)triggerManualStop;

- (BOOL)isAccessibilityTrusted;
- (BOOL)isSkydiveRunning;
- (BOOL)isSkydiveInstalled;
- (BOOL)launchSkydiveApp;
- (BOOL)isSkydiveLiveViaAX;
- (BOOL)isSkydiveStandbyViaAX;
- (NSString *)dumpSkydiveAXTree;

@end
