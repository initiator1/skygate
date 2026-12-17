#import <Foundation/Foundation.h>
#import "AudioEngine.h"

@protocol SGWakeWordEngineDelegate <NSObject>
- (void)wakeWordEngineDidMatchTranscript:(NSString *)transcript;
- (void)wakeWordEngineDidRejectWithTranscript:(NSString *)transcript;
- (void)wakeWordEngineDidLog:(NSString *)message;
@end

@interface SGWakeWordEngine : NSObject

@property (nonatomic, weak) id<SGWakeWordEngineDelegate> delegate;
@property (nonatomic, readonly) BOOL isChecking;

- (BOOL)isOnDeviceRecognitionAvailable;
- (BOOL)isAuthorized;
- (void)requestAuthorization:(void (^)(BOOL granted))completion;

// Starts a bounded (~2.6s) on-device recognition pass reading from AudioEngine's RAM ring buffer.
- (void)beginCheckWithAudioEngine:(SGAudioEngine *)audioEngine wakePhrase:(NSString *)phrase;
- (void)cancel;

@end
