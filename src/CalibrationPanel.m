#import "CalibrationPanel.h"
#import "Preferences.h"

@interface SGMeterView : NSView
@property (nonatomic, assign) float rmsDb;
@property (nonatomic, assign) float floorDb;
@property (nonatomic, assign) float thresholdDb;
@end

@implementation SGMeterView

static CGFloat dbToNorm(float db) {
    float clamped = fmaxf(-85.0f, fminf(-10.0f, db));
    return (CGFloat)((clamped + 85.0f) / 75.0f);
}

- (void)drawRect:(NSRect)dirtyRect {
    (void)dirtyRect;
    NSRect b = self.bounds;
    CGFloat radius = b.size.height * 0.5;

    NSBezierPath *bg = [NSBezierPath bezierPathWithRoundedRect:b xRadius:radius yRadius:radius];
    [[NSColor colorWithWhite:0.14 alpha:0.9] setFill];
    [bg fill];

    CGFloat levelX = dbToNorm(self.rmsDb) * b.size.width;
    if (levelX > 1.0) {
        NSRect fillRect = NSMakeRect(0, 0, levelX, b.size.height);
        BOOL triggered = (self.rmsDb >= self.thresholdDb);
        NSColor *fillColor = triggered
            ? [NSColor colorWithCalibratedRed:0.16 green:0.78 blue:0.98 alpha:1.0]
            : [NSColor colorWithCalibratedRed:0.30 green:0.52 blue:0.76 alpha:0.85];
        [NSGraphicsContext saveGraphicsState];
        [bg addClip];
        [fillColor setFill];
        NSRectFill(fillRect);
        [NSGraphicsContext restoreGraphicsState];
    }

    // Noise floor marker (subtle gray line)
    CGFloat floorX = dbToNorm(self.floorDb) * b.size.width;
    [[NSColor colorWithWhite:0.75 alpha:0.65] setFill];
    NSRectFill(NSMakeRect(floorX - 1.0, 2.0, 2.0, b.size.height - 4.0));

    // Active trigger threshold marker (bright amber line)
    CGFloat threshX = dbToNorm(self.thresholdDb) * b.size.width;
    [[NSColor systemOrangeColor] setFill];
    NSRectFill(NSMakeRect(threshX - 1.5, 0.0, 3.0, b.size.height));

    [[NSColor colorWithWhite:1.0 alpha:0.15] setStroke];
    bg.lineWidth = 1.0;
    [bg stroke];
}

@end

@interface SGCalibrationPanelController () <NSWindowDelegate> {
    SGAudioEngine *_audio;
    dispatch_block_t _onUpdate;
    NSTimer *_meterTimer;
    SGMeterView *_meterView;
    NSTextField *_liveLabel;
    NSSlider *_minSlider;
    NSTextField *_minValLabel;
    NSSlider *_marginSlider;
    NSTextField *_marginValLabel;
    NSButton *_calibrateBtn;
    NSTextField *_statusLabel;

    BOOL _isCalibrating;
    NSTimeInterval _calStart;
    float _calRoomPeakDb;
    float _calRoomFloorSum;
    int _calRoomSamples;
    float _calSpeechPeakDb;
}
@end

@implementation SGCalibrationPanelController

- (instancetype)initWithAudioEngine:(SGAudioEngine *)audioEngine onUpdate:(dispatch_block_t)onUpdate {
    NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, 440, 318)
                                                styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                                  backing:NSBackingStoreBuffered
                                                    defer:NO];
    panel.title = @"Skygate — Voice Sensitivity & Calibration";
    panel.level = NSFloatingWindowLevel;
    panel.releasedWhenClosed = NO;

    self = [super initWithWindow:panel];
    if (self) {
        _audio = audioEngine;
        _onUpdate = [onUpdate copy];
        panel.delegate = self;
        [self buildUI];
    }
    return self;
}

- (NSTextField *)makeLabel:(NSString *)text frame:(NSRect)frame size:(CGFloat)size bold:(BOOL)bold color:(NSColor *)color {
    NSTextField *tf = [[NSTextField alloc] initWithFrame:frame];
    tf.stringValue = text;
    tf.editable = NO;
    tf.bezeled = NO;
    tf.drawsBackground = NO;
    tf.font = bold ? [NSFont boldSystemFontOfSize:size] : [NSFont systemFontOfSize:size];
    tf.textColor = color ?: [NSColor labelColor];
    return tf;
}

- (void)buildUI {
    NSView *c = self.window.contentView;

    [c addSubview:[self makeLabel:@"Live Microphone Level (Orange line = Wake Trigger)"
                            frame:NSMakeRect(20, 282, 400, 18) size:12 bold:YES color:nil]];

    _meterView = [[SGMeterView alloc] initWithFrame:NSMakeRect(20, 256, 400, 20)];
    [c addSubview:_meterView];

    _liveLabel = [self makeLabel:@"Mic: -- dBFS  ·  Floor: -- dBFS  ·  Trigger: -- dBFS"
                           frame:NSMakeRect(20, 232, 400, 18) size:11 bold:NO color:[NSColor secondaryLabelColor]];
    [c addSubview:_liveLabel];

    // Slider 1: Minimum Trigger Level
    [c addSubview:[self makeLabel:@"Minimum Trigger Level (dBFS)"
                            frame:NSMakeRect(20, 198, 280, 18) size:12 bold:YES color:nil]];
    _minValLabel = [self makeLabel:@"-46 dBFS" frame:NSMakeRect(320, 198, 100, 18) size:12 bold:YES color:[NSColor labelColor]];
    _minValLabel.alignment = NSTextAlignmentRight;
    [c addSubview:_minValLabel];

    _minSlider = [NSSlider sliderWithValue:-46.0 minValue:-65.0 maxValue:-20.0 target:self action:@selector(onSliderChanged:)];
    _minSlider.frame = NSMakeRect(20, 174, 400, 20);
    _minSlider.continuous = YES;
    [c addSubview:_minSlider];

    // Slider 2: Margin Above Room Floor
    [c addSubview:[self makeLabel:@"Margin Above Room Noise (dB)"
                            frame:NSMakeRect(20, 142, 280, 18) size:12 bold:YES color:nil]];
    _marginValLabel = [self makeLabel:@"+14 dB" frame:NSMakeRect(320, 142, 100, 18) size:12 bold:YES color:[NSColor labelColor]];
    _marginValLabel.alignment = NSTextAlignmentRight;
    [c addSubview:_marginValLabel];

    _marginSlider = [NSSlider sliderWithValue:14.0 minValue:6.0 maxValue:24.0 target:self action:@selector(onSliderChanged:)];
    _marginSlider.frame = NSMakeRect(20, 118, 400, 20);
    _marginSlider.continuous = YES;
    [c addSubview:_marginSlider];

    // Presets + Auto-Calibrate row
    NSButton *bQuiet = [NSButton buttonWithTitle:@"Quiet Room" target:self action:@selector(onPresetQuiet:)];
    bQuiet.frame = NSMakeRect(20, 76, 92, 28);
    [c addSubview:bQuiet];

    NSButton *bNorm = [NSButton buttonWithTitle:@"Normal" target:self action:@selector(onPresetNormal:)];
    bNorm.frame = NSMakeRect(118, 76, 76, 28);
    [c addSubview:bNorm];

    NSButton *bStrict = [NSButton buttonWithTitle:@"Strict" target:self action:@selector(onPresetStrict:)];
    bStrict.frame = NSMakeRect(200, 76, 70, 28);
    [c addSubview:bStrict];

    _calibrateBtn = [NSButton buttonWithTitle:@"Auto-Calibrate (4s)" target:self action:@selector(onAutoCalibrate:)];
    _calibrateBtn.bezelStyle = NSBezelStyleRounded;
    _calibrateBtn.keyEquivalent = @"\r";
    _calibrateBtn.frame = NSMakeRect(276, 76, 144, 28);
    [c addSubview:_calibrateBtn];

    _statusLabel = [self makeLabel:@"Tip: Works best in private, quiet rooms. Watch the bar while speaking."
                             frame:NSMakeRect(20, 18, 400, 44) size:11 bold:NO color:[NSColor secondaryLabelColor]];
    _statusLabel.maximumNumberOfLines = 3;
    _statusLabel.lineBreakMode = NSLineBreakByWordWrapping;
    [c addSubview:_statusLabel];
}

- (void)syncFromPreferences {
    SGPreferences *p = [SGPreferences shared];
    NSString *mic = _audio.activeMicName;
    double minDb = [p effectiveMinThresholdDbForMic:mic];
    double marginDb = [p effectiveMarginAboveFloorDbForMic:mic];
    _minSlider.doubleValue = minDb;
    _marginSlider.doubleValue = marginDb;
    _minValLabel.stringValue = [NSString stringWithFormat:@"%.0f dBFS", minDb];
    _marginValLabel.stringValue = [NSString stringWithFormat:@"+%.0f dB", marginDb];
    if (mic.length > 0) {
        self.window.title = [NSString stringWithFormat:@"Skygate — Voice Calibration (%@)", mic];
    }
}

- (void)showPanel {
    [self syncFromPreferences];
    [self.window center];
    [NSApp activateIgnoringOtherApps:YES];
    [self.window makeKeyAndOrderFront:nil];

    [_meterTimer invalidate];
    __weak typeof(self) weakSelf = self;
    _meterTimer = [NSTimer scheduledTimerWithTimeInterval:0.05 repeats:YES block:^(NSTimer *t) {
        (void)t;
        [weakSelf tickMeter];
    }];
}

- (void)windowWillClose:(NSNotification *)notification {
    (void)notification;
    [_meterTimer invalidate];
    _meterTimer = nil;
    _isCalibrating = NO;
    _audio.calibrationSuppressionActive = NO;
}

- (void)tickMeter {
    float rms = _audio.lastRmsDb;
    float flr = _audio.noiseFloorDb;
    NSString *mic = _audio.activeMicName;
    SGPreferences *prefs = [SGPreferences shared];
    float thr = fmaxf(flr + (float)[prefs effectiveMarginAboveFloorDbForMic:mic],
                      (float)[prefs effectiveMinThresholdDbForMic:mic]);

    _meterView.rmsDb = rms;
    _meterView.floorDb = flr;
    _meterView.thresholdDb = thr;
    [_meterView setNeedsDisplay:YES];

    _liveLabel.stringValue = [NSString stringWithFormat:@"Mic: %.1f dBFS  ·  Room Floor: %.1f dBFS  ·  Trigger: %.1f dBFS",
                              rms, flr, thr];

    if (_isCalibrating) {
        NSTimeInterval elapsed = NSProcessInfo.processInfo.systemUptime - _calStart;
        if (elapsed < 2.0) {
            if (rms > _calRoomPeakDb) _calRoomPeakDb = rms;
            _calRoomFloorSum += rms;
            _calRoomSamples++;
            _statusLabel.stringValue = [NSString stringWithFormat:@"Step 1/2 (%.1fs): Stay quiet — measuring your room noise…", 2.0 - elapsed];
        } else if (elapsed < 4.0) {
            if (rms > _calSpeechPeakDb) _calSpeechPeakDb = rms;
            _statusLabel.stringValue = [NSString stringWithFormat:@"Step 2/2 (%.1fs): Say a normal command now (e.g. \"scroll down\")…", 4.0 - elapsed];
        } else {
            _isCalibrating = NO;
            _audio.calibrationSuppressionActive = NO;
            _calibrateBtn.enabled = YES;

            float avgRoom = (_calRoomSamples > 0) ? (_calRoomFloorSum / (float)_calRoomSamples) : flr;
            if (_calSpeechPeakDb < _calRoomPeakDb + 5.0f) {
                _statusLabel.stringValue = @"Calibration couldn't hear speech clearly above room noise. Try speaking normally during Step 2.";
            } else {
                // Place threshold cleanly between room peak and speech peak, biased slightly above room noise
                double idealMin = (_calRoomPeakDb * 0.55) + (_calSpeechPeakDb * 0.45);
                idealMin = fmax(-62.0, fmin(-22.0, idealMin));
                double idealMargin = fmax(8.0, fmin(20.0, (double)(_calSpeechPeakDb - avgRoom) * 0.45));

                SGPreferences *p = [SGPreferences shared];
                [p saveCalibrationMinDb:round(idealMin) marginDb:round(idealMargin) forMic:_audio.activeMicName];
                [_audio reloadPreferences];
                [self syncFromPreferences];
                if (_onUpdate) _onUpdate();

                _statusLabel.stringValue = [NSString stringWithFormat:
                    @"Saved for %@! Room peak %.0f dBFS · Voice %.0f dBFS → Trigger %.0f dBFS (+%.0f dB).",
                    _audio.activeMicName.length ? _audio.activeMicName : @"this mic",
                    _calRoomPeakDb, _calSpeechPeakDb,
                    [p effectiveMinThresholdDbForMic:_audio.activeMicName],
                    [p effectiveMarginAboveFloorDbForMic:_audio.activeMicName]];
            }
        }
    }
}

- (void)onSliderChanged:(id)sender {
    (void)sender;
    SGPreferences *p = [SGPreferences shared];
    [p saveCalibrationMinDb:round(_minSlider.doubleValue) marginDb:round(_marginSlider.doubleValue) forMic:_audio.activeMicName];
    [_audio reloadPreferences];
    [self syncFromPreferences];
    if (_onUpdate) _onUpdate();
}

- (void)applyPreset:(SGSensitivity)preset {
    [[SGPreferences shared] applySensitivityPreset:preset];
    [_audio reloadPreferences];
    [self syncFromPreferences];
    if (_onUpdate) _onUpdate();
}

- (void)onPresetQuiet:(id)sender  { (void)sender; [self applyPreset:SGSensitivityQuietRoom]; }
- (void)onPresetNormal:(id)sender { (void)sender; [self applyPreset:SGSensitivityNormal]; }
- (void)onPresetStrict:(id)sender { (void)sender; [self applyPreset:SGSensitivityStrict]; }

- (void)onAutoCalibrate:(id)sender {
    (void)sender;
    if (_isCalibrating) return;
    _isCalibrating = YES;
    _audio.calibrationSuppressionActive = YES;
    _calibrateBtn.enabled = NO;
    _calStart = NSProcessInfo.processInfo.systemUptime;
    _calRoomPeakDb = -100.0f;
    _calRoomFloorSum = 0.0f;
    _calRoomSamples = 0;
    _calSpeechPeakDb = -100.0f;
}

@end
