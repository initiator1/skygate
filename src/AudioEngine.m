#import "AudioEngine.h"
#import <Cocoa/Cocoa.h>
#import <portaudio.h>
#import <pa_mac_core.h>
#include <stdatomic.h>
#include <math.h>
#include <libproc.h>

static NSString *const kBlackHoleName = @"BlackHole 2ch";

enum {
    kOutputSampleRate = 48000,
    kOutputChannels = 2,
    kRingMaxFrames = 48000 * 6, // 6 seconds at 48 kHz (even longer at lower sample rates)
    kCrossfadeFrames = 480      // 10 ms cosine crossfade at 48 kHz
};

typedef struct {
    double b0, b1, b2, a1, a2;
    double z1, z2;
} Biquad;

static void biquadInitHPF(Biquad *f, double fs, double fc) {
    if (fc >= fs * 0.45) fc = fs * 0.45;
    double w0 = 2.0 * M_PI * fc / fs;
    double cosw = cos(w0), sinw = sin(w0);
    double alpha = sinw / sqrt(2.0);
    double a0 = 1.0 + alpha;
    f->b0 = ((1.0 + cosw) * 0.5) / a0;
    f->b1 = -(1.0 + cosw) / a0;
    f->b2 = ((1.0 + cosw) * 0.5) / a0;
    f->a1 = (-2.0 * cosw) / a0;
    f->a2 = (1.0 - alpha) / a0;
    f->z1 = f->z2 = 0.0;
}

static void biquadInitLPF(Biquad *f, double fs, double fc) {
    if (fc >= fs * 0.45) fc = fs * 0.45;
    double w0 = 2.0 * M_PI * fc / fs;
    double cosw = cos(w0), sinw = sin(w0);
    double alpha = sinw / sqrt(2.0);
    double a0 = 1.0 + alpha;
    f->b0 = ((1.0 - cosw) * 0.5) / a0;
    f->b1 = (1.0 - cosw) / a0;
    f->b2 = ((1.0 - cosw) * 0.5) / a0;
    f->a1 = (-2.0 * cosw) / a0;
    f->a2 = (1.0 - alpha) / a0;
    f->z1 = f->z2 = 0.0;
}

static inline double biquadTick(Biquad *f, double x) {
    double y = f->b0 * x + f->z1;
    f->z1 = f->b1 * x - f->a1 * y + f->z2;
    f->z2 = f->b2 * x - f->a2 * y;
    return y;
}

typedef struct {
    float ring[kRingMaxFrames * kOutputChannels];
    _Atomic uint64_t writeFrame;
    _Atomic uint64_t speechOnsetFrame;
    _Atomic int outputMode; // SGOutputMode
    _Atomic int replayStartCountdownFrames;

    // Fractional read cursor for clean sample-rate conversion (e.g., 16k/24k AirPods -> 48k BlackHole)
    double readPos;
    double xfadeOldPos;
    int xfadeRemaining;
    int consecutiveQuietPlaybackFrames;
    _Atomic bool readPosNeedsInit;
    _Atomic uint64_t readPosInitFrame;

    // Input format parameters (set before stream starts)
    double inputSampleRate;
    int sourceInputChannels;
    int vadWindowFrames;   // 10 ms at inputSampleRate
    int preRollFrames;     // 450 ms at inputSampleRate
    int onsetReqWindows;   // 16 (~160 ms sustained speech)
    int hangoverWindows;   // 35 (350 ms hangover)

    // VAD state (input callback thread only)
    Biquad hpf;
    Biquad lpf;
    double windowEnergySum;
    int windowSamples;
    int windowZeroCrossings;
    double prevFilteredSample;
    double noiseFloorDb;
    int onsetCount;
    int hangoverCount;
    bool speechActive;

    // Atomics shared with main thread
    _Atomic float minThresholdDb;
    _Atomic float marginAboveFloorDb;
    _Atomic bool preRollEnabled;
    _Atomic bool suppressWake;
    _Atomic bool speechActiveAtomic;
    _Atomic bool onsetPendingEvent;
    _Atomic float lastRmsDb;
    _Atomic float noiseFloorDbAtomic;
    _Atomic float activeThresholdDbAtomic;
    _Atomic uint64_t inputFramesTotal;
} AudioState;

static inline float rmsToDb(double rms) {
    if (rms < 1e-7) return -120.0f;
    return (float)(20.0 * log10(rms));
}

static inline void readRingStereoInterp(const float *ring, double framePos, float *l, float *r) {
    uint64_t idx0 = (uint64_t)framePos;
    double frac = framePos - (double)idx0;
    size_t p0 = (size_t)(idx0 % kRingMaxFrames) * kOutputChannels;
    size_t p1 = (size_t)((idx0 + 1) % kRingMaxFrames) * kOutputChannels;
    *l = (float)((1.0 - frac) * ring[p0]     + frac * ring[p1]);
    *r = (float)((1.0 - frac) * ring[p0 + 1] + frac * ring[p1 + 1]);
}

// Pure C real-time capture callback (lock-free, allocation-free)
static int inputCallback(const void *input, void *output, unsigned long frameCount,
                         const PaStreamCallbackTimeInfo *timeInfo,
                         PaStreamCallbackFlags statusFlags, void *userData) {
    (void)output; (void)timeInfo; (void)statusFlags;
    AudioState *st = (AudioState *)userData;
    const float *in = (const float *)input;
    uint64_t w = atomic_load_explicit(&st->writeFrame, memory_order_relaxed);
    int inCh = st->sourceInputChannels;

    double marginDb = (double)atomic_load_explicit(&st->marginAboveFloorDb, memory_order_relaxed);
    double minDb    = (double)atomic_load_explicit(&st->minThresholdDb, memory_order_relaxed);

    for (unsigned long i = 0; i < frameCount; i++) {
        float l = 0.0f, r = 0.0f;
        if (in) {
            if (inCh >= 2) {
                l = in[i * inCh];
                r = in[i * inCh + 1];
            } else {
                l = r = in[i];
            }
        }
        size_t pos = (size_t)((w + i) % kRingMaxFrames) * kOutputChannels;
        st->ring[pos]     = l;
        st->ring[pos + 1] = r;

        // Track louder channel so single-input USB interfaces (e.g. Scarlett ch1 only) never lose 6 dB
        double mono = (fabsf(l) >= fabsf(r)) ? (double)l : (double)r;
        double filtered = biquadTick(&st->lpf, biquadTick(&st->hpf, mono));
        st->windowEnergySum += filtered * filtered;
        if ((filtered >= 0.0 && st->prevFilteredSample < 0.0) ||
            (filtered < 0.0 && st->prevFilteredSample >= 0.0)) {
            st->windowZeroCrossings++;
        }
        st->prevFilteredSample = filtered;
        st->windowSamples++;

        if (st->windowSamples >= st->vadWindowFrames) {
            double rms = sqrt(st->windowEnergySum / (double)st->windowSamples);
            float db = rmsToDb(rms);
            int maxZcr = (int)(st->vadWindowFrames * 0.58);
            bool zcrOk = (st->windowZeroCrossings >= 2 && st->windowZeroCrossings <= maxZcr);
            double thresholdDb = fmax(st->noiseFloorDb + marginDb, minDb);
            bool frameSpeech = (db > thresholdDb) && zcrOk;

            if (!frameSpeech && !st->speechActive) {
                double clamped = fmax(-95.0, fmin(-40.0, (double)db));
                st->noiseFloorDb = st->noiseFloorDb * 0.990 + clamped * 0.010;
            } else if (db < st->noiseFloorDb) {
                st->noiseFloorDb = st->noiseFloorDb * 0.96 + fmax(-95.0, (double)db) * 0.04;
            }

            if (frameSpeech) {
                st->onsetCount += 1;
                if (st->onsetCount > st->onsetReqWindows + 8) st->onsetCount = st->onsetReqWindows + 8;
                st->hangoverCount = st->hangoverWindows;
                if (!st->speechActive && st->onsetCount >= st->onsetReqWindows) {
                    st->speechActive = true;
                    atomic_store_explicit(&st->speechActiveAtomic, true, memory_order_release);
                    uint64_t currentAbs = w + i;
                    uint64_t onsetFrame = (currentAbs > (uint64_t)st->preRollFrames)
                        ? (currentAbs - (uint64_t)st->preRollFrames)
                        : 0;
                    if (!atomic_load_explicit(&st->suppressWake, memory_order_relaxed)) {
                        int mode = atomic_load_explicit(&st->outputMode, memory_order_relaxed);
                        if (mode == SGOutputModeIdle) {
                            atomic_store_explicit(&st->speechOnsetFrame, onsetFrame, memory_order_release);
                            atomic_store_explicit(&st->onsetPendingEvent, true, memory_order_release);
                        }
                    }
                }
            } else {
                if (st->onsetCount > 0) st->onsetCount--;
                if (st->speechActive) {
                    if (st->hangoverCount > 0) {
                        st->hangoverCount--;
                    } else {
                        st->speechActive = false;
                        atomic_store_explicit(&st->speechActiveAtomic, false, memory_order_release);
                    }
                }
            }

            atomic_store_explicit(&st->lastRmsDb, db, memory_order_relaxed);
            atomic_store_explicit(&st->noiseFloorDbAtomic, (float)st->noiseFloorDb, memory_order_relaxed);
            atomic_store_explicit(&st->activeThresholdDbAtomic, (float)thresholdDb, memory_order_relaxed);
            st->windowEnergySum = 0.0;
            st->windowSamples = 0;
            st->windowZeroCrossings = 0;
        }
    }

    atomic_store_explicit(&st->writeFrame, w + frameCount, memory_order_release);
    atomic_fetch_add_explicit(&st->inputFramesTotal, frameCount, memory_order_relaxed);
    return paContinue;
}

// Pure C real-time BlackHole output callback (supports resampling + silence-skip catch-up)
static int outputCallback(const void *input, void *output, unsigned long frameCount,
                          const PaStreamCallbackTimeInfo *timeInfo,
                          PaStreamCallbackFlags statusFlags, void *userData) {
    (void)input; (void)timeInfo; (void)statusFlags;
    AudioState *st = (AudioState *)userData;
    float *out = (float *)output;
    if (!out) return paContinue;

    int mode = atomic_load_explicit(&st->outputMode, memory_order_acquire);
    if (mode == SGOutputModeIdle || mode == SGOutputModeArmedSilence) {
        memset(out, 0, frameCount * kOutputChannels * sizeof(float));
        return paContinue;
    }

    int countdown = atomic_load_explicit(&st->replayStartCountdownFrames, memory_order_acquire);
    if (countdown > 0) {
        int consume = (countdown > (int)frameCount) ? (int)frameCount : countdown;
        atomic_store_explicit(&st->replayStartCountdownFrames, countdown - consume, memory_order_release);
        memset(out, 0, frameCount * kOutputChannels * sizeof(float));
        return paContinue;
    }

    uint64_t w = atomic_load_explicit(&st->writeFrame, memory_order_acquire);
    double rateRatio = st->inputSampleRate / (double)kOutputSampleRate;
    double safeLagFloor = fmax(256.0, st->inputSampleRate * 0.012); // ~12ms behind writer
    double caughtUpLag  = fmax(512.0, st->inputSampleRate * 0.100); // <=100ms considered caught up
    double maxLag = (double)(kRingMaxFrames - 4800);

    if ((double)w <= safeLagFloor + 2.0) {
        memset(out, 0, frameCount * kOutputChannels * sizeof(float));
        return paContinue;
    }

    if (atomic_exchange_explicit(&st->readPosNeedsInit, false, memory_order_acq_rel)) {
        st->readPos = (double)atomic_load_explicit(&st->readPosInitFrame, memory_order_acquire);
        st->xfadeRemaining = 0;
        st->consecutiveQuietPlaybackFrames = 0;
    }

    if (st->readPos <= 0.0 || st->readPos > (double)w - safeLagFloor) {
        st->readPos = (double)w - safeLagFloor;
    } else if ((double)w - st->readPos > maxLag) {
        st->readPos = (double)w - maxLag;
    }

    float floorDb = atomic_load_explicit(&st->noiseFloorDbAtomic, memory_order_relaxed);
    float quietAmp = powf(10.0f, (fminf(-38.0f, floorDb + 8.0f)) / 20.0f);
    int skipQuietRequired = (int)(kOutputSampleRate * 0.140); // 140 ms quiet gap triggers catch-up jump

    for (unsigned long i = 0; i < frameCount; i++) {
        if (st->readPos >= (double)w - 64.0) {
            st->readPos = (double)w - safeLagFloor;
            if (mode == SGOutputModeReplayCatchup) {
                mode = SGOutputModeLivePassthrough;
                atomic_store_explicit(&st->outputMode, SGOutputModeLivePassthrough, memory_order_release);
            }
        }

        float l = 0.0f, rr = 0.0f;
        readRingStereoInterp(st->ring, st->readPos, &l, &rr);

        if (st->xfadeRemaining > 0) {
            float ol = 0.0f, orr = 0.0f;
            readRingStereoInterp(st->ring, st->xfadeOldPos, &ol, &orr);
            float t = 1.0f - ((float)st->xfadeRemaining / (float)kCrossfadeFrames);
            float gNew = 0.5f * (1.0f - cosf((float)M_PI * t));
            float gOld = 1.0f - gNew;
            l  = ol  * gOld + l  * gNew;
            rr = orr * gOld + rr * gNew;
            st->xfadeOldPos += rateRatio;
            st->xfadeRemaining--;
        }

        out[i * kOutputChannels]     = l;
        out[i * kOutputChannels + 1] = rr;

        if (mode == SGOutputModeReplayCatchup) {
            float peak = fmaxf(fabsf(l), fabsf(rr));
            if (peak < quietAmp) st->consecutiveQuietPlaybackFrames++;
            else st->consecutiveQuietPlaybackFrames = 0;

            double lag = (double)w - st->readPos;
            if (lag <= caughtUpLag) {
                mode = SGOutputModeLivePassthrough;
                atomic_store_explicit(&st->outputMode, SGOutputModeLivePassthrough, memory_order_release);
            } else if (st->consecutiveQuietPlaybackFrames >= skipQuietRequired && st->xfadeRemaining == 0) {
                double target = (double)w - safeLagFloor;
                double scan = st->readPos + st->inputSampleRate * 0.010;
                double scanLimit = (double)w - safeLagFloor - st->inputSampleRate * 0.050;
                double stride = fmax(1.0, st->inputSampleRate * 0.001);
                while (scan < scanLimit) {
                    float sl = 0.0f, sr = 0.0f;
                    readRingStereoInterp(st->ring, scan, &sl, &sr);
                    if (fmaxf(fabsf(sl), fabsf(sr)) > quietAmp * 1.6f) {
                        target = fmax(st->readPos, scan - st->inputSampleRate * 0.050);
                        break;
                    }
                    scan += stride;
                }
                if (target > st->readPos + st->inputSampleRate * 0.050) {
                    st->xfadeOldPos = st->readPos;
                    st->xfadeRemaining = kCrossfadeFrames;
                    st->readPos = target;
                    st->consecutiveQuietPlaybackFrames = 0;
                    if ((double)w - st->readPos <= caughtUpLag) {
                        mode = SGOutputModeLivePassthrough;
                        atomic_store_explicit(&st->outputMode, SGOutputModeLivePassthrough, memory_order_release);
                    }
                }
            }
        }

        st->readPos += rateRatio;
    }

    return paContinue;
}

#pragma mark - CoreAudio Helpers

static UInt32 caNumber(AudioObjectID obj, AudioObjectPropertySelector key) {
    AudioObjectPropertyAddress addr = {key, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 val = 0, size = sizeof(val);
    return AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, &val) ? 0 : val;
}

static NSString *caString(AudioObjectID obj, AudioObjectPropertySelector key) {
    AudioObjectPropertyAddress addr = {key, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    CFStringRef str = NULL;
    UInt32 size = sizeof(str);
    if (AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, &str) == noErr && str) {
        return CFBridgingRelease(str);
    }
    return nil;
}

static NSArray<NSNumber *> *caObjects(AudioObjectID obj, UInt32 key, UInt32 scope) {
    AudioObjectPropertyAddress addr = {key, scope, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(obj, &addr, 0, NULL, &size) || !size) return @[];
    NSMutableData *data = [NSMutableData dataWithLength:size];
    AudioObjectID *ids = data.mutableBytes;
    if (AudioObjectGetPropertyData(obj, &addr, 0, NULL, &size, ids)) return @[];
    NSMutableArray<NSNumber *> *res = [NSMutableArray array];
    for (size_t i = 0; i < size / sizeof(*ids); i++) [res addObject:@(ids[i])];
    return res;
}

static AudioDeviceID caDeviceNamed(NSString *name) {
    if (!name.length) return 0;
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)) {
        if ([caString(n.unsignedIntValue, kAudioObjectPropertyName) isEqualToString:name]) {
            return n.unsignedIntValue;
        }
    }
    return 0;
}

static AudioDeviceID caDeviceWithUID(NSString *uid) {
    if (!uid.length) return 0;
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)) {
        if ([caString(n.unsignedIntValue, kAudioDevicePropertyDeviceUID) isEqualToString:uid]) {
            return n.unsignedIntValue;
        }
    }
    return 0;
}

static AudioDeviceID caDefaultInput(void) {
    return caNumber(kAudioObjectSystemObject, kAudioHardwarePropertyDefaultInputDevice);
}

static BOOL caSelectDefaultInput(AudioDeviceID dev) {
    if (!dev) return NO;
    AudioObjectPropertyAddress addr = {kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    if (AudioObjectSetPropertyData(kAudioObjectSystemObject, &addr, 0, NULL, sizeof(dev), &dev) != noErr) return NO;
    for (int i = 0; i < 20 && caDefaultInput() != dev; i++) usleep(10000);
    return caDefaultInput() == dev;
}

#pragma mark - SGAudioEngine

@interface SGAudioEngine () {
    AudioState *_state;
    PaStream *_inStream;
    PaStream *_outStream;
    BOOL _paInitialized;
    BOOL _ownsDefaultInput;
    AudioDeviceID _savedInputDevice;
    AudioDeviceID _busDevice;
    AudioDeviceID _capturedInputDeviceID;
    NSTimer *_pollTimer;
    BOOL _lastNotifiedSpeech;
    NSString *_markerPath;
    NSTimeInterval _suppressCooldownUntil;
}
@property (nonatomic, copy, readwrite) NSString *suppressionReason;
@property (nonatomic, copy, readwrite) NSString *suppressionAppName;
@property (nonatomic, copy, readwrite) NSString *activeMicName;
@property (nonatomic, assign, readwrite) BOOL isWakeSuppressed;
@end

@implementation SGAudioEngine

- (instancetype)init {
    self = [super init];
    if (self) {
        _state = (AudioState *)calloc(1, sizeof(AudioState));
        _state->noiseFloorDb = -70.0;
        _state->inputSampleRate = kOutputSampleRate;
        atomic_store(&_state->outputMode, SGOutputModeIdle);
        atomic_store(&_state->noiseFloorDbAtomic, -70.0f);
        atomic_store(&_state->lastRmsDb, -90.0f);
        _activeMicName = @"";
        _suppressionReason = @"";
        _suppressionAppName = @"";

        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/Skygate"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
        _markerPath = [dir stringByAppendingPathComponent:@"restore-input-uid"];

        [self reloadPreferences];
    }
    return self;
}

- (void)dealloc {
    [self releaseBlackHoleRoute];
    [self stopLocalCapture];
    if (_paInitialized) {
        Pa_Terminate();
        _paInitialized = NO;
    }
    free(_state);
}

- (void)reloadPreferences {
    SGPreferences *p = [SGPreferences shared];
    NSString *mic = self.activeMicName;
    atomic_store_explicit(&_state->minThresholdDb, (float)[p effectiveMinThresholdDbForMic:mic], memory_order_relaxed);
    atomic_store_explicit(&_state->marginAboveFloorDb, (float)[p effectiveMarginAboveFloorDbForMic:mic], memory_order_relaxed);
    atomic_store_explicit(&_state->preRollEnabled, p.preRollEnabled, memory_order_relaxed);
}

- (BOOL)isCapturing { return _inStream != NULL; }
- (BOOL)isRoutingToBlackHole { return _outStream != NULL || _ownsDefaultInput; }
- (BOOL)isSpeechActive { return atomic_load_explicit(&_state->speechActiveAtomic, memory_order_acquire); }
- (SGOutputMode)outputMode { return (SGOutputMode)atomic_load_explicit(&_state->outputMode, memory_order_acquire); }
- (float)lastRmsDb { return atomic_load_explicit(&_state->lastRmsDb, memory_order_relaxed); }
- (float)noiseFloorDb { return atomic_load_explicit(&_state->noiseFloorDbAtomic, memory_order_relaxed); }
- (float)activeThresholdDb { return atomic_load_explicit(&_state->activeThresholdDbAtomic, memory_order_relaxed); }

- (BOOL)isBlackHoleInstalled {
    return caDeviceNamed(kBlackHoleName) != 0;
}

- (NSArray<NSString *> *)availableInputDeviceNames {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal)) {
        AudioDeviceID dev = n.unsignedIntValue;
        // Check if device has input streams
        AudioObjectPropertyAddress addr = {kAudioDevicePropertyStreams, kAudioDevicePropertyScopeInput, kAudioObjectPropertyElementMain};
        UInt32 size = 0;
        if (AudioObjectGetPropertyDataSize(dev, &addr, 0, NULL, &size) != noErr || size == 0) continue;
        NSString *name = caString(dev, kAudioObjectPropertyName);
        if (!name.length || [name isEqualToString:kBlackHoleName]) continue;
        if (![names containsObject:name]) [names addObject:name];
    }
    return names;
}

- (void)logMsg:(NSString *)msg {
    NSLog(@"[AudioEngine] %@", msg);
    [self.delegate audioEngineDidLog:msg];
}

- (BOOL)ensurePortAudio {
    if (_paInitialized) return YES;
    PaError err = Pa_Initialize();
    if (err != paNoError) {
        [self logMsg:[NSString stringWithFormat:@"Pa_Initialize failed: %s", Pa_GetErrorText(err)]];
        return NO;
    }
    _paInitialized = YES;
    return YES;
}

- (void)resetPortAudio {
    if (_paInitialized) {
        Pa_Terminate();
        _paInitialized = NO;
    }
}

- (void)restoreInputIfMarked {
    AudioDeviceID bh = caDeviceNamed(kBlackHoleName);
    if ([[NSFileManager defaultManager] fileExistsAtPath:_markerPath]) {
        NSString *uid = [[NSString stringWithContentsOfFile:_markerPath encoding:NSUTF8StringEncoding error:NULL]
                         stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        AudioDeviceID saved = caDeviceWithUID(uid);
        if (saved && bh && caDefaultInput() == bh) {
            caSelectDefaultInput(saved);
            [self logMsg:[NSString stringWithFormat:@"Restored input device '%@' from crash recovery marker",
                          caString(saved, kAudioObjectPropertyName) ?: uid]];
        }
        [[NSFileManager defaultManager] removeItemAtPath:_markerPath error:NULL];
    }

    // Extra safety net: if macOS Default Input is still stranded on BlackHole 2ch while no capture is
    // reading it, restore it to a real physical mic so other voice apps (Aria, Zoom, dictation) always hear you.
    if (bh && caDefaultInput() == bh && ![self isReplaydReadingBlackHole]) {
        NSString *prefName = [SGPreferences shared].preferredMicName;
        AudioDeviceID fallback = (prefName.length > 0) ? caDeviceNamed(prefName) : 0;
        if (!fallback || fallback == bh) {
            for (NSString *name in [self availableInputDeviceNames]) {
                AudioDeviceID dev = caDeviceNamed(name);
                if (dev && dev != bh) { fallback = dev; break; }
            }
        }
        if (fallback && fallback != bh) {
            caSelectDefaultInput(fallback);
            [self logMsg:[NSString stringWithFormat:@"Recovered stranded BlackHole default input -> '%@'",
                          caString(fallback, kAudioObjectPropertyName) ?: @"physical mic"]];
        }
    }
}

- (PaDeviceIndex)resolvePortAudioInputDevice:(AudioDeviceID *)outCoreAudioID {
    NSString *prefName = [SGPreferences shared].preferredMicName;
    AudioDeviceID targetCA = 0;

    if (prefName.length > 0) {
        targetCA = caDeviceNamed(prefName);
    }
    if (!targetCA) {
        AudioDeviceID def = caDefaultInput();
        NSString *defName = caString(def, kAudioObjectPropertyName);
        if (def && ![defName isEqualToString:kBlackHoleName]) {
            targetCA = def;
        }
    }
    NSString *targetName = targetCA ? caString(targetCA, kAudioObjectPropertyName) : nil;
    if (outCoreAudioID) *outCoreAudioID = targetCA;

    int count = Pa_GetDeviceCount();
    if (targetName.length > 0) {
        for (int i = 0; i < count; i++) {
            const PaDeviceInfo *info = Pa_GetDeviceInfo(i);
            if (!info || info->maxInputChannels <= 0) continue;
            if (!strcmp(info->name, targetName.UTF8String)) return i;
        }
    }
    // Fallback to any non-BlackHole input device
    for (int i = 0; i < count; i++) {
        const PaDeviceInfo *info = Pa_GetDeviceInfo(i);
        if (!info || info->maxInputChannels <= 0) continue;
        if (!strcmp(info->name, kBlackHoleName.UTF8String)) continue;
        return i;
    }
    return paNoDevice;
}

- (BOOL)startLocalCapture {
    if (_inStream) return YES;
    // Re-initialize PortAudio on fresh start/unpause so newly plugged-in USB/wireless mics are seen immediately
    if (_paInitialized && !self.isRoutingToBlackHole) {
        [self resetPortAudio];
    }
    if (![self ensurePortAudio]) return NO;

    AudioDeviceID caDev = 0;
    PaDeviceIndex inDev = [self resolvePortAudioInputDevice:&caDev];
    if (inDev == paNoDevice) {
        // Re-init PortAudio once in case a device was just plugged in
        [self resetPortAudio];
        if (![self ensurePortAudio]) return NO;
        inDev = [self resolvePortAudioInputDevice:&caDev];
    }
    if (inDev == paNoDevice) {
        [self logMsg:@"No usable microphone input device found"];
        return NO;
    }

    const PaDeviceInfo *chosen = Pa_GetDeviceInfo(inDev);
    int inCh = (chosen && chosen->maxInputChannels >= 2) ? 2 : 1; // Cap at 2ch (skips Scarlett loopback ch 3-4)
    double fs = (chosen && chosen->defaultSampleRate >= 8000.0 && chosen->defaultSampleRate <= 96000.0)
        ? chosen->defaultSampleRate : (double)kOutputSampleRate;

    _state->inputSampleRate = fs;
    _state->sourceInputChannels = inCh;
    _state->vadWindowFrames = (int)llround(fs * 0.010);  // 10 ms
    _state->preRollFrames   = (int)llround(fs * 0.450);  // 450 ms lead before confirmed onset
    _state->onsetReqWindows = 16;                        // ~160 ms sustained speech
    _state->hangoverWindows = 35;                        // 350 ms hangover
    _state->windowEnergySum = 0.0;
    _state->windowSamples = 0;
    _state->windowZeroCrossings = 0;
    _state->onsetCount = 0;
    _state->hangoverCount = 0;
    _state->speechActive = false;
    _state->noiseFloorDb = -70.0;
    biquadInitHPF(&_state->hpf, fs, 280.0);
    biquadInitLPF(&_state->lpf, fs, fmin(3400.0, fs * 0.42));

    atomic_store(&_state->writeFrame, 0);
    atomic_store(&_state->onsetPendingEvent, false);
    atomic_store(&_state->speechActiveAtomic, false);

    PaStreamParameters params = {0};
    params.device = inDev;
    params.channelCount = inCh;
    params.sampleFormat = paFloat32;
    params.suggestedLatency = 0.015;

    unsigned long framesPerBuf = (unsigned long)fmax(64.0, llround(fs * 0.0053));
    PaError err = Pa_OpenStream(&_inStream, &params, NULL, fs, framesPerBuf, paNoFlag, inputCallback, _state);
    if (err != paNoError) {
        [self logMsg:[NSString stringWithFormat:@"Failed to open mic '%s' (%.0fHz %dch): %s",
                      chosen ? chosen->name : "?", fs, inCh, Pa_GetErrorText(err)]];
        _inStream = NULL;
        return NO;
    }
    err = Pa_StartStream(_inStream);
    if (err != paNoError) {
        Pa_CloseStream(_inStream);
        _inStream = NULL;
        [self logMsg:[NSString stringWithFormat:@"Failed to start mic stream: %s", Pa_GetErrorText(err)]];
        return NO;
    }

    _capturedInputDeviceID = caDev;
    self.activeMicName = chosen ? [NSString stringWithUTF8String:chosen->name] : @"Unknown";
    // Apply per-mic calibrated thresholds (if saved for this mic)
    [self reloadPreferences];
    SGPreferences *prefs = [SGPreferences shared];
    NSString *calNote = (prefs.sensitivity == SGSensitivityCustom && [prefs hasCustomCalibrationForMic:self.activeMicName])
        ? [NSString stringWithFormat:@", calibrated=%.0f dBFS/+%.0f dB",
           [prefs effectiveMinThresholdDbForMic:self.activeMicName],
           [prefs effectiveMarginAboveFloorDbForMic:self.activeMicName]]
        : @"";
    [self logMsg:[NSString stringWithFormat:@"Local VAD & 6s ring buffer active on '%@' (%dch @ %.0fHz, pre-roll=%@%@)",
                  self.activeMicName, inCh, fs, [self isBlackHoleInstalled] ? @"BlackHole 2ch ready" : @"direct mode", calNote]];

    if (!_pollTimer) {
        __weak typeof(self) weakSelf = self;
        _pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.04 repeats:YES block:^(NSTimer *t) {
            (void)t;
            [weakSelf pollAudioEvents];
        }];
        _pollTimer.tolerance = 0.01;
    }
    return YES;
}

- (void)stopLocalCapture {
    [_pollTimer invalidate];
    _pollTimer = nil;
    if (_inStream) {
        Pa_AbortStream(_inStream);
        Pa_CloseStream(_inStream);
        _inStream = NULL;
        [self logMsg:@"Local mic capture stopped"];
    }
}

- (void)restartLocalCapture {
    BOOL wasRouting = self.isRoutingToBlackHole;
    if (wasRouting) [self releaseBlackHoleRoute];
    [self stopLocalCapture];
    [self resetPortAudio];
    [self startLocalCapture];
}

- (void)refreshSuppressionStateNow {
    _suppressCooldownUntil = 0;
    [self pollAudioEvents];
}

- (void)pollAudioEvents {
    SGPreferences *prefs = [SGPreferences shared];
    NSTimeInterval now = NSProcessInfo.processInfo.systemUptime;

    // Auto-follow system default mic changes when idle & configured to "System Default (Auto)"
    static int devCheckTick = 0;
    if (++devCheckTick % 50 == 0 && !self.isRoutingToBlackHole && prefs.preferredMicName.length == 0) {
        AudioDeviceID curDef = caDefaultInput();
        NSString *defName = caString(curDef, kAudioObjectPropertyName);
        if (curDef && curDef != _capturedInputDeviceID && ![defName isEqualToString:kBlackHoleName]) {
            [self logMsg:[NSString stringWithFormat:@"System default input changed to '%@' -> switching local capture", defName ?: @"?"]];
            [self restartLocalCapture];
            return;
        }
    }

    // Universal Call & Dictation Coexistence Guard
    BOOL suppress = NO;
    NSString *reason = @"";
    NSString *blockingApp = @"";

    if (self.calibrationSuppressionActive) {
        suppress = YES;
        reason = @"Calibrating voice threshold";
    }

    CGKeyCode supKey = [prefs suppressKeyCode];
    if (!suppress && supKey != UINT16_MAX && CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, supKey)) {
        _suppressCooldownUntil = now + 1.2;
        suppress = YES;
        reason = @"Push-to-suppress key held";
    }

    if (!suppress && prefs.suppressWhenOtherMicActive) {
        NSString *otherMicApp = [self otherAppCapturingMicName];
        if (otherMicApp.length > 0) {
            _suppressCooldownUntil = now + 1.5;
            suppress = YES;
            blockingApp = otherMicApp;
            reason = [NSString stringWithFormat:@"Mic in use by %@", otherMicApp];
        }
    }

    if (!suppress && now < _suppressCooldownUntil) {
        suppress = YES;
        reason = @"Post-call/dictation cooldown";
    }

    if (!suppress && prefs.suppressWhenSystemAudioActive && [self outputMode] == SGOutputModeIdle) {
        if ([self isAnyOtherAppPlayingOutput]) {
            suppress = YES;
            reason = @"System audio playing";
        }
    }

    self.isWakeSuppressed = suppress;
    self.suppressionReason = reason;
    self.suppressionAppName = blockingApp;
    atomic_store_explicit(&_state->suppressWake, suppress, memory_order_relaxed);

    BOOL speech = atomic_load_explicit(&_state->speechActiveAtomic, memory_order_acquire);
    if (speech != _lastNotifiedSpeech) {
        _lastNotifiedSpeech = speech;
        [self.delegate audioEngineDidUpdateSpeechActive:speech];
    }

    if (atomic_exchange_explicit(&_state->onsetPendingEvent, false, memory_order_acq_rel)) {
        [self.delegate audioEngineDidDetectSpeechOnset];
    }
}

#pragma mark - BlackHole Pre-Roll Routing

- (BOOL)armBlackHoleRoute {
    if (![SGPreferences shared].preRollEnabled || ![self isBlackHoleInstalled]) {
        return NO; // Direct mode: let Skydive read the user's mic directly
    }
    if (![self ensurePortAudio]) return NO;
    if (!_inStream && ![self startLocalCapture]) return NO;

    _busDevice = caDeviceNamed(kBlackHoleName);
    if (!_busDevice) return NO;

    if (!_ownsDefaultInput) {
        AudioDeviceID cur = caDefaultInput();
        if (cur && cur != _busDevice) {
            _savedInputDevice = cur;
            NSString *uid = caString(cur, kAudioDevicePropertyDeviceUID) ?: @"";
            [uid writeToFile:_markerPath atomically:YES encoding:NSUTF8StringEncoding error:NULL];
            if (!caSelectDefaultInput(_busDevice)) {
                [self logMsg:@"Failed to switch default input to BlackHole 2ch"];
                [[NSFileManager defaultManager] removeItemAtPath:_markerPath error:NULL];
                return NO;
            }
            _ownsDefaultInput = YES;
        }
    }

    if (!_outStream) {
        PaDeviceIndex outDev = paNoDevice;
        int count = Pa_GetDeviceCount();
        for (int i = 0; i < count; i++) {
            const PaDeviceInfo *info = Pa_GetDeviceInfo(i);
            if (info && !strcmp(info->name, kBlackHoleName.UTF8String) && info->maxOutputChannels >= 2) {
                outDev = i;
                break;
            }
        }
        if (outDev == paNoDevice) {
            [self releaseBlackHoleRoute];
            return NO;
        }

        atomic_store_explicit(&_state->outputMode, SGOutputModeArmedSilence, memory_order_release);
        PaStreamParameters outParams = {0};
        outParams.device = outDev;
        outParams.channelCount = kOutputChannels;
        outParams.sampleFormat = paFloat32;
        outParams.suggestedLatency = 0.015;

        PaError err = Pa_OpenStream(&_outStream, NULL, &outParams, kOutputSampleRate, 256, paNoFlag, outputCallback, _state);
        if (err != paNoError || Pa_StartStream(_outStream) != paNoError) {
            [self logMsg:[NSString stringWithFormat:@"Failed to start BlackHole output: %s", Pa_GetErrorText(err)]];
            if (_outStream) { Pa_CloseStream(_outStream); _outStream = NULL; }
            [self releaseBlackHoleRoute];
            return NO;
        }
    }

    [self logMsg:@"BlackHole 2ch pre-roll route armed"];
    return YES;
}

- (void)beginPreRollReplayWithDelayMs:(int)delayMs {
    if (!_outStream) return;
    uint64_t w = atomic_load_explicit(&_state->writeFrame, memory_order_acquire);
    uint64_t onset = atomic_load_explicit(&_state->speechOnsetFrame, memory_order_acquire);
    BOOL usePreRoll = atomic_load_explicit(&_state->preRollEnabled, memory_order_relaxed);

    uint64_t startFrame = (w > 512) ? (w - 512) : 0;
    SGOutputMode nextMode = SGOutputModeLivePassthrough;

    if (usePreRoll && onset > 0 && w > onset && (w - onset) < (uint64_t)(kRingMaxFrames - 4800)) {
        startFrame = onset;
        nextMode = SGOutputModeReplayCatchup;
    }

    atomic_store_explicit(&_state->readPosInitFrame, startFrame, memory_order_release);
    atomic_store_explicit(&_state->readPosNeedsInit, true, memory_order_release);
    atomic_store_explicit(&_state->replayStartCountdownFrames, (delayMs > 0) ? (delayMs * kOutputSampleRate / 1000) : 0, memory_order_release);
    atomic_store_explicit(&_state->outputMode, (int)nextMode, memory_order_release);

    int preRollMs = (w > startFrame) ? (int)((double)(w - startFrame) * 1000.0 / _state->inputSampleRate) : 0;
    [self logMsg:[NSString stringWithFormat:@"Replay engaged (%s, pre-roll=%dms, settle=%dms)",
                  nextMode == SGOutputModeReplayCatchup ? "PreRoll+CatchUp" : "Live", preRollMs, delayMs]];
}

- (void)releaseBlackHoleRoute {
    atomic_store_explicit(&_state->outputMode, SGOutputModeIdle, memory_order_release);
    atomic_store_explicit(&_state->speechOnsetFrame, 0, memory_order_release);
    if (_outStream) {
        Pa_AbortStream(_outStream);
        Pa_CloseStream(_outStream);
        _outStream = NULL;
    }
    if (_ownsDefaultInput) {
        AudioDeviceID restore = _savedInputDevice;
        if (!restore) {
            NSString *uid = [[NSString stringWithContentsOfFile:_markerPath encoding:NSUTF8StringEncoding error:NULL]
                             stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            restore = caDeviceWithUID(uid);
        }
        if (restore && caDefaultInput() == _busDevice) {
            caSelectDefaultInput(restore);
        }
        _ownsDefaultInput = NO;
        _savedInputDevice = 0;
        [[NSFileManager defaultManager] removeItemAtPath:_markerPath error:NULL];
        [self logMsg:[NSString stringWithFormat:@"BlackHole route released; restored '%@'",
                      caString(caDefaultInput(), kAudioObjectPropertyName) ?: @"default input"]];
    }
}

#pragma mark - Process Audio State Queries

- (NSString *)otherAppCapturingMicName {
    pid_t me = getpid();
    SGPreferences *prefs = [SGPreferences shared];
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)) {
        AudioObjectID obj = n.unsignedIntValue;
        pid_t pid = (pid_t)caNumber(obj, kAudioProcessPropertyPID);
        if (!pid || pid == me) continue;
        if (!caNumber(obj, kAudioProcessPropertyIsRunningInput)) continue;
        char path[4096] = {0};
        if (proc_pidpath(pid, path, sizeof(path)) <= 0) continue;
        NSString *pStr = [NSString stringWithUTF8String:path];
        NSString *base = pStr.lastPathComponent;
        // Ignore system capture daemon & Skydive helpers
        if ([base isEqualToString:@"replayd"] ||
            [base isEqualToString:@"coreaudiod"] ||
            [base isEqualToString:@"Skydive"] ||
            [base isEqualToString:@"SkydiveHelper"] ||
            [base isEqualToString:@"ScarlettRoute"]) {
            continue;
        }
        NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
        NSString *displayName = (app.localizedName.length > 0) ? app.localizedName : base;
        if ([prefs isMicGuardAppIgnored:base] || [prefs isMicGuardAppIgnored:displayName]) {
            continue;
        }
        return displayName;
    }
    return nil;
}

- (BOOL)isReplaydReadingInput {
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)) {
        AudioObjectID obj = n.unsignedIntValue;
        pid_t pid = (pid_t)caNumber(obj, kAudioProcessPropertyPID);
        if (!pid || pid == getpid()) continue;
        if (!caNumber(obj, kAudioProcessPropertyIsRunningInput)) continue;
        char path[4096] = {0};
        if (proc_pidpath(pid, path, sizeof(path)) > 0 && strcmp(path, "/usr/libexec/replayd") == 0) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)isReplaydReadingBlackHole {
    AudioDeviceID bh = _busDevice ?: caDeviceNamed(kBlackHoleName);
    if (!bh) return NO;
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)) {
        AudioObjectID obj = n.unsignedIntValue;
        pid_t pid = (pid_t)caNumber(obj, kAudioProcessPropertyPID);
        if (!pid || pid == getpid()) continue;
        if (!caNumber(obj, kAudioProcessPropertyIsRunningInput)) continue;
        if (![caObjects(obj, kAudioProcessPropertyDevices, kAudioObjectPropertyScopeInput) containsObject:@(bh)]) continue;
        char path[4096] = {0};
        if (proc_pidpath(pid, path, sizeof(path)) > 0 && strcmp(path, "/usr/libexec/replayd") == 0) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)isSkydivePlayingOutputForPid:(pid_t)skydivePid {
    if (skydivePid <= 0) return NO;
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)) {
        AudioObjectID obj = n.unsignedIntValue;
        pid_t pid = (pid_t)caNumber(obj, kAudioProcessPropertyPID);
        if (pid == skydivePid && caNumber(obj, kAudioProcessPropertyIsRunningOutput)) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)isAnyOtherAppPlayingOutput {
    pid_t me = getpid();
    for (NSNumber *n in caObjects(kAudioObjectSystemObject, kAudioHardwarePropertyProcessObjectList, kAudioObjectPropertyScopeGlobal)) {
        AudioObjectID obj = n.unsignedIntValue;
        pid_t pid = (pid_t)caNumber(obj, kAudioProcessPropertyPID);
        if (!pid || pid == me) continue;
        if (caNumber(obj, kAudioProcessPropertyIsRunningOutput)) return YES;
    }
    return NO;
}

#pragma mark - Ring Buffer Reader (for On-Device WakeWordEngine)

- (double)inputSampleRate {
    return _state->inputSampleRate > 0 ? _state->inputSampleRate : (double)kOutputSampleRate;
}

- (uint64_t)currentWriteFrame {
    return atomic_load_explicit(&_state->writeFrame, memory_order_acquire);
}

- (uint64_t)lastSpeechOnsetFrame {
    return atomic_load_explicit(&_state->speechOnsetFrame, memory_order_acquire);
}

- (NSUInteger)copyMonoFramesFrom:(uint64_t)startFrame maxFrames:(NSUInteger)maxFrames intoBuffer:(float *)dst {
    if (!dst || maxFrames == 0) return 0;
    uint64_t w = atomic_load_explicit(&_state->writeFrame, memory_order_acquire);
    if (w <= startFrame) return 0;
    uint64_t avail = w - startFrame;
    if (avail > (uint64_t)(kRingMaxFrames - 2400)) {
        startFrame = w - (uint64_t)(kRingMaxFrames - 2400);
        avail = w - startFrame;
    }
    NSUInteger toCopy = (avail < (uint64_t)maxFrames) ? (NSUInteger)avail : maxFrames;
    for (NSUInteger i = 0; i < toCopy; i++) {
        size_t pos = (size_t)((startFrame + i) % kRingMaxFrames) * kOutputChannels;
        float l = _state->ring[pos];
        float r = _state->ring[pos + 1];
        dst[i] = (fabsf(l) >= fabsf(r)) ? l : r;
    }
    return toCopy;
}

@end
