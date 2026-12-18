#import "SkydiveController.h"
#import "Preferences.h"
#import <Cocoa/Cocoa.h>
#import <ApplicationServices/ApplicationServices.h>

static NSString *const kSkydiveBundleID = @"com.openai.sky.dive";

static NSTimeInterval sgNow(void) {
    return NSProcessInfo.processInfo.systemUptime;
}

@interface SGSkydiveController () {
    SGAudioEngine *_audio;
    SGWakeWordEngine *_wakeWord;
    NSTask *_logTask;
    NSTimer *_tickTimer;
    SGState _state;

    pid_t _skydivePid;
    NSString *_activeMicStreamKey;
    NSString *_activeVideoStreamKey;
    BOOL _hasStartedReplayForSession;
    BOOL _weTriggeredThisSession;

    NSTimeInterval _wakeRequestedAt;
    NSTimeInterval _sessionStartedAt;
    NSTimeInterval _lastUserSpeechAt;
    NSTimeInterval _lastSkydiveActionAt;
    NSTimeInterval _lastSkydiveOutputAt;
    NSTimeInterval _countdownTargetAt;
    NSTimeInterval _lastStopSentAt;
    NSTimeInterval _lastUsageContinueAt;
    NSTimeInterval _turnSpeechSeconds;
    BOOL _sawActionInSession;
    BOOL _sawSkydiveVoiceInSession;
    int _stopAttemptsInSession;
}
@property (nonatomic, assign, readwrite) double sessionActiveSeconds;
@property (nonatomic, assign, readwrite) NSInteger sessionAutoStops;
@property (nonatomic, assign, readwrite) double sessionEstimatedSavedSeconds;
@end

@implementation SGSkydiveController

- (instancetype)init {
    self = [super init];
    if (self) {
        _audio = [[SGAudioEngine alloc] init];
        _audio.delegate = self;
        _wakeWord = [[SGWakeWordEngine alloc] init];
        _wakeWord.delegate = self;
        _state = SGStatePaused;
    }
    return self;
}

- (SGAudioEngine *)audioEngine { return _audio; }
- (SGWakeWordEngine *)wakeWordEngine { return _wakeWord; }
- (SGState)state { return _state; }

- (BOOL)isAccessibilityTrusted { return AXIsProcessTrusted(); }
- (BOOL)isSkydiveRunning { return [self findSkydivePid] > 0; }

- (NSURL *)skydiveAppURL {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *candidates = @[
        [NSHomeDirectory() stringByAppendingPathComponent:@".codex/skydive/Skydive.app"],
        @"/Applications/Skydive.app",
        [NSHomeDirectory() stringByAppendingPathComponent:@"Applications/Skydive.app"]
    ];
    for (NSString *path in candidates) {
        if ([fm fileExistsAtPath:path]) {
            return [NSURL fileURLWithPath:path];
        }
    }
    return [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:kSkydiveBundleID];
}

- (BOOL)isSkydiveInstalled {
    return [self isSkydiveRunning] || ([self skydiveAppURL] != nil);
}

- (BOOL)launchSkydiveApp {
    NSURL *url = [self skydiveAppURL];
    if (!url) {
        [self logMsg:@"Could not launch OpenAI Skydive: app not found"];
        return NO;
    }
    [NSWorkspace.sharedWorkspace openApplicationAtURL:url
                                        configuration:[NSWorkspaceOpenConfiguration configuration]
                                    completionHandler:nil];
    [self logMsg:[NSString stringWithFormat:@"Launched OpenAI Skydive (%@)", url.path]];
    return YES;
}

- (void)logMsg:(NSString *)msg {
    NSLog(@"[Skygate] %@", msg);
    [self.delegate controllerDidLog:msg];
}

- (void)playCueNamed:(NSString *)soundName {
    if (![SGPreferences shared].audioChimesEnabled) return;
    NSSound *s = [NSSound soundNamed:soundName];
    if (s) {
        s.volume = 0.25f;
        [s play];
    }
}

- (pid_t)findSkydivePid {
    for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
        if ([app.bundleIdentifier isEqualToString:kSkydiveBundleID] && !app.terminated) {
            return app.processIdentifier;
        }
    }
    return 0;
}

- (void)transitionTo:(SGState)newState countdown:(double)countdown {
    _state = newState;
    [self.delegate controllerDidChangeState:_state countdownSec:countdown];
}

- (void)recordActiveDuration:(double)seconds {
    if (seconds <= 0) return;
    self.sessionActiveSeconds += seconds;
    SGPreferences *p = [SGPreferences shared];
    p.lifetimeActiveSeconds += seconds;
}

- (void)recordAutoStopSaved:(double)estimatedSaved {
    self.sessionAutoStops += 1;
    self.sessionEstimatedSavedSeconds += estimatedSaved;
    SGPreferences *p = [SGPreferences shared];
    p.lifetimeAutoStops += 1;
    p.lifetimeEstimatedSavedSeconds += estimatedSaved;
}

- (void)start {
    [_audio restoreInputIfMarked];
    _skydivePid = [self findSkydivePid];
    [self startLogMonitor];

    __weak typeof(self) weakSelf = self;
    _tickTimer = [NSTimer scheduledTimerWithTimeInterval:0.15 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf tick];
    }];
    _tickTimer.tolerance = 0.03;

    [self setPaused:NO];
}

- (void)shutdown {
    [_tickTimer invalidate];
    _tickTimer = nil;
    [_wakeWord cancel];
    if (_logTask.running) [_logTask terminate];
    _logTask = nil;
    [_audio releaseBlackHoleRoute];
    [_audio stopLocalCapture];
}

- (void)setPaused:(BOOL)paused {
    if (paused) {
        [_wakeWord cancel];
        [_audio releaseBlackHoleRoute];
        [_audio stopLocalCapture];
        _activeMicStreamKey = nil;
        _activeVideoStreamKey = nil;
        _countdownTargetAt = 0;
        _turnSpeechSeconds = 0;
        [self transitionTo:SGStatePaused countdown:0];
        [self logMsg:@"Skygate paused (local mic closed)"];
    } else {
        if ([_audio startLocalCapture]) {
            [self transitionTo:SGStateIdleArmed countdown:0];
            [self logMsg:@"Skygate armed — listening locally at $0 cost"];
        } else {
            [self transitionTo:SGStatePaused countdown:0];
            [self logMsg:@"Could not start local mic capture (check Microphone permission)"];
        }
    }
}

#pragma mark - Unified Log Monitor

- (void)startLogMonitor {
    if (_logTask.running) return;
    _logTask = [[NSTask alloc] init];
    _logTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/log"];
    _logTask.arguments = @[
        @"stream", @"--style", @"compact", @"--level", @"info",
        @"--predicate",
        @"process == \"Skydive\" AND (eventMessage CONTAINS \"SCStream addStreamOutput:\" OR eventMessage CONTAINS \"SCStream stopCaptureWithCompletionHandler:\" OR eventMessage CONTAINS \"VTCompressionSessionInvalidate\" OR (subsystem == \"inc.software.app\" AND (eventMessage CONTAINS \"log[7281bd0a5a503ba3dc24]\" OR eventMessage CONTAINS \"log[498c48813fe781e5140c]\")))"
    ];
    NSPipe *pipe = [NSPipe pipe];
    _logTask.standardOutput = pipe;
    _logTask.standardError = [NSPipe pipe];

    NSError *err = nil;
    if (![_logTask launchAndReturnError:&err]) {
        [self logMsg:[NSString stringWithFormat:@"Failed to launch /usr/bin/log stream: %@", err]];
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        FILE *f = fdopen(dup(pipe.fileHandleForReading.fileDescriptor), "r");
        if (f) {
            char buf[4096];
            while (fgets(buf, sizeof(buf), f)) {
                @autoreleasepool {
                    NSString *line = [NSString stringWithUTF8String:buf];
                    if (line) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            [weakSelf observeLogLine:line];
                        });
                    }
                }
            }
            fclose(f);
        }
        // Auto-restart monitor if /usr/bin/log unexpectedly exits while app is alive
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (s && s->_tickTimer != nil) {
                s->_logTask = nil;
                [s startLogMonitor];
            }
        });
    });
}

- (NSString *)extractStreamKeyFromLine:(NSString *)line {
    NSRange info = [line rangeOfString:@" streamID="];
    if (info.location == NSNotFound) return nil;
    NSString *prefix = [line substringToIndex:info.location];
    NSString *last = [[prefix componentsSeparatedByString:@" "] lastObject];
    return [last hasPrefix:@"0x"] ? last : nil;
}

- (void)observeLogLine:(NSString *)line {
    if (_state == SGStatePaused) return;
    NSTimeInterval t = sgNow();
    SGPreferences *prefs = [SGPreferences shared];

    if ([line containsString:@"SCStream addStreamOutput:"]) {
        NSString *key = [self extractStreamKeyFromLine:line];
        if (!key) return;
        _skydivePid = [self findSkydivePid];

        if ([line containsString:@" type=0 "]) {
            _activeVideoStreamKey = key;
        } else if ([line containsString:@" type=2 "]) {
            _activeMicStreamKey = key;
            _sessionStartedAt = t;
            _hasStartedReplayForSession = NO;
            _sawActionInSession = NO;
            _sawSkydiveVoiceInSession = NO;
            _stopAttemptsInSession = 0;
            _lastUserSpeechAt = t;
            _lastSkydiveActionAt = 0;
            _lastSkydiveOutputAt = 0;
            _countdownTargetAt = 0;
            if (!_weTriggeredThisSession) {
                _turnSpeechSeconds = 2.0; // external/manual launch: allow full initial think budget
            }

            double wakeMs = (_wakeRequestedAt > 0 && t - _wakeRequestedAt < 10.0) ? (t - _wakeRequestedAt) * 1000.0 : -1.0;
            if (wakeMs >= 0) {
                [self logMsg:[NSString stringWithFormat:@"Skydive mic stream active (key=%@, wake=%.0fms)", key, wakeMs]];
            } else {
                [self logMsg:[NSString stringWithFormat:@"Skydive mic stream active externally (key=%@)", key]];
            }
            [self transitionTo:SGStateLiveListening countdown:0];
        }
        return;
    }

    if ([line containsString:@"SCStream stopCaptureWithCompletionHandler:"]) {
        NSString *key = [self extractStreamKeyFromLine:line];
        if (key && [key isEqualToString:_activeMicStreamKey]) {
            if (_sessionStartedAt > 0) {
                [self recordActiveDuration:(t - _sessionStartedAt)];
                _sessionStartedAt = 0;
            }
            _activeMicStreamKey = nil;
            _hasStartedReplayForSession = NO;
            _weTriggeredThisSession = NO;
            _wakeRequestedAt = 0;
            _countdownTargetAt = 0;
            _turnSpeechSeconds = 0;
            [_audio releaseBlackHoleRoute];
            [self transitionTo:SGStateIdleArmed countdown:0];
            [self logMsg:[NSString stringWithFormat:@"Skydive mic stream stopped (key=%@) -> back to $0 Idle", key]];
        } else if (key && [key isEqualToString:_activeVideoStreamKey]) {
            _activeVideoStreamKey = nil;
        }
        return;
    }

    if ([line containsString:@"log[7281bd0a5a503ba3dc24]"]) {
        if (!_activeMicStreamKey) return;
        NSRange r = [line rangeOfString:@"[3]="];
        if (r.location != NSNotFound) {
            NSString *rest = [line substringFromIndex:NSMaxRange(r)];
            NSString *action = [[rest componentsSeparatedByCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] firstObject] ?: @"";
            _lastSkydiveActionAt = t;

            if ([action isEqualToString:@"stop"] || [action isEqualToString:@"ink"]) {
                _sawActionInSession = YES;
                [self logMsg:[NSString stringWithFormat:@"Skydive finished turn ([3]=%@)", action]];
                if (prefs.autoStopEnabled && prefs.postActionGraceSeconds > 0) {
                    _countdownTargetAt = t + prefs.postActionGraceSeconds;
                    [self transitionTo:SGStateAutoStopCountdown countdown:prefs.postActionGraceSeconds];
                } else {
                    [self transitionTo:SGStateLiveListening countdown:0];
                }
            } else if (action.length > 0) {
                _sawActionInSession = YES;
                _countdownTargetAt = 0;
                if (_state != SGStateLiveWorking) {
                    [self logMsg:[NSString stringWithFormat:@"Skydive executing action: %@", action]];
                    [self transitionTo:SGStateLiveWorking countdown:0];
                }
            }
        }
    }
}

#pragma mark - State Machine Tick

- (void)tick {
    if (_state == SGStatePaused) return;
    NSTimeInterval t = sgNow();
    SGPreferences *prefs = [SGPreferences shared];

    // 0. Live AX reconciliation (~every 0.9s): catches already-running sessions or stuck Working states
    static int axReconcileTick = 0;
    if (++axReconcileTick % 6 == 0 && AXIsProcessTrusted()) {
        BOOL axLive = [self isSkydiveLiveViaAX];
        BOOL axStandby = [self isSkydiveStandbyViaAX];
        if (axLive && _state == SGStateIdleArmed) {
            _skydivePid = [self findSkydivePid];
            _activeMicStreamKey = @"ax-adopted";
            _sessionStartedAt = t;
            _lastUserSpeechAt = _audio.isSpeechActive ? t : (t - 2.0);
            _lastSkydiveActionAt = 0;
            _lastSkydiveOutputAt = 0;
            _sawActionInSession = NO;
            _sawSkydiveVoiceInSession = NO;
            _stopAttemptsInSession = 0;
            _turnSpeechSeconds = 2.0; // adopted external session: allow full initial think budget
            [self logMsg:@"Adopted already-active Skydive session via AX -> Auto-Stop armed"];
            [self transitionTo:SGStateLiveListening countdown:0];
        } else if (!axLive && (axStandby || ![_audio isReplaydReadingInput]) &&
                   (_state == SGStateLiveListening || _state == SGStateLiveWorking || _state == SGStateAutoStopCountdown) &&
                   [_activeMicStreamKey isEqualToString:@"ax-adopted"]) {
            if (_sessionStartedAt > 0) {
                [self recordActiveDuration:(t - _sessionStartedAt)];
                _sessionStartedAt = 0;
            }
            _activeMicStreamKey = nil;
            _countdownTargetAt = 0;
            _turnSpeechSeconds = 0;
            [_audio releaseBlackHoleRoute];
            [self transitionTo:SGStateIdleArmed countdown:0];
            [self logMsg:@"Adopted Skydive session returned to $0 standby"];
        } else if (_state == SGStateLiveListening || _state == SGStateLiveWorking) {
            // If Skydive popped a mid-session "Paused · XX% of weekly limit left [Continue]" banner, auto-continue
            [self tryPressSkydiveUsageContinueButton];
        }
    }

    // Track total user speech duration for the current wake/turn (including during Skydive's 1.2s spin-up)
    if (_audio.isSpeechActive && (_state == SGStateWaking || _activeMicStreamKey != nil)) {
        _turnSpeechSeconds += 0.15;
    }

    // 1. Wake timeout safeguard + auto-click usage "Continue" banner if OpenAI paused startup
    if (_state == SGStateWaking) {
        if ([self tryPressSkydiveUsageContinueButton]) {
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(450 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) s = weakSelf;
                if (!s || s.state != SGStateWaking) return;
                if ([s tryPressSkydiveAXButtonMatching:@[@"speak to skydive", @"speak"]]) {
                    [s logMsg:@"Followed usage Continue with 'Speak to Skydive' AX button press"];
                }
            });
        }
        NSTimeInterval wakeBudget = (t - _lastUsageContinueAt < 4.0) ? 10.0 : 8.0;
        if (t - _wakeRequestedAt > wakeBudget) {
            [self logMsg:@"Wake timed out (usage prompt or Skydive unavailable) -> releasing route"];
            _weTriggeredThisSession = NO;
            _wakeRequestedAt = 0;
            _turnSpeechSeconds = 0;
            [_audio releaseBlackHoleRoute];
            [self transitionTo:SGStateIdleArmed countdown:0];
        }
        return;
    }

    // 2. Engage zero-clip pre-roll replay once replayd attaches to BlackHole
    if (_activeMicStreamKey && _weTriggeredThisSession && !_hasStartedReplayForSession && _audio.isRoutingToBlackHole) {
        if ([_audio isReplaydReadingBlackHole]) {
            _hasStartedReplayForSession = YES;
            [_audio beginPreRollReplayWithDelayMs:prefs.replaySettleDelayMs];
        }
    }

    // 3. Track Skydive spoken output
    if (_activeMicStreamKey && _skydivePid > 0) {
        if ([_audio isSkydivePlayingOutputForPid:_skydivePid]) {
            _lastSkydiveOutputAt = t;
            _sawSkydiveVoiceInSession = YES;
            if (_state == SGStateAutoStopCountdown) {
                _countdownTargetAt = 0;
                [self transitionTo:SGStateLiveListening countdown:0];
            }
        }
    }

    // 4. Ongoing user speech cancels countdown cleanly
    if (_audio.isSpeechActive) {
        _lastUserSpeechAt = t;
        if (_state == SGStateAutoStopCountdown) {
            [self logMsg:@"User spoke during grace window -> keeping Skydive live"];
            _countdownTargetAt = 0;
            [self transitionTo:SGStateLiveListening countdown:0];
        }
    }

    // 5. Auto-stop countdown
    if (_state == SGStateAutoStopCountdown) {
        if (!_activeMicStreamKey) {
            _countdownTargetAt = 0;
            [self transitionTo:SGStateIdleArmed countdown:0];
            return;
        }
        double remaining = _countdownTargetAt - t;
        if (remaining <= 0) {
            if (_stopAttemptsInSession >= 2) {
                [self logMsg:@"Stop did not take after 2 attempts -> returning to LiveListening"];
                _countdownTargetAt = 0;
                [self transitionTo:SGStateLiveListening countdown:0];
                return;
            }
            _stopAttemptsInSession++;
            [self logMsg:[NSString stringWithFormat:@"Grace window elapsed -> auto-stopping Skydive (attempt %d)", _stopAttemptsInSession]];
            if (_stopAttemptsInSession == 1) {
                [self recordAutoStopSaved:45.0];
                [self playCueNamed:@"Pop"];
            }
            [self sendStopToSkydive];
            _countdownTargetAt = t + 3.0;
        } else {
            [self transitionTo:SGStateAutoStopCountdown countdown:remaining];
        }
        return;
    }

    // 6. Voice-only / stuck-Working / idle fallback auto-stop
    if (prefs.autoStopEnabled && _activeMicStreamKey &&
        (_state == SGStateLiveListening || _state == SGStateLiveWorking)) {
        // Give BlackHole's buffered pre-roll up to 3s to finish delivering before evaluating idle timeout,
        // without artificially bumping _lastUserSpeechAt (steady ambient noise like a desk treadmill
        // must never keep a false wake alive for 15s + 16s).
        if (_audio.outputMode == SGOutputModeReplayCatchup && (t - _sessionStartedAt) < 3.0) {
            return;
        }

        NSTimeInterval lastActivity = MAX(_sessionStartedAt, MAX(_lastUserSpeechAt, MAX(_lastSkydiveActionAt, _lastSkydiveOutputAt)));

        if (_sawSkydiveVoiceInSession && !_sawActionInSession &&
            _lastSkydiveOutputAt > 0 && (t - _lastSkydiveOutputAt) >= 0.8 &&
            (t - _lastUserSpeechAt) >= 1.2 && prefs.postActionGraceSeconds > 0) {
            _countdownTargetAt = t + prefs.postActionGraceSeconds;
            [self logMsg:@"Skydive finished speaking -> starting auto-stop countdown"];
            [self transitionTo:SGStateAutoStopCountdown countdown:prefs.postActionGraceSeconds];
        } else if (prefs.idleFallbackSeconds > 0) {
            // Before Skydive's first action or voice reply:
            // - Real spoken commands (>= 0.55s of speech) get 16s of cloud think time.
            // - Quick accidental bumps, taps, or coughs (< 0.55s) fast-abort in 6s instead of burning 30s+.
            NSTimeInterval idleBudget;
            if (!_sawActionInSession && !_sawSkydiveVoiceInSession) {
                idleBudget = (_turnSpeechSeconds >= 0.55)
                    ? MAX(prefs.idleFallbackSeconds, 16.0)
                    : MIN(prefs.idleFallbackSeconds, 6.0);
            } else {
                idleBudget = prefs.idleFallbackSeconds;
            }
            if ((t - lastActivity) >= idleBudget) {
                _countdownTargetAt = t + 0.5;
                [self logMsg:[NSString stringWithFormat:@"Idle for %.0fs (speech=%.2fs) with no actions -> auto-stopping", idleBudget, _turnSpeechSeconds]];
                [self transitionTo:SGStateAutoStopCountdown countdown:0.5];
            }
        }
    }
}

#pragma mark - SGAudioEngineDelegate

- (void)audioEngineDidDetectSpeechOnset {
    if (_state != SGStateIdleArmed) return;
    if (sgNow() - _lastStopSentAt < 1.2) return;

    SGPreferences *prefs = [SGPreferences shared];
    if (prefs.wakeMode == SGWakeModeWakeWord) {
        if (_wakeWord.isChecking) return;
        [self logMsg:[NSString stringWithFormat:@"Speech onset -> checking on-device wake word '%@'...", prefs.wakeWordPhrase]];
        [_wakeWord beginCheckWithAudioEngine:_audio wakePhrase:prefs.wakeWordPhrase];
        return;
    }

    [self logMsg:@"Speech onset detected -> waking Skydive"];
    [self wakeSkydiveForVoice];
}

#pragma mark - SGWakeWordEngineDelegate

- (void)wakeWordEngineDidMatchTranscript:(NSString *)transcript {
    if (_state != SGStateIdleArmed) return;
    [self logMsg:[NSString stringWithFormat:@"Wake word matched (\"%@\") -> waking Skydive with pre-roll!", transcript]];
    [self wakeSkydiveForVoice];
}

- (void)wakeWordEngineDidRejectWithTranscript:(NSString *)transcript {
    if (transcript.length > 0) {
        [self logMsg:[NSString stringWithFormat:@"Ignored non-wake speech (\"%@\") -> staying at $0 Idle", transcript]];
    }
}

- (void)wakeWordEngineDidLog:(NSString *)message {
    [self logMsg:message];
}

- (void)audioEngineDidUpdateSpeechActive:(BOOL)active {
    if (active) _lastUserSpeechAt = sgNow();
}

- (void)audioEngineDidLog:(NSString *)message {
    [self.delegate controllerDidLog:message];
}

#pragma mark - Wake & Stop Actions

- (void)triggerManualWake {
    if (_state == SGStatePaused) [self setPaused:NO];
    if (_state == SGStateIdleArmed) {
        [self logMsg:@"Manual wake triggered"];
        [self wakeSkydiveForVoice];
    }
}

- (void)triggerManualStop {
    [self logMsg:@"Manual stop triggered"];
    [self sendStopToSkydive];
}

- (void)wakeSkydiveForVoice {
    SGPreferences *prefs = [SGPreferences shared];
    _skydivePid = [self findSkydivePid];
    if (_skydivePid <= 0) {
        [self launchSkydiveApp];
    }

    [_audio armBlackHoleRoute];
    _weTriggeredThisSession = YES;
    _hasStartedReplayForSession = NO;
    _wakeRequestedAt = sgNow();
    _turnSpeechSeconds = 0.15; // onset frame that triggered wake
    [self playCueNamed:@"Tink"];
    [self transitionTo:SGStateWaking countdown:0];

    // 0. If Skydive is sitting paused behind OpenAI's usage limit banner ("Paused · XX% ... [Continue]"),
    // auto-click Continue first so it immediately resumes instead of silently ignoring speech.
    if ([self tryPressSkydiveUsageContinueButton]) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(450 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) s = weakSelf;
            if (!s || s.state != SGStateWaking) return;
            if ([s tryPressSkydiveAXButtonMatching:@[@"speak to skydive", @"speak"]]) {
                [s logMsg:@"Followed usage Continue with 'Speak to Skydive' AX button press"];
            }
        });
        return;
    }

    // 1. If Skydive Launcher is already onscreen in standby, directly press "Speak to Skydive"
    if ([self tryPressSkydiveAXButtonMatching:@[@"speak to skydive", @"speak", @"start voice"]]) {
        [self logMsg:@"Woke Skydive directly via 'Speak to Skydive' AX button"];
        return;
    }

    // 2. Otherwise trigger the user's configured global Skydive hotkey
    [self logMsg:[NSString stringWithFormat:@"Posting %@ hotkey (AXTrusted=%@)",
                  [prefs skydiveHotkeyDisplayName], AXIsProcessTrusted() ? @"YES" : @"NO"]];
    [self postKeyCode:[prefs skydiveHotkeyKeyCode] flags:[prefs skydiveHotkeyFlags]];

    // Follow-up: if hotkey opened the launcher in standby, press "Speak to Skydive" 350ms later
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(350 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) s = weakSelf;
        if (!s || s.state != SGStateWaking) return;
        if ([s tryPressSkydiveAXButtonMatching:@[@"speak to skydive", @"speak"]]) {
            [s logMsg:@"Followed hotkey with 'Speak to Skydive' AX button press"];
        }
    });
}

- (void)sendStopToSkydive {
    _lastStopSentAt = sgNow();

    // Only press Skydive's real Stop button (never Mute/Unmute microphone!)
    if ([self tryPressSkydiveAXButtonMatching:@[@"stop skydive"]]) {
        [self logMsg:@"Stopped Skydive cleanly via 'Stop Skydive' AX button"];
        return;
    }

    if ([SGPreferences shared].allowEscFallback) {
        [self logMsg:@"AX 'Stop Skydive' not found -> sending double-Esc fallback"];
        [self postKeyCode:53 flags:0];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(120 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            [self postKeyCode:53 flags:0];
        });
    } else {
        [self logMsg:@"Could not stop Skydive: AX button unavailable and Esc fallback disabled"];
    }
}

- (void)postKeyCode:(CGKeyCode)keyCode flags:(CGEventFlags)flags {
    CGEventSourceRef src = CGEventSourceCreate(kCGEventSourceStateCombinedSessionState);
    CGEventRef down = CGEventCreateKeyboardEvent(src, keyCode, true);
    CGEventRef up   = CGEventCreateKeyboardEvent(src, keyCode, false);
    if (down && up) {
        CGEventSetFlags(down, flags);
        CGEventSetFlags(up, flags);
        CGEventPost(kCGHIDEventTap, down);
        usleep(25000);
        CGEventPost(kCGHIDEventTap, up);
    }
    if (down) CFRelease(down);
    if (up) CFRelease(up);
    if (src) CFRelease(src);
}

#pragma mark - Accessibility Helpers

static NSString *axStringAttr(AXUIElementRef elem, CFStringRef attr) {
    CFTypeRef val = NULL;
    if (AXUIElementCopyAttributeValue(elem, attr, &val) == kAXErrorSuccess && val) {
        if (CFGetTypeID(val) == CFStringGetTypeID()) return CFBridgingRelease(val);
        CFRelease(val);
    }
    return nil;
}

static void walkAXTree(AXUIElementRef elem, int depth, NSMutableString *out,
                       NSArray<NSString *> *matchKeywords, AXUIElementRef *foundOut) {
    if (!elem || depth > 10) return;

    NSString *role = axStringAttr(elem, kAXRoleAttribute) ?: @"";
    NSString *subrole = axStringAttr(elem, kAXSubroleAttribute) ?: @"";
    NSString *title = axStringAttr(elem, kAXTitleAttribute) ?: @"";
    NSString *desc = axStringAttr(elem, kAXDescriptionAttribute) ?: @"";
    NSString *help = axStringAttr(elem, kAXHelpAttribute) ?: @"";
    NSString *ident = axStringAttr(elem, kAXIdentifierAttribute) ?: @"";

    if (out) {
        NSString *indent = [@"" stringByPaddingToLength:(NSUInteger)(depth * 2) withString:@" " startingAtIndex:0];
        [out appendFormat:@"%@%@(%@) title='%@' desc='%@' id='%@' help='%@'\n",
         indent, role, subrole, title, desc, ident, help];
    }

    if (matchKeywords && foundOut && !(*foundOut) && [role isEqualToString:@"AXButton"]) {
        NSString *haystack = [[NSString stringWithFormat:@"%@ %@ %@ %@", title, desc, ident, help] lowercaseString];
        for (NSString *kw in matchKeywords) {
            if ([haystack containsString:kw]) {
                *foundOut = (AXUIElementRef)CFRetain(elem);
                return;
            }
        }
    }

    CFTypeRef children = NULL;
    if (AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute, &children) == kAXErrorSuccess && children) {
        if (CFGetTypeID(children) == CFArrayGetTypeID()) {
            NSArray *arr = CFBridgingRelease(children);
            for (id child in arr) {
                walkAXTree((__bridge AXUIElementRef)child, depth + 1, out, matchKeywords, foundOut);
                if (foundOut && *foundOut) return;
            }
        } else {
            CFRelease(children);
        }
    }
}

- (BOOL)hasSkydiveAXButtonMatching:(NSArray<NSString *> *)keywords {
    if (!AXIsProcessTrusted()) return NO;
    pid_t pid = [self findSkydivePid];
    if (pid <= 0) return NO;
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef wins = NULL;
    BOOL found = NO;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &wins) == kAXErrorSuccess && wins) {
        NSArray *winArr = CFBridgingRelease(wins);
        for (NSString *kw in keywords) {
            AXUIElementRef match = NULL;
            for (id w in winArr) {
                walkAXTree((__bridge AXUIElementRef)w, 0, nil, @[kw], &match);
                if (match) break;
            }
            if (match) {
                CFRelease(match);
                found = YES;
                break;
            }
        }
    }
    CFRelease(app);
    return found;
}

- (BOOL)isSkydiveStandbyViaAX {
    return [self hasSkydiveAXButtonMatching:@[@"speak to skydive"]];
}

- (BOOL)isSkydiveLiveViaAX {
    if ([self isSkydiveStandbyViaAX]) return NO;
    return [self hasSkydiveAXButtonMatching:@[@"stop skydive", @"expand voice input", @"mute microphone", @"unmute microphone"]];
}

static void findUsageContinueInTree(AXUIElementRef elem, int depth, BOOL *sawUsageText, AXUIElementRef *continueBtnOut) {
    if (!elem || depth > 10) return;

    NSString *role = axStringAttr(elem, kAXRoleAttribute) ?: @"";
    NSString *title = axStringAttr(elem, kAXTitleAttribute) ?: @"";
    NSString *desc = axStringAttr(elem, kAXDescriptionAttribute) ?: @"";
    NSString *val = axStringAttr(elem, kAXValueAttribute) ?: @"";
    NSString *help = axStringAttr(elem, kAXHelpAttribute) ?: @"";

    if ([role isEqualToString:@"AXStaticText"]) {
        NSString *combined = [[NSString stringWithFormat:@"%@ %@ %@ %@", title, desc, val, help] lowercaseString];
        if ([combined containsString:@"paused"] ||
            [combined containsString:@"limit"] ||
            [combined containsString:@"usage"]) {
            *sawUsageText = YES;
        }
    } else if ([role isEqualToString:@"AXButton"] && continueBtnOut && !(*continueBtnOut)) {
        NSString *label = [[NSString stringWithFormat:@"%@ %@", title, desc] lowercaseString];
        if ([label containsString:@"continue"]) {
            *continueBtnOut = (AXUIElementRef)CFRetain(elem);
        }
    }

    CFTypeRef children = NULL;
    if (AXUIElementCopyAttributeValue(elem, kAXChildrenAttribute, &children) == kAXErrorSuccess && children) {
        if (CFGetTypeID(children) == CFArrayGetTypeID()) {
            NSArray *arr = CFBridgingRelease(children);
            for (id child in arr) {
                findUsageContinueInTree((__bridge AXUIElementRef)child, depth + 1, sawUsageText, continueBtnOut);
            }
        } else {
            CFRelease(children);
        }
    }
}

- (BOOL)tryPressSkydiveUsageContinueButton {
    if (![SGPreferences shared].autoContinueUsagePrompt) return NO;
    if (!AXIsProcessTrusted()) return NO;
    NSTimeInterval now = sgNow();
    if (now - _lastUsageContinueAt < 1.2) return NO;

    pid_t pid = [self findSkydivePid];
    if (pid <= 0) return NO;

    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef wins = NULL;
    BOOL pressed = NO;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &wins) == kAXErrorSuccess && wins) {
        NSArray *winArr = CFBridgingRelease(wins);
        for (id w in winArr) {
            BOOL sawUsageText = NO;
            AXUIElementRef continueBtn = NULL;
            findUsageContinueInTree((__bridge AXUIElementRef)w, 0, &sawUsageText, &continueBtn);
            if (sawUsageText && continueBtn) {
                AXError err = AXUIElementPerformAction(continueBtn, kAXPressAction);
                CFRelease(continueBtn);
                if (err == kAXErrorSuccess) {
                    _lastUsageContinueAt = now;
                    [self logMsg:@"Auto-clicked Skydive usage banner 'Continue' button"];
                    pressed = YES;
                    break;
                }
            } else if (continueBtn) {
                CFRelease(continueBtn);
            }
        }
    }
    CFRelease(app);
    return pressed;
}

- (BOOL)tryPressSkydiveAXButtonMatching:(NSArray<NSString *> *)keywords {
    if (!AXIsProcessTrusted()) return NO;
    pid_t pid = [self findSkydivePid];
    if (pid <= 0) return NO;

    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef wins = NULL;
    BOOL pressed = NO;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &wins) == kAXErrorSuccess && wins) {
        NSArray *winArr = CFBridgingRelease(wins);
        for (NSString *kw in keywords) {
            AXUIElementRef match = NULL;
            for (id w in winArr) {
                walkAXTree((__bridge AXUIElementRef)w, 0, nil, @[kw], &match);
                if (match) break;
            }
            if (match) {
                AXError err = AXUIElementPerformAction(match, kAXPressAction);
                CFRelease(match);
                if (err == kAXErrorSuccess) {
                    pressed = YES;
                    break;
                }
            }
        }
    }
    CFRelease(app);
    return pressed;
}

- (NSString *)dumpSkydiveAXTree {
    if (!AXIsProcessTrusted()) {
        return @"Accessibility permission NOT granted yet. Enable 'Skygate' in System Settings > Privacy & Security > Accessibility.";
    }
    pid_t pid = [self findSkydivePid];
    if (pid <= 0) return @"Skydive process not running.";

    NSMutableString *dump = [NSMutableString stringWithFormat:@"=== Skydive AX Tree (PID %d) ===\n", pid];
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef wins = NULL;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &wins) == kAXErrorSuccess && wins) {
        NSArray *winArr = CFBridgingRelease(wins);
        [dump appendFormat:@"Windows count: %lu\n", (unsigned long)winArr.count];
        for (NSUInteger i = 0; i < winArr.count; i++) {
            [dump appendFormat:@"--- Window %lu ---\n", (unsigned long)i];
            walkAXTree((__bridge AXUIElementRef)winArr[i], 1, dump, nil, NULL);
        }
    } else {
        [dump appendString:@"No AXWindows returned.\n"];
    }
    CFRelease(app);
    return dump;
}

@end
