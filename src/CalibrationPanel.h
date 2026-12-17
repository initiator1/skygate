#import <Cocoa/Cocoa.h>
#import "AudioEngine.h"

@interface SGCalibrationPanelController : NSWindowController

- (instancetype)initWithAudioEngine:(SGAudioEngine *)audioEngine onUpdate:(dispatch_block_t)onUpdate;
- (void)showPanel;

@end
