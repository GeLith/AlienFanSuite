#import <AppKit/AppKit.h>
#import <WebKit/WebKit.h>

@interface AppDelegate : NSObject <NSApplicationDelegate, WKNavigationDelegate, NSWindowDelegate>
@property (nonatomic, strong) NSWindow *window;
/* 状态栏单击弹出的性能悬浮窗 */
- (void)togglePerformancePopover:(id)sender;
@end
