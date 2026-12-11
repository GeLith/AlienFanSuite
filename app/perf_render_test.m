/*
 * perf_render_test.m — 离屏渲染 PerfPopoverView 并导出 PNG
 * 用途：无需 GUI 交互即可验证悬浮窗布局/文字/深浅色。
 * 编译：clang -fobjc-arc -o perf_render_test perf_render_test.m PerfPopoverView.m \
 *          -framework AppKit -framework Foundation
 * 运行：./perf_render_test  →  /tmp/perf-light.png  /tmp/perf-dark.png
 */
#import <AppKit/AppKit.h>
#import "PerfPopoverView.h"

static NSDictionary *makeSys(double cpu, double mem, double ghz, BOOL nominal,
                             double memUsedGB, double memTotalGB,
                             NSArray *cpuHist, NSArray *memHist)
{
    return @{
        @"cpu": @{ @"usage": @(cpu), @"freqGHz": @(ghz),
                   @"freqNominal": @(nominal), @"history": cpuHist },
        @"memory": @{ @"usage": @(mem),
                      @"usedBytes": @((uint64_t)(memUsedGB * 1073741824.0)),
                      @"totalBytes": @((uint64_t)(memTotalGB * 1073741824.0)),
                      @"history": memHist }
    };
}

static NSDictionary *makeFanState(int power, int boost, BOOL running, NSString *mode,
                                  double r1, double r2, NSArray *h1, NSArray *h2)
{
    return @{
        @"power": @(power), @"boost": @(boost), @"running": @(running),
        @"modeName": mode,
        @"fans": @[ @{ @"rpm": @(3486), @"maxRpm": @(4800), @"boost": @72, @"percent": @72,
                       @"history": h1 },
                     @{ @"rpm": @(3486), @"maxRpm": @(4800), @"boost": @71, @"percent": @71,
                        @"history": h2 } ],
    };
}

static void render(PerfPopoverView *v, NSString *outPath, NSColor *bg)
{
    /* 模拟玻璃底色，验证真实对比度 */
    if (bg) {
        v.wantsLayer = YES;
        v.layer.backgroundColor = bg.CGColor;
        v.layer.cornerRadius = 14;
        v.layer.masksToBounds = YES;
    }
    /* 走 view 完整 display 管线：isFlipped/文字正立由系统处理，1x 渲染 */
    [v displayRectIgnoringOpacity:v.bounds];
    NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
    [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
    NSData *png = [rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
    [png writeToFile:outPath atomically:YES];
    NSLog(@"已导出 %@ (%@)", outPath,
          png ? [NSString stringWithFormat:@"%lu bytes", (unsigned long)png.length] : @"失败");
}

int main(int argc, const char *argv[])
{
    @autoreleasepool {
        [NSApplication sharedApplication];

        /* 40 点模拟历史 */
        NSMutableArray *cpuH = [NSMutableArray array], *memH = [NSMutableArray array];
        NSMutableArray *f1H = [NSMutableArray array], *f2H = [NSMutableArray array];
        for (int i = 0; i < 40; i++) {
            [cpuH addObject:@(30 + 25 * fabs(sin(i / 5.0)) + rand() % 5)];
            [memH addObject:@(46 + 2 * sin(i / 9.0))];
            [f1H addObject:@(70 + 4 * sin(i / 6.0))];
            [f2H addObject:@(71 + 3 * sin(i / 7.0))];
        }
        NSDictionary *sys = makeSys(12.4, 47.8, 2.68, YES, 15.3, 16.0, cpuH, memH);
        NSDictionary *st  = makeFanState(0xA3, 72, YES, @"安静", 72.6, 71.5, f1H, f2H);

        /* 浅色 */
        PerfPopoverView *light = [[PerfPopoverView alloc] initWithFrame:NSMakeRect(0, 0, 360, 448)];
        light.zh = YES;
        light.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
        [light updateWithSys:sys fanState:st];
        render(light, @"/tmp/perf-light.png",
               [NSColor colorWithWhite:0.92 alpha:1.0]);   /* 模拟浅色玻璃底 */

        /* 深色 */
        PerfPopoverView *dark = [[PerfPopoverView alloc] initWithFrame:NSMakeRect(0, 0, 360, 448)];
        dark.zh = YES;
        dark.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        [dark updateWithSys:sys fanState:st];
        render(dark, @"/tmp/perf-dark.png",
               [NSColor colorWithWhite:0.15 alpha:1.0]);   /* 模拟深色玻璃底 */

        /* 英文 + 长数值压力测试（如 99% / 大内存） */
        PerfPopoverView *en = [[PerfPopoverView alloc] initWithFrame:NSMakeRect(0, 0, 360, 448)];
        en.zh = NO;
        en.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
        NSDictionary *sys2 = makeSys(99.4, 98.2, 2.68, YES, 15.9, 16.0, cpuH, memH);
        [en updateWithSys:sys2 fanState:st];
        render(en, @"/tmp/perf-en.png",
               [NSColor colorWithWhite:0.15 alpha:1.0]);
    }
    return 0;
}
