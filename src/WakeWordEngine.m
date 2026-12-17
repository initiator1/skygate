#import "WakeWordEngine.h"
#import <Speech/Speech.h>
#import <AVFoundation/AVFoundation.h>

@interface SGWakeWordEngine () {
    SFSpeechRecognizer *_recognizer;
    SFSpeechAudioBufferRecognitionRequest *_request;
    SFSpeechRecognitionTask *_task;
    NSTimer *_feedTimer;
    __weak SGAudioEngine *_audio;
    AVAudioFormat *_pcmFormat;

    uint64_t _readCursor;
    NSTimeInterval _startedAt;
    NSTimeInterval _speechEndedAt;
    NSString *_targetPhraseNormalized;
    NSArray<NSString *> *_matchVariants;
    NSString *_lastTranscript;
    BOOL _resolved;
    BOOL _isChecking;
}
@end

@implementation SGWakeWordEngine

- (instancetype)init {
    self = [super init];
    if (self) {
        _recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale currentLocale]];
        if (!_recognizer || !_recognizer.supportsOnDeviceRecognition) {
            _recognizer = [[SFSpeechRecognizer alloc] initWithLocale:[NSLocale localeWithLocaleIdentifier:@"en-US"]];
        }
    }
    return self;
}

- (BOOL)isChecking { return _isChecking; }

- (BOOL)isOnDeviceRecognitionAvailable {
    return _recognizer != nil && _recognizer.supportsOnDeviceRecognition;
}

- (BOOL)isAuthorized {
    return [SFSpeechRecognizer authorizationStatus] == SFSpeechRecognizerAuthorizationStatusAuthorized;
}

- (void)requestAuthorization:(void (^)(BOOL granted))completion {
    [SFSpeechRecognizer requestAuthorization:^(SFSpeechRecognizerAuthorizationStatus status) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (completion) completion(status == SFSpeechRecognizerAuthorizationStatusAuthorized);
        });
    }];
}

static NSString *normalizeText(NSString *raw) {
    if (!raw.length) return @"";
    NSString *lower = [raw lowercaseString];
    NSMutableString *clean = [NSMutableString stringWithCapacity:lower.length];
    NSCharacterSet *alnum = [NSCharacterSet alphanumericCharacterSet];
    BOOL prevSpace = YES;
    for (NSUInteger i = 0; i < lower.length; i++) {
        unichar ch = [lower characterAtIndex:i];
        if ([alnum characterIsMember:ch]) {
            [clean appendFormat:@"%C", ch];
            prevSpace = NO;
        } else if (!prevSpace) {
            [clean appendString:@" "];
            prevSpace = YES;
        }
    }
    return [clean stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
}

- (NSArray<NSString *> *)buildMatchVariantsForPhrase:(NSString *)phrase {
    NSString *norm = normalizeText(phrase);
    if (!norm.length) norm = @"skydive";
    NSMutableSet<NSString *> *set = [NSMutableSet setWithObject:norm];

    // Also accept no-space collapsed variant (e.g. "sky dive" <-> "skydive")
    NSString *noSpace = [norm stringByReplacingOccurrencesOfString:@" " withString:@""];
    if (noSpace.length >= 4) [set addObject:noSpace];

    // Helpful phonetic variants for common Apple on-device recognizer spellings of "Skydive"
    if ([norm containsString:@"skydive"] || [norm containsString:@"sky dive"]) {
        [set addObjectsFromArray:@[
            @"skydive", @"sky dive", @"skydiver", @"sky diver",
            @"sky drive", @"sky died", @"skydrive"
        ]];
        if ([norm hasPrefix:@"hey "]) {
            [set addObjectsFromArray:@[@"hey skydive", @"hey sky dive", @"hey skydiver"]];
        }
    } else if ([norm isEqualToString:@"hey sky"]) {
        [set addObjectsFromArray:@[@"hey sky", @"hey skype", @"hay sky"]];
    }
    return set.allObjects;
}

- (BOOL)transcriptMatches:(NSString *)rawTranscript {
    NSString *norm = normalizeText(rawTranscript);
    if (!norm.length) return NO;
    NSString *collapsed = [norm stringByReplacingOccurrencesOfString:@" " withString:@""];

    for (NSString *variant in _matchVariants) {
        if ([norm containsString:variant]) return YES;
        NSString *vCollapsed = [variant stringByReplacingOccurrencesOfString:@" " withString:@""];
        if (vCollapsed.length >= 5 && [collapsed containsString:vCollapsed]) return YES;
    }
    return NO;
}

- (void)beginCheckWithAudioEngine:(SGAudioEngine *)audioEngine wakePhrase:(NSString *)phrase {
    [self cancel];
    if (!audioEngine) return;

    if (![self isAuthorized]) {
        [self.delegate wakeWordEngineDidLog:@"Wake-word skipped: Speech Recognition permission not granted"];
        return;
    }
    if (![self isOnDeviceRecognitionAvailable]) {
        [self.delegate wakeWordEngineDidLog:@"Wake-word unavailable: on-device Apple Speech Recognition not supported for this locale"];
        return;
    }

    _audio = audioEngine;
    _targetPhraseNormalized = normalizeText(phrase);
    _matchVariants = [self buildMatchVariantsForPhrase:phrase];
    _lastTranscript = @"";
    _resolved = NO;
    _isChecking = YES;
    _startedAt = NSProcessInfo.processInfo.systemUptime;
    _speechEndedAt = 0;

    double sr = [audioEngine inputSampleRate];
    _pcmFormat = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:sr channels:1];
    _readCursor = [audioEngine lastSpeechOnsetFrame];
    uint64_t curW = [audioEngine currentWriteFrame];
    if (_readCursor == 0 || _readCursor > curW) {
        uint64_t back = (uint64_t)(sr * 0.5);
        _readCursor = (curW > back) ? (curW - back) : 0;
    }

    _request = [[SFSpeechAudioBufferRecognitionRequest alloc] init];
    _request.requiresOnDeviceRecognition = YES;
    _request.shouldReportPartialResults = YES;
    _request.contextualStrings = _matchVariants;
    if (@available(macOS 13.0, *)) {
        _request.addsPunctuation = NO;
    }

    __weak typeof(self) weakSelf = self;
    _task = [_recognizer recognitionTaskWithRequest:_request resultHandler:^(SFSpeechRecognitionResult *result, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s->_resolved || !s->_isChecking) return;

            if (result) {
                NSString *txt = result.bestTranscription.formattedString ?: @"";
                s->_lastTranscript = txt;
                if ([s transcriptMatches:txt]) {
                    s->_resolved = YES;
                    [s cancel];
                    [s.delegate wakeWordEngineDidMatchTranscript:txt];
                    return;
                }
                if (result.isFinal) {
                    s->_resolved = YES;
                    [s cancel];
                    [s.delegate wakeWordEngineDidRejectWithTranscript:txt];
                    return;
                }
            } else if (error) {
                if (!s->_resolved) {
                    s->_resolved = YES;
                    NSString *last = s->_lastTranscript ?: @"";
                    [s cancel];
                    [s.delegate wakeWordEngineDidRejectWithTranscript:last];
                }
            }
        });
    }];

    // Feed buffered pre-roll + live frames every 50ms straight from RAM ring buffer
    [self feedRingAudio];
    _feedTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf feedRingAudio];
    }];
    _feedTimer.tolerance = 0.01;
}

- (void)feedRingAudio {
    if (!_isChecking || _resolved || !_audio || !_request || !_pcmFormat) return;

    NSUInteger maxChunk = (NSUInteger)(_pcmFormat.sampleRate * 0.6); // Up to 600ms catch-up chunk
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:_pcmFormat frameCapacity:(AVAudioFrameCount)maxChunk];
    if (buf && buf.floatChannelData) {
        NSUInteger copied = [_audio copyMonoFramesFrom:_readCursor maxFrames:maxChunk intoBuffer:buf.floatChannelData[0]];
        if (copied > 0) {
            buf.frameLength = (AVAudioFrameCount)copied;
            _readCursor += copied;
            [_request appendAudioPCMBuffer:buf];
        }
    }

    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;
    if (!_audio.isSpeechActive) {
        if (_speechEndedAt == 0) _speechEndedAt = now;
    } else {
        _speechEndedAt = 0;
    }

    // End audio & finish cleanly after 2.6s max or 0.55s after speech ends
    BOOL timedOut = (now - _startedAt) >= 2.6;
    BOOL speechDone = (_speechEndedAt > 0 && (now - _speechEndedAt) >= 0.55 && (now - _startedAt) >= 0.75);
    if (timedOut || speechDone) {
        [_request endAudio];
        if ((now - _startedAt) >= 3.0 || (_speechEndedAt > 0 && (now - _speechEndedAt) >= 0.9)) {
            _resolved = YES;
            NSString *last = _lastTranscript ?: @"";
            [self cancel];
            [self.delegate wakeWordEngineDidRejectWithTranscript:last];
        }
    }
}

- (void)cancel {
    [_feedTimer invalidate];
    _feedTimer = nil;
    if (_request) {
        [_request endAudio];
        _request = nil;
    }
    if (_task) {
        [_task cancel];
        _task = nil;
    }
    _isChecking = NO;
}

@end
