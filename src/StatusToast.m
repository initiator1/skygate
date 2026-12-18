#import "StatusToast.h"

@interface SGToastPanel : NSPanel
@end

@implementation SGToastPanel
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeMainWindow { return NO; }
@end

@interface SGStatusToast ()
@property (nonatomic, strong) SGToastPanel *panel;
@property (nonatomic, strong) NSTimer *dismissTimer;
@property (nonatomic, copy) void (^actionHandler)(void);
@property (nonatomic, copy, readwrite) NSString *activeTag;
@end

@implementation SGStatusToast

- (BOOL)isVisible {
    return self.panel != nil && self.panel.isVisible;
}

- (void)showAnchoredToStatusButton:(NSStatusBarButton *)anchorButton
                               tag:(NSString *)tag
                        symbolName:(NSString *)symbolName
                             tint:(NSColor *)tint
                             title:(NSString *)title
                          subtitle:(NSString *)subtitle
                       actionTitle:(NSString *)actionTitle
                          duration:(NSTimeInterval)duration
                         onAction:(void (^)(void))onAction {
    [self dismissImmediate];

    self.activeTag = tag ?: @"";
    self.actionHandler = onAction;

    BOOL hasAction = (actionTitle.length > 0 && onAction != nil);
    CGFloat width = hasAction ? 360.0 : 310.0;
    CGFloat height = 64.0;

    NSRect frame = NSMakeRect(0, 0, width, height);
    SGToastPanel *panel = [[SGToastPanel alloc] initWithContentRect:frame
                                                          styleMask:(NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel)
                                                            backing:NSBackingStoreBuffered
                                                              defer:NO];
    panel.opaque = NO;
    panel.backgroundColor = [NSColor clearColor];
    panel.hasShadow = YES;
    panel.level = NSStatusWindowLevel;
    panel.hidesOnDeactivate = NO;
    panel.collectionBehavior = (NSWindowCollectionBehaviorCanJoinAllSpaces |
                                NSWindowCollectionBehaviorFullScreenAuxiliary |
                                NSWindowCollectionBehaviorTransient);

    NSVisualEffectView *bg = [[NSVisualEffectView alloc] initWithFrame:frame];
    bg.material = NSVisualEffectMaterialHUDWindow;
    bg.blendingMode = NSVisualEffectBlendingModeBehindWindow;
    bg.state = NSVisualEffectStateActive;
    bg.wantsLayer = YES;
    bg.layer.cornerRadius = 13.0;
    bg.layer.masksToBounds = YES;
    bg.layer.borderWidth = 1.0;
    bg.layer.borderColor = [[NSColor colorWithWhite:1.0 alpha:0.14] CGColor];
    panel.contentView = bg;

    // Leading SF Symbol badge
    NSImageView *iconView = [[NSImageView alloc] initWithFrame:NSMakeRect(14, 18, 28, 28)];
    NSImageSymbolConfiguration *cfg = [NSImageSymbolConfiguration configurationWithPointSize:18.0 weight:NSFontWeightSemibold];
    NSImage *img = [NSImage imageWithSystemSymbolName:(symbolName ?: @"info.circle.fill") accessibilityDescription:title];
    if (img) {
        img = [img imageWithSymbolConfiguration:cfg] ?: img;
        iconView.image = img;
        iconView.contentTintColor = tint ?: [NSColor systemOrangeColor];
    }
    [bg addSubview:iconView];

    // Dismiss X button (top-right)
    NSButton *closeBtn = [[NSButton alloc] initWithFrame:NSMakeRect(width - 24, height - 24, 18, 18)];
    closeBtn.bordered = NO;
    closeBtn.bezelStyle = NSBezelStyleInline;
    closeBtn.title = @"";
    NSImage *xImg = [NSImage imageWithSystemSymbolName:@"xmark" accessibilityDescription:@"Dismiss"];
    if (xImg) {
        NSImageSymbolConfiguration *xCfg = [NSImageSymbolConfiguration configurationWithPointSize:9.5 weight:NSFontWeightBold];
        closeBtn.image = [xImg imageWithSymbolConfiguration:xCfg] ?: xImg;
        closeBtn.contentTintColor = [NSColor secondaryLabelColor];
    }
    closeBtn.target = self;
    closeBtn.action = @selector(onDismissClick:);
    [bg addSubview:closeBtn];

    // Optional right-aligned 1-click action pill button
    CGFloat textMaxRight = width - 26.0;
    if (hasAction) {
        NSButton *actBtn = [NSButton buttonWithTitle:actionTitle target:self action:@selector(onActionClick:)];
        actBtn.bezelStyle = NSBezelStyleRounded;
        actBtn.controlSize = NSControlSizeSmall;
        actBtn.font = [NSFont systemFontOfSize:11.5 weight:NSFontWeightSemibold];
        [actBtn sizeToFit];
        CGFloat bw = MAX(72.0, MIN(124.0, NSWidth(actBtn.frame) + 12.0));
        CGFloat bh = 26.0;
        CGFloat bx = width - 24.0 - bw - 4.0;
        CGFloat by = (height - bh) / 2.0;
        actBtn.frame = NSMakeRect(bx, by, bw, bh);
        [bg addSubview:actBtn];
        textMaxRight = bx - 10.0;
    }

    CGFloat textX = 50.0;
    CGFloat textW = MAX(100.0, textMaxRight - textX);

    NSTextField *titleLabel = [NSTextField labelWithString:(title ?: @"Skygate")];
    titleLabel.frame = NSMakeRect(textX, 34, textW, 18);
    titleLabel.font = [NSFont systemFontOfSize:12.5 weight:NSFontWeightSemibold];
    titleLabel.textColor = [NSColor labelColor];
    titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [bg addSubview:titleLabel];

    NSTextField *subLabel = [NSTextField labelWithString:(subtitle ?: @"")];
    subLabel.frame = NSMakeRect(textX, 14, textW, 18);
    subLabel.font = [NSFont systemFontOfSize:11.2 weight:NSFontWeightRegular];
    subLabel.textColor = [NSColor secondaryLabelColor];
    subLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    [bg addSubview:subLabel];

    // Anchor cleanly under the menu bar status item, clamped inside visible screen bounds
    NSScreen *screen = anchorButton.window.screen ?: [NSScreen mainScreen];
    NSRect vis = screen ? screen.visibleFrame : NSMakeRect(0, 0, 1440, 900);
    CGFloat x = NSMaxX(vis) - width - 16.0;
    CGFloat y = NSMaxY(vis) - height - 8.0;
    if (anchorButton.window) {
        NSRect anchorRect = anchorButton.window.frame;
        if (NSWidth(anchorRect) > 0) {
            x = NSMidX(anchorRect) - (width / 2.0);
            y = NSMinY(anchorRect) - height - 8.0;
        }
    }
    x = MAX(NSMinX(vis) + 12.0, MIN(x, NSMaxX(vis) - width - 12.0));
    y = MAX(NSMinY(vis) + 12.0, MIN(y, NSMaxY(vis) - height - 6.0));
    [panel setFrameOrigin:NSMakePoint(round(x), round(y))];

    panel.alphaValue = 0.0;
    [panel orderFrontRegardless];
    self.panel = panel;

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.16;
        panel.animator.alphaValue = 1.0;
    } completionHandler:nil];

    NSTimeInterval stay = (duration > 0) ? duration : 4.8;
    __weak typeof(self) weakSelf = self;
    self.dismissTimer = [NSTimer scheduledTimerWithTimeInterval:stay repeats:NO block:^(NSTimer *t) {
        (void)t;
        [weakSelf dismiss];
    }];
}

- (void)onActionClick:(id)sender {
    (void)sender;
    void (^handler)(void) = self.actionHandler;
    [self dismiss];
    if (handler) handler();
}

- (void)onDismissClick:(id)sender {
    (void)sender;
    [self dismiss];
}

- (void)dismiss {
    [self.dismissTimer invalidate];
    self.dismissTimer = nil;
    SGToastPanel *closing = self.panel;
    self.panel = nil;
    self.actionHandler = nil;
    self.activeTag = @"";
    if (!closing) return;

    [NSAnimationContext runAnimationGroup:^(NSAnimationContext *ctx) {
        ctx.duration = 0.20;
        closing.animator.alphaValue = 0.0;
    } completionHandler:^{
        [closing orderOut:nil];
    }];
}

- (void)dismissImmediate {
    [self.dismissTimer invalidate];
    self.dismissTimer = nil;
    if (self.panel) {
        [self.panel orderOut:nil];
        self.panel = nil;
    }
    self.actionHandler = nil;
    self.activeTag = @"";
}

@end
