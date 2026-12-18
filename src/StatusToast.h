#import <Cocoa/Cocoa.h>

@interface SGStatusToast : NSObject

@property (nonatomic, readonly) BOOL isVisible;
@property (nonatomic, readonly, copy) NSString *activeTag;

- (void)showAnchoredToStatusButton:(NSStatusBarButton *)anchorButton
                               tag:(NSString *)tag
                        symbolName:(NSString *)symbolName
                             tint:(NSColor *)tint
                             title:(NSString *)title
                          subtitle:(NSString *)subtitle
                       actionTitle:(NSString *)actionTitle
                          duration:(NSTimeInterval)duration
                         onAction:(void (^)(void))onAction;

- (void)dismiss;

@end
