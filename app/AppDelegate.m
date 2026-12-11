#import "AppDelegate.h"
#import <WebKit/WebKit.h>
#import "curve.h"
#import "AFBridge.h"
#import "SysMonitor.h"
#import "PerfPopoverView.h"
#import <objc/runtime.h>

/* ---------- macOS 26 WindowServer 约束刷屏修复（方案 A，治本） ----------
 * 背景：macOS 26 起 AppKit 的 -[NSWindow _needsTilingConstraintUpdate] 在应用
 * 非激活时对每次 layout pass 推送全屏平铺约束；NSStatusBarWindow 不参与平铺、
 * 在 WindowServer 侧没有有效窗口 ID，于是状态栏每秒更新都产生 3 条被拒绝的
 * _CGXPackagesSetWindowConstraints。持续刷屏会让 WindowServer 进入劣化状态
 * （40-50% CPU、动画周期性顿挫）。
 * 修复：swizzle 该私有方法，对 NSStatusBarWindow 直接返回 NO（不参与平铺）。
 * 来源：jundot/omlx#5049 验证、exelban/stats#3395 落地。
 */
@interface NSWindow (AFCStatusBarTilingFix)
- (BOOL)afc_needsTilingConstraintUpdate;
@end

@implementation NSWindow (AFCStatusBarTilingFix)
- (BOOL)afc_needsTilingConstraintUpdate {
    if ([NSStringFromClass([self class]) containsString:@"NSStatusBarWindow"]) {
        return NO;   /* 状态栏窗口不参与全屏平铺，拒绝约束同步 */
    }
    /* 交换后这里调到的是原实现 */
    return [self afc_needsTilingConstraintUpdate];
}
@end

static void AFCDisableStatusBarTilingConstraintSpam(void)
{
    SEL orig = NSSelectorFromString(@"_needsTilingConstraintUpdate");
    Method m1 = class_getInstanceMethod([NSWindow class], orig);
    Method m2 = class_getInstanceMethod([NSWindow class],
                                        @selector(afc_needsTilingConstraintUpdate));
    if (m1 && m2) method_exchangeImplementations(m1, m2);
}

#define W 1220.0
#define H 820.0

/* 菜单栏与窗口标题跟随 Web UI 的语言设置 */
static NSString *AFLS(NSString *zh, NSString *en)
{
    return [[AFBridge currentLanguage] isEqualToString:@"en"] ? en : zh;
}

@interface AppDelegate () <NSPopoverDelegate>
@property (nonatomic, strong) WKWebView *webView;
@property (nonatomic, strong) AFBridge *bridge;
@property (nonatomic, strong) AFCurveEngine *engine;
@property (nonatomic, strong) NSStatusItem *statusItem;
@property (nonatomic, strong) NSTimer *uiTimer;
/* 性能悬浮窗：纯 AppKit 绘制（玻璃由 NSPopover 系统材质承担） */
@property (nonatomic, strong) NSPopover *perfPopover;
@property (nonatomic, strong) PerfPopoverView *perfView;
/* 点击外部自动关闭：全局(其他 App/桌面) + 本地(本 App 其他窗口)事件监测兜底 */
@property (nonatomic, strong) id perfGlobalMonitor;
@property (nonatomic, strong) id perfLocalMonitor;
/* 最近一次 popover 关闭时间（防抖：避免"点图标想关闭却因 toggle 重开"） */
@property (nonatomic, assign) CFAbsoluteTime perfLastClose;
@end

@implementation AppDelegate

- (void)applicationDidFinishLaunching:(NSNotification *)aNotification
{
    /* 必须在任何状态栏窗口创建之前生效 */
    AFCDisableStatusBarTilingConstraintSpam();

    _engine = [AFCurveEngine shared];
    [_engine connect];

    _bridge = [[AFBridge alloc] initWithEngine:_engine];
    __weak AppDelegate *weakSelf = self;
    _bridge.onEngineChanged = ^(BOOL running) {
        [weakSelf.bridge pushTelemetry];
    };
    _bridge.onLanguageChanged = ^(NSString *language) {
        weakSelf.window.title = AFLS(@"FanControl — Alienware 风扇控制",
                                     @"FanControl — Alienware Fan Control");
        if (weakSelf.perfView) [weakSelf.perfView setNeedsDisplay:YES];  /* 文案按新语言重绘 */
    };
    _bridge.onMenuTempSourceChanged = ^{
        [weakSelf updateStatusBarTitle];
    };
    _bridge.onTempUnitChanged = ^{
        [weakSelf updateStatusBarTitle];
    };

    [self buildWindow];
    [self buildStatusBar];

    /* 依据记忆恢复曲线引擎：重启后按钮显示与实际运行严格一致。
       上次启用→自动 start（按钮显示“停用曲线”）；上次停用→保持 stop，
       不再出现“按钮写着启用曲线、实际风扇却是曲线在驱动”的状态漂移。 */
    if (_engine.connected && [AFCurveEngine curveEnabledRemembered]) {
        [_engine start];
    } else if (_engine.connected) {
        /* 开机满转已取消的后备保障：曲线未启用时确保 boost 归零，交还 BIOS 控制。
           这样即使还装着旧 kext（BootBoost=100），登录后风扇也不会被顶到满转。 */
        [_engine setFixedBoost:0];
    }

    /* 登录自启带 --background，或用户在设置里开启“启动最小化”时，仅驻留状态栏 */
    BOOL background = [[[NSProcessInfo processInfo] arguments] containsObject:@"--background"];
    if (background || [AFBridge startMinimized]) {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];  /* 隐藏 Dock 图标，纯菜单栏 */
        [_window orderOut:nil];
    } else {
        [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
        [_window makeKeyAndOrderFront:nil];
        [NSApp activateIgnoringOtherApps:YES];
    }

    [self updateStatusBarTitle];

    /* 预创建悬浮窗（原生绘制，无 WebView 加载开销）：不阻塞启动 */
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       [self ensurePerfPopover];
                   });

    if (!_engine.connected) {
        [_bridge pushStatus:[NSString stringWithFormat:@"%@：%@",
                             AFLS(@"驱动未连接", @"Driver not connected"),
                             _engine.lastError ?: AFLS(@"未知错误", @"Unknown error")] warn:YES];
    }

    _uiTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                target:self
                                              selector:@selector(pushTick:)
                                              userInfo:nil repeats:YES];
}

- (BOOL)applicationShouldTerminateAfterLastWindowClosed:(NSApplication *)sender { return NO; }

- (BOOL)windowShouldClose:(NSWindow *)window
{
    /* 菜单栏常驻工具：关闭按钮视为隐藏，窗口对象保留，避免悬空指针 */
    [window orderOut:nil];
    return NO;
}

- (void)applicationWillTerminate:(NSNotification *)notification
{
    [_engine savePresets:_bridge.presets activeName:_bridge.activeName];
}

#pragma mark - 窗口

- (void)buildWindow
{
    NSRect frame = NSMakeRect(80, 60, W, H);
    /* FullSizeContentView：内容铺到标题栏下面，配合透明标题栏做出原生应用的连续观感 */
    _window = [[NSWindow alloc] initWithContentRect:frame
                                          styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable |
                                                    NSWindowStyleMaskMiniaturizable | NSWindowStyleMaskResizable |
                                                    NSWindowStyleMaskFullSizeContentView
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = AFLS(@"FanControl — Alienware 风扇控制",
                         @"FanControl — Alienware Fan Control");
    _window.delegate = self;
    _window.titlebarAppearsTransparent = YES;
    _window.titleVisibility = NSWindowTitleHidden;
    /* 跟随系统外观的动态底色：浅色是浅灰、深色是深灰，与 Web 内容背景衔接 */
    _window.backgroundColor = [NSColor windowBackgroundColor];
    /* appearance = nil 表示跟随系统，WKWebView 的 prefers-color-scheme 才会正确生效 */
    _window.appearance = nil;
    _window.minSize = NSMakeSize(1000, 700);
    /* ARC 下 strong 持有的 NSWindow 必须关掉自动释放：否则点关闭按钮后
       AppKit 会再 release 一次，_window 变野指针，重新显示时必崩 */
    _window.releasedWhenClosed = NO;
    [_window center];

    /* WKWebView 配置：允许访问 app 内部 web 目录 */
    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    WKUserContentController *uc = [WKUserContentController new];
    [uc addScriptMessageHandler:_bridge name:@"af"];
    cfg.userContentController = uc;

    _webView = [[WKWebView alloc] initWithFrame:_window.contentView.bounds configuration:cfg];
    _webView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _webView.navigationDelegate = self;
    _webView.allowsMagnification = NO;
    /* 滚动回弹时露出的底色跟随系统，避免白闪 */
    if (@available(macOS 12.0, *)) {
        _webView.underPageBackgroundColor = [NSColor windowBackgroundColor];
    }
    [_window.contentView addSubview:_webView];
    _bridge.webView = _webView;

    NSURL *webDir = [[NSBundle mainBundle] URLForResource:@"web" withExtension:nil];
    NSURL *index = [webDir URLByAppendingPathComponent:@"index.html"];
    if ([[NSFileManager defaultManager] fileExistsAtPath:index.path]) {
        [_webView loadFileURL:index allowingReadAccessToURL:webDir];
    } else {
        [_webView loadHTMLString:@"<h1 style='color:#fff;font-family:monospace'>web 资源缺失</h1>" baseURL:nil];
    }
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation
{
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                       [self.bridge pushTelemetry];
                   });
}

- (void)webView:(WKWebView *)webView didFailNavigation:(WKNavigation *)navigation withError:(NSError *)error
{
    NSLog(@"[FanControl] web 加载失败: %@", error);
}

- (void)pushTick:(NSTimer *)timer
{
    [_bridge pushTelemetry];
    [self updateStatusBarTitle];
    if (_perfPopover.isShown) [self updatePerfData];
}

/* 采样系统资源 + 风扇状态，喂给原生悬浮窗视图（与首页共用 SysMonitor 数据源） */
- (void)updatePerfData
{
    if (!_perfView) return;
    SysMonitor *mon = [SysMonitor shared];
    [mon sample];
    NSDictionary *snap = [mon snapshot];

    /* 风扇当前状态（直接读引擎，轻量） */
    AFFan fans[AF_MAX_FANS] = {0};
    int nf = [_engine readFans:fans max:AF_MAX_FANS];
    /* 风扇数量诊断：排查"悬浮窗只有一个风扇" */
    static BOOL sDumpedOnce = NO;
    if (!sDumpedOnce) {
        sDumpedOnce = YES;
        NSLog(@"[Perf] 首次风扇采样 nf=%d f0=%d/%dRPM f1=%d/%dRPM",
              nf, fans[0].rpm, fans[0].maxRpm, fans[1].rpm, fans[1].maxRpm);
    }
    if (nf != 2) NSLog(@"[Perf] ⚠️ readFans 返回 %d 个风扇（期望 2）", nf);
    NSMutableArray *fanArr = [NSMutableArray array];
    for (int i = 0; i < nf; i++) {
        [fanArr addObject:@{ @"rpm": @(fans[i].rpm),
                             @"maxRpm": @(fans[i].maxRpm),
                             @"boost": @(fans[i].boost),
                             @"percent": @(fans[i].percent) }];
    }
    int power = [_engine currentPowerRaw];
    NSDictionary *fanState = @{
        @"power": @(power),
        @"boost": @(nf > 0 ? fans[0].boost : -1),
        @"running": @(_engine.running),
        @"modeName": [self modeNameForPower:power] ?: @"--",
        @"fans": [fanArr copy]
    };

    _perfView.zh = [[AFBridge currentLanguage] isEqualToString:@"zh"];
    [_perfView updateWithSys:snap fanState:fanState];
}

/* USTT 模式码 → 显示名（与 Web 端 POWER_NAMES 对齐） */
- (NSString *)modeNameForPower:(int)raw
{
    BOOL zh = [[AFBridge currentLanguage] isEqualToString:@"zh"];
    switch (raw) {
        case 0x00: return zh ? @"手动" : @"Manual";
        case 0xA0: return zh ? @"平衡" : @"Balanced";
        case 0xA1: return zh ? @"平衡-性能" : @"Balanced-Performance";
        case 0xA2: return zh ? @"冷却" : @"Cool";
        case 0xA3: return zh ? @"安静" : @"Quiet";
        case 0xA4: return zh ? @"性能" : @"Performance";
        case 0xA5: return zh ? @"低功耗" : @"Low Power";
        case 0xAB: return zh ? @"G 模式" : @"G Mode";
        default:   return [NSString stringWithFormat:@"0x%02X", raw];
    }
}

/* 按用户选择的来源刷新菜单栏温度：0 最高温 / 1 CPU / 2 显卡 */
- (void)updateStatusBarTitle
{
    int temps[AF_MAX_SENSORS] = {0};
    int n = [_engine readTemps:temps max:AF_MAX_SENSORS];
    NSInteger src = [AFBridge menuTempSource];
    int value = -1000;
    if (src == 1 && n >= 1) {
        value = temps[0];                       /* CPU = 传感器 0 */
    } else if (src == 2 && n >= 2) {
        value = temps[1];                       /* 显卡 = 传感器 1 */
    } else {
        for (int i = 0; i < n; i++) if (temps[i] > value) value = temps[i];
    }
    /* 显示层按用户单位换算；内部temps[]与曲线计算始终为摄氏度 */
    int shown = [AFBridge displayTemp:value];

    /* 方案 B：赋值去重——温度不变时不触碰 button，从源头消除 layout pass。
       （macOS 26 上 NSStatusBarWindow 的每次 layout 都会触发无效约束同步） */
    NSString *newTitle = value > -900
        ? [NSString stringWithFormat:@"%d°", shown] : @"◇°";
    if (![_statusItem.button.title isEqualToString:newTitle]) {
        _statusItem.button.title = newTitle;
    }

    /* 悬浮提示显示两个传感器的读数，便于对照 */
    NSString *newTip;
    if (n >= 2) {
        newTip = [NSString stringWithFormat:
            AFLS(@"CPU %d° · 显卡 %d°", @"CPU %d° · GPU %d°"),
            [AFBridge displayTemp:temps[0]], [AFBridge displayTemp:temps[1]]];
    } else if (n == 1) {
        newTip = [NSString stringWithFormat:
            AFLS(@"CPU %d°", @"CPU %d°"), [AFBridge displayTemp:temps[0]]];
    } else {
        newTip = @"FanControl";
    }
    if (![_statusItem.button.toolTip isEqualToString:newTip]) {
        _statusItem.button.toolTip = newTip;
    }
}

#pragma mark - 性能悬浮窗

- (void)ensurePerfPopover
{
    if (_perfPopover) return;

    NSRect frame = NSMakeRect(0, 0, 360, 448);
    _perfView = [[PerfPopoverView alloc] initWithFrame:frame];
    __weak AppDelegate *weakSelf = self;
    _perfView.onSetPower = ^(int raw) {
        [weakSelf.engine setPowerRaw:raw];
        [weakSelf.bridge pushTelemetry];
        [weakSelf updatePerfData];
    };
    _perfView.onSetBoost = ^(int pct) {
        [weakSelf.engine setFixedBoost:pct];
        [weakSelf.bridge pushTelemetry];
        [weakSelf updatePerfData];
    };
    _perfView.onAction = ^(NSString *act) {
        [weakSelf handlePerfAction:act];
    };

    /* NSPopover 自带系统玻璃材质：macOS 26+ 液态玻璃 / 低版本毛玻璃 */
    NSViewController *vc = [NSViewController new];
    vc.view = _perfView;
    _perfPopover = [NSPopover new];
    _perfPopover.contentViewController = vc;
    _perfPopover.delegate = self;
    _perfPopover.behavior = NSPopoverBehaviorTransient;
    _perfPopover.contentSize = frame.size;

    /* 点击外部自动关闭的兜底监测：transient 依赖 popover 成为 key window，
       为防个别系统版本检测链失效，用全局+本地事件监测双保险。 */
    __weak AppDelegate *wself = self;
    _perfGlobalMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown
        handler:^(NSEvent *e) {   /* 其他 App / 桌面的点击（辅助线程回调，需回主线程） */
            dispatch_async(dispatch_get_main_queue(), ^{
                if (wself.perfPopover.isShown) [wself.perfPopover close];
            });
        }];
    _perfLocalMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown
        handler:^NSEvent *(NSEvent *e) {   /* 本 App 窗口内的点击 */
            [wself localClickForPerfPopover:e];
            return e;
        }];
}

/* 本 App 内点击：悬浮窗内部不关；状态栏按钮交给 toggle；其他窗口（主窗口等）关闭 */
- (void)localClickForPerfPopover:(NSEvent *)e
{
    if (!_perfPopover.isShown) return;
    NSWindow *popWin = _perfView.window;
    if (e.window == popWin) return;
    if (e.window == _statusItem.button.window) return;
    [_perfPopover close];
}

- (void)popoverDidClose:(NSNotification *)notification
{
    if (notification.object == _perfPopover) {
        _perfLastClose = CFAbsoluteTimeGetCurrent();
    }
}

- (void)togglePerformancePopover:(id)sender
{
    [self ensurePerfPopover];
    if (_perfPopover.isShown) {
        [_perfPopover close];
        return;
    }
    NSStatusBarButton *button = _statusItem.button;
    [_perfPopover showRelativeToRect:button.bounds ofView:button preferredEdge:NSRectEdgeMinY];
    /* 异步推数据，避免同步读 EC 阻塞弹出动画；预加载时已注入过一次初始快照 */
    dispatch_async(dispatch_get_main_queue(), ^{ [self updatePerfData]; });
}

/* 悬浮窗快捷操作（由 PerfPopoverView 回调触发） */
- (void)handlePerfAction:(NSString *)act
{
    if ([act isEqualToString:@"showWindow"]) {
        [self showWindow:nil];
    } else if ([act isEqualToString:@"showSettings"]) {
        [self showSettings:nil];
    } else if ([act isEqualToString:@"restoreBios"]) {
        [self restoreBios:nil];
    } else if ([act isEqualToString:@"engine"]) {
        if (_engine.running) [_engine stop]; else [_engine start];
        [_bridge pushTelemetry];
        [self updatePerfData];
    }
}

#pragma mark - 菜单栏

- (void)buildStatusBar
{
    _statusItem = [[NSStatusBar systemStatusBar] statusItemWithLength:NSVariableStatusItemLength];
    _statusItem.button.title = @"◇°";
    _statusItem.button.toolTip = AFLS(@"单击查看性能",
                                      @"Click for performance popover");
    /* 关键：不设置 statusItem.menu —— 一旦设置，macOS 左键优先弹菜单、忽略 button action。
       所有功能已整合进性能悬浮窗，无需菜单。 */
    _statusItem.button.target = self;
    _statusItem.button.action = @selector(statusItemClicked:);
}

/* 状态栏按钮点击：统一弹性能悬浮窗 */
- (void)statusItemClicked:(id)sender
{
    [self togglePerformancePopover:sender];
}

- (void)showWindow:(id)sender
{
    /* 恢复 Dock 图标与激活态，否则 Accessory 模式下窗口无法成为 key window */
    [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
    if (!_window) [self buildWindow];   /* 兜底：异常路径释放后重建 */
    [_window makeKeyAndOrderFront:nil];
    [NSApp activateIgnoringOtherApps:YES];
}
- (void)showSettings:(id)sender
{
    [self showWindow:nil];
    [_webView evaluateJavaScript:
        @"var b=document.querySelector('[data-view=settings]'); if(b){b.click();}"
     completionHandler:nil];
    [_bridge pushTelemetry];
}
- (void)startEngine:(id)sender
{
    if (!_engine.running) [_engine start];
    [_bridge pushTelemetry];
}
- (void)stopEngine:(id)sender
{
    [_engine stop];
    [_bridge pushTelemetry];
}
- (void)restoreBios:(id)sender
{
    [_engine stop];
    [_engine setFixedBoost:0];
    [_bridge pushTelemetry];
}
- (void)quit:(id)sender { [NSApp terminate:nil]; }

- (void)dealloc
{
    [_uiTimer invalidate];
    if (_perfGlobalMonitor) [NSEvent removeMonitor:_perfGlobalMonitor];
    if (_perfLocalMonitor) [NSEvent removeMonitor:_perfLocalMonitor];
}

@end
