/*
 * PerfPopoverView — 状态栏性能悬浮窗（纯 AppKit 绘制）
 *
 * 为什么不用 WKWebView：WebView 是独立进程合成的远程图层，会阻挡
 * NSPopover 系统玻璃材质对桌面的采样，且 CSS backdrop-filter 无法
 * 模糊 Web 层之外的桌面内容。原生绘制让液态玻璃（macOS 26+）/
 * 毛玻璃（低版本）直接生效，布局与文字由代码精确计算，无滚动条
 * 与溢出问题。
 *
 * 布局是唯一事实来源：drawRect 与 mouseDown 共用同一份布局函数，
 * 所有点击区域在绘制时登记，保证所见即所点。
 */
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface PerfPopoverView : NSView

/* 用户操作回调（由 AppDelegate 接到引擎） */
@property (nonatomic, copy) void (^onSetPower)(int raw);
@property (nonatomic, copy) void (^onSetBoost)(int pct);
@property (nonatomic, copy) void (^onAction)(NSString *act);

/* 界面语言：YES=简体中文（默认），NO=English。设置后需 setNeedsDisplay */
@property (nonatomic, assign) BOOL zh;

/* 每秒由 AppDelegate 喂最新数据；内部维护历史曲线并触发重绘 */
- (void)updateWithSys:(NSDictionary *)sys fanState:(NSDictionary *)fanState;

@end

NS_ASSUME_NONNULL_END
