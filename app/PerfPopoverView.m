/*
 * PerfPopoverView.m — 纯 AppKit 绘制的性能悬浮窗内容
 * 结构：header + 2×2 指标卡（CPU/内存/风扇1/风扇2）+ 模式与档位 chips + 快捷操作
 * 视觉：卡片半透明底 + 顶缘高光 + 亮边，叠在 NSPopover 系统玻璃材质上（26+ 液态玻璃）。
 */
#import "PerfPopoverView.h"

#define PPD_W      360.0
#define PPD_PAD    14.0
#define PPD_GAP    10.0
#define PPD_H      448.0

/* 固定布局（flipped：y 从顶部向下） */
static NSRect PPDHeaderRect(void)      { return NSMakeRect(PPD_PAD, 8,  PPD_W - 2*PPD_PAD, 20); }
static NSRect PPDRow1Rect(void)        { return NSMakeRect(PPD_PAD, 34, PPD_W - 2*PPD_PAD, 100); }
static NSRect PPDRow2Rect(void)        { return NSMakeRect(PPD_PAD, 144,PPD_W - 2*PPD_PAD, 100); }
static NSRect PPDControlsRect(void)    { return NSMakeRect(PPD_PAD, 254,PPD_W - 2*PPD_PAD, 118); }
static NSRect PPDActionsRect(void)     { return NSMakeRect(PPD_PAD, 382,PPD_W - 2*PPD_PAD, 54); }

@implementation PerfPopoverView {
    /* 指标数据 */
    double _cpuUsage, _memUsage, _cpuFreq;
    BOOL _freqNominal;
    uint64_t _memUsedBytes, _memTotalBytes;
    int _fanRpm[2], _fanMax[2];
    double _fanRatio[2];
    int _powerRaw, _boost;
    BOOL _running;
    NSString *_modeName;
    NSString *_clockText;

    /* 历史（40 点，view 自维护） */
    NSMutableArray<NSNumber *> *_cpuHist, *_memHist, *_fanHist[2];

    /* 点击区域（drawRect 时登记） */
    NSMutableArray<NSDictionary *> *_hits;
}

- (instancetype)initWithFrame:(NSRect)frame
{
    if (frame.size.width < 1) frame = NSMakeRect(0, 0, PPD_W, PPD_H);
    self = [super initWithFrame:frame];
    if (self) {
        _cpuHist = [NSMutableArray array];
        _memHist = [NSMutableArray array];
        _fanHist[0] = [NSMutableArray array];
        _fanHist[1] = [NSMutableArray array];
        _hits = [NSMutableArray array];
        for (int i = 0; i < 40; i++) {
            [_cpuHist addObject:@0]; [_memHist addObject:@0];
            [_fanHist[0] addObject:@0]; [_fanHist[1] addObject:@0];
        }
        _clockText = @"--";
    }
    return self;
}

- (BOOL)isFlipped { return YES; }
- (BOOL)acceptsFirstMouse:(NSEvent *)event { return YES; }
/* 接受 first responder：popover 窗口才能成为 key，transient（点击外部关闭）才生效 */
- (BOOL)acceptsFirstResponder { return YES; }

#pragma mark - 数据接入

- (void)append:(double)v to:(NSMutableArray *)h cap:(NSUInteger)cap
{
    [h addObject:@(MAX(0.0, MIN(100.0, v)))];
    while (h.count > cap) [h removeObjectAtIndex:0];
}

- (void)updateWithSys:(NSDictionary *)sys fanState:(NSDictionary *)fanState
{
    NSDictionary *cpu = sys[@"cpu"] ?: @{};
    NSDictionary *mem = sys[@"memory"] ?: @{};
    _cpuUsage = [cpu[@"usage"] doubleValue];
    _memUsage = [mem[@"usage"] doubleValue];
    _cpuFreq  = [cpu[@"freqGHz"] doubleValue];
    _freqNominal = [cpu[@"freqNominal"] boolValue];
    _memUsedBytes  = [mem[@"usedBytes"] unsignedLongLongValue];
    _memTotalBytes = [mem[@"totalBytes"] unsignedLongLongValue];

    [self append:_cpuUsage to:_cpuHist cap:40];
    [self append:_memUsage to:_memHist cap:40];

    NSArray *fans = fanState[@"fans"] ?: @[];
    for (int i = 0; i < 2; i++) {
        NSDictionary *f = (i < fans.count) ? fans[i] : @{};
        _fanRpm[i]  = [f[@"rpm"] intValue];
        _fanMax[i]  = [f[@"maxRpm"] intValue];
        double ratio = (_fanMax[i] > 0 && _fanRpm[i] > 0)
                     ? (double)_fanRpm[i] / _fanMax[i] * 100.0
                     : (double)[f[@"boost"] intValue];
        _fanRatio[i] = MAX(0, MIN(100, ratio));
        [self append:_fanRatio[i] to:_fanHist[i] cap:40];
    }

    _powerRaw = [fanState[@"power"] intValue];
    _boost    = [fanState[@"boost"] intValue];
    _running  = [fanState[@"running"] boolValue];
    _modeName = fanState[@"modeName"] ?: @"--";

    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    [fmt setDateFormat:@"HH:mm:ss"];
    _clockText = [fmt stringFromDate:[NSDate date]];

    [self setNeedsDisplay:YES];
}

#pragma mark - 外观与颜色

- (BOOL)isDark
{
    return [[[self effectiveAppearance] name] containsString:@"Dark"];
}

/* 语义色：CPU 蓝 / 内存 青 / 风扇 性能红（与主界面一致） */
- (NSColor *)cpuColor   { return [NSColor colorWithSRGBRed:0.04 green:0.48 blue:1.0 alpha:1]; }
- (NSColor *)memColor   { return [NSColor colorWithSRGBRed:0.19 green:0.69 blue:0.66 alpha:1]; }
- (NSColor *)perfColor  { return [NSColor colorWithSRGBRed:0.88 green:0.11 blue:0.14 alpha:1]; }
- (NSColor *)accentColor{ return [NSColor colorWithSRGBRed:0.04 green:0.48 blue:1.0 alpha:1]; }

- (NSColor *)primaryText  { return self.isDark ? [NSColor colorWithWhite:1 alpha:.95]
                                               : [NSColor colorWithWhite:0 alpha:.85]; }
- (NSColor *)secondaryText{ return self.isDark ? [NSColor colorWithWhite:1 alpha:.55]
                                               : [NSColor colorWithWhite:0 alpha:.50]; }
- (NSColor *)tertiaryText { return self.isDark ? [NSColor colorWithWhite:1 alpha:.38]
                                               : [NSColor colorWithWhite:0 alpha:.38]; }
- (NSColor *)cardFill     { return self.isDark ? [NSColor colorWithWhite:1 alpha:.10]
                                               : [NSColor colorWithWhite:1 alpha:.42]; }
- (NSColor *)cardEdge     { return self.isDark ? [NSColor colorWithWhite:1 alpha:.14]
                                               : [NSColor colorWithWhite:1 alpha:.55]; }
- (NSColor *)chipFill     { return self.isDark ? [NSColor colorWithWhite:1 alpha:.14]
                                               : [NSColor colorWithWhite:0 alpha:.075]; }
- (NSColor *)trackColor   { return self.isDark ? [NSColor colorWithWhite:1 alpha:.18]
                                               : [NSColor colorWithWhite:0 alpha:.12]; }

#pragma mark - 字体

- (NSDictionary *)attrs:(CGFloat)size weight:(NSFontWeight)w color:(NSColor *)c mono:(BOOL)mono
{
    NSFont *font = mono ? [NSFont monospacedDigitSystemFontOfSize:size weight:w]
                        : [NSFont systemFontOfSize:size weight:w];
    return @{ NSFontAttributeName: font, NSForegroundColorAttributeName: c };
}

/* 文本放不下时缩小字号，保证不溢出 */
- (void)drawFittedText:(NSString *)text inRect:(NSRect)r
                baseline:(CGFloat)size weight:(NSFontWeight)w color:(NSColor *)c mono:(BOOL)mono
{
    CGFloat s = size;
    while (s > 7.5) {
        NSDictionary *a = [self attrs:s weight:w color:c mono:mono];
        NSSize need = [text sizeWithAttributes:a];
        if (need.width <= r.size.width) {
            [text drawAtPoint:NSMakePoint(r.origin.x, r.origin.y + (r.size.height - need.height)/2)
               withAttributes:a];
            return;
        }
        s -= 0.5;
    }
    NSDictionary *a = [self attrs:7.5 weight:w color:c mono:mono];
    [text drawAtPoint:r.origin withAttributes:a];
}

#pragma mark - 基础绘制

static void PPDRoundPath(NSBezierPath *path, NSRect r, CGFloat radius)
{
    NSBezierPath *p = [NSBezierPath bezierPathWithRoundedRect:r xRadius:radius yRadius:radius];
    [path appendBezierPath:p];
}

- (void)drawCard:(NSRect)r
{
    NSBezierPath *bg = [NSBezierPath bezierPath];
    PPDRoundPath(bg, r, 12);
    [self.cardFill setFill]; [bg fill];

    /* 顶缘高光：白 0.55 → 0 的 1px 渐变，玻璃质感的关键 */
    NSRect topLine = NSMakeRect(r.origin.x + 8, r.origin.y, r.size.width - 16, 1);
    NSGradient *g = [[NSGradient alloc] initWithStartingColor:[NSColor colorWithWhite:1 alpha:.55]
                                                  endingColor:[NSColor colorWithWhite:1 alpha:0]];
    [g drawInRect:topLine angle:0];

    NSBezierPath *edge = [NSBezierPath bezierPath];
    PPDRoundPath(edge, NSInsetRect(r, 0.5, 0.5), 12);
    [self.cardEdge setStroke]; edge.lineWidth = 1; [edge stroke];
}

/* 270° 环（开口朝下）：屏幕角参数化点集（flipped 坐标 y+ 向下，
   ψ=135° 左下 → 270° 顶部 → 405° 右下），避开 arc 方向坑 */
- (void)drawRingCenter:(NSPoint)c radius:(CGFloat)rad pct:(double)p color:(NSColor *)col
{
    NSBezierPath *track = [NSBezierPath bezierPath];
    for (int i = 0; i <= 90; i++) {
        CGFloat psi = (135.0 + 270.0 * i / 90.0) * M_PI / 180.0;
        NSPoint pt = NSMakePoint(c.x + rad * cos(psi), c.y + rad * sin(psi));
        if (i == 0) [track moveToPoint:pt]; else [track lineToPoint:pt];
    }
    track.lineWidth = 7; track.lineCapStyle = NSLineCapStyleRound;
    [self.trackColor setStroke]; [track stroke];

    if (p > 0.5) {
        NSBezierPath *val = [NSBezierPath bezierPath];
        int steps = (int)MAX(12, 90.0 * p / 100.0);
        for (int i = 0; i <= steps; i++) {
            CGFloat psi = (135.0 + 270.0 * (p * i / steps) / 100.0) * M_PI / 180.0;
            NSPoint pt = NSMakePoint(c.x + rad * cos(psi), c.y + rad * sin(psi));
            if (i == 0) [val moveToPoint:pt]; else [val lineToPoint:pt];
        }
        val.lineWidth = 7; val.lineCapStyle = NSLineCapStyleRound;
        [col setStroke]; [val stroke];
    }
}

/* 迷你曲线：折线 + 底部渐隐填充 */
- (void)drawSpark:(NSArray<NSNumber *> *)hist inRect:(NSRect)r color:(NSColor *)col
{
    NSUInteger n = hist.count;
    if (n < 2) return;
    CGFloat w = r.size.width, h = r.size.height - 3;

    NSBezierPath *line = [NSBezierPath bezierPath];
    for (NSUInteger i = 0; i < n; i++) {
        CGFloat x = r.origin.x + (CGFloat)i / (CGFloat)(n - 1) * w;
        CGFloat y = r.origin.y + 2 + h * (1.0 - [hist[i] doubleValue] / 100.0);
        NSPoint pt = NSMakePoint(x, y);
        if (i == 0) [line moveToPoint:pt]; else [line lineToPoint:pt];
    }
    line.lineWidth = 1.6; line.lineJoinStyle = NSRoundLineJoinStyle;
    [col setStroke]; [line stroke];

    NSBezierPath *area = [line copy];
    [area lineToPoint:NSMakePoint(r.origin.x + w, r.origin.y + r.size.height)];
    [area lineToPoint:NSMakePoint(r.origin.x, r.origin.y + r.size.height)];
    [area closePath];
    NSColor *fill = [col colorWithAlphaComponent:0.14];
    [fill setFill]; [area fill];
}

#pragma mark - 布局与命中登记

/* 指标卡：label 行 / 环 / 曲线 / 读数 —— 与主界面卡片同构 */
- (void)drawMetricCard:(NSRect)card
                  title:(NSString *)title badge:(NSString *)badge
                  pct:(double)pct ringColor:(NSColor *)ringCol
                  hist:(NSArray *)hist sparkColor:(NSColor *)sparkCol
                  metaLabel:(NSString *)metaLabel metaValue:(NSString *)metaValue
                  hitKey:(nullable NSString *)hitKey
{
    [self drawCard:card];

    /* label 行：左标题 + 右小注 */
    [title drawAtPoint:NSMakePoint(card.origin.x + 10, card.origin.y + 8)
        withAttributes:[self attrs:11 weight:NSFontWeightSemibold color:self.secondaryText mono:NO]];
    if (badge.length) {
        NSDictionary *ba = [self attrs:9 weight:NSFontWeightMedium color:self.tertiaryText mono:NO];
        NSSize bs = [badge sizeWithAttributes:ba];
        [badge drawAtPoint:NSMakePoint(card.origin.x + card.size.width - 10 - bs.width, card.origin.y + 9)
            withAttributes:ba];
    }

    /* 环 + 中央百分比 */
    NSRect ringRect = NSMakeRect(card.origin.x + 8, card.origin.y + 30, 62, 62);
    NSPoint center = NSMakePoint(NSMidX(ringRect), NSMidY(ringRect));
    [self drawRingCenter:center radius:25 pct:pct color:ringCol];
    NSString *pctText = [NSString stringWithFormat:@"%.0f%%", pct];
    NSDictionary *pa = [self attrs:14 weight:NSFontWeightSemibold color:ringCol mono:YES];
    NSSize ps = [pctText sizeWithAttributes:pa];
    [pctText drawAtPoint:NSMakePoint(center.x - ps.width/2, center.y - ps.height/2) withAttributes:pa];

    /* 右侧：曲线 + 读数 */
    NSRect sparkRect = NSMakeRect(card.origin.x + 78, card.origin.y + 30,
                                  card.size.width - 88, 26);
    [self drawSpark:hist inRect:sparkRect color:sparkCol];

    NSDictionary *mla = [self attrs:9 weight:NSFontWeightRegular color:self.tertiaryText mono:NO];
    [metaLabel drawAtPoint:NSMakePoint(sparkRect.origin.x, card.origin.y + 62) withAttributes:mla];
    [self drawFittedText:metaValue
                  inRect:NSMakeRect(sparkRect.origin.x, card.origin.y + 74, sparkRect.size.width, 14)
                baseline:11 weight:NSFontWeightSemibold color:self.primaryText mono:YES];

    if (hitKey) {
        [_hits addObject:@{ @"rect": [NSValue valueWithRect:card], @"cmd": hitKey }];
    }
}

/* chip 横排：返回下一行 y；登记点击 */
- (CGFloat)drawChips:(NSArray<NSString *> *)titles selected:(NSInteger)sel
                 y:(CGFloat)y x:(CGFloat)x width:(CGFloat)avail
             colors:(NSArray<NSColor *> *)selColors textColor:(NSColor *)textCol
              hitCmd:(NSString *)cmd args:(NSArray *)args
{
    NSUInteger n = titles.count;
    CGFloat gap = 5;
    CGFloat w = (avail - gap * (n - 1)) / n;
    CGFloat h = 26;
    for (NSUInteger i = 0; i < n; i++) {
        NSRect r = NSMakeRect(x + i * (w + gap), y, w, h);
        BOOL on = (sel == (NSInteger)i);
        NSBezierPath *p = [NSBezierPath bezierPath];
        PPDRoundPath(p, r, 7);
        if (on) { [selColors[0] setFill]; }
        else    { [self.chipFill setFill]; }
        [p fill];
        if (on) {
            [selColors[1] setStroke]; p.lineWidth = 1;
            [p stroke];
        }
        NSDictionary *a = [self attrs:10.5
                                 weight:on ? NSFontWeightSemibold : NSFontWeightMedium
                                 color:on ? selColors[2] : textCol mono:NO];
        NSSize ts = [titles[i] sizeWithAttributes:a];
        [titles[i] drawAtPoint:NSMakePoint(NSMidX(r) - ts.width/2, NSMidY(r) - ts.height/2)
                withAttributes:a];
        [_hits addObject:@{ @"rect": [NSValue valueWithRect:r],
                            @"cmd": cmd, @"arg": args ? args[i] : @"" }];
    }
    return y + h;
}

#pragma mark - drawRect

- (void)drawRect:(NSRect)dirtyRect
{
    [_hits removeAllObjects];
    BOOL dark = self.isDark;

    /* ---- header ---- */
    NSRect hd = PPDHeaderRect();
    [(self.zh ? @"性能监控" : @"Performance") drawAtPoint:hd.origin
        withAttributes:[self attrs:13 weight:NSFontWeightSemibold color:self.primaryText mono:NO]];
    /* 运行状态点 + 时间 */
    CGFloat dotR = 3;
    NSPoint dotC = NSMakePoint(hd.origin.x + hd.size.width - 52, hd.origin.y + 9);
    NSBezierPath *dot = [NSBezierPath bezierPathWithOvalInRect:
                         NSMakeRect(dotC.x - dotR, dotC.y - dotR, dotR*2, dotR*2)];
    [_running ? [NSColor colorWithSRGBRed:0.20 green:0.78 blue:0.35 alpha:1]
              : self.tertiaryText setFill];
    [dot fill];
    NSDictionary *ta = [self attrs:10.5 weight:NSFontWeightMedium color:self.secondaryText mono:YES];
    NSSize ts = [_clockText sizeWithAttributes:ta];
    [_clockText drawAtPoint:NSMakePoint(hd.origin.x + hd.size.width - ts.width, hd.origin.y + 3)
             withAttributes:ta];

    /* ---- 行1：CPU / 内存（两张并排） ---- */
    NSRect row1 = PPDRow1Rect();
    NSRect cpuCard = row1;
    cpuCard.size.width = (row1.size.width - PPD_GAP) / 2;
    NSRect memCard = cpuCard;
    memCard.origin.x += cpuCard.size.width + PPD_GAP;

    NSString *freqText = _cpuFreq > 0.05
        ? [NSString stringWithFormat:@"%.2f GHz", _cpuFreq] : @"-- GHz";
    [self drawMetricCard:cpuCard
        title:(self.zh ? @"处理器" : @"Processor") badge:(_freqNominal ? (self.zh ? @"标称" : @"Nominal") : (self.zh ? @"实时" : @"Live"))
        pct:_cpuUsage ringColor:self.cpuColor
        hist:_cpuHist sparkColor:self.cpuColor
        metaLabel:(self.zh ? @"频率" : @"Freq") metaValue:freqText hitKey:nil];

    double usedGB = (double)_memUsedBytes / 1073741824.0;
    double totalGB = (double)_memTotalBytes / 1073741824.0;
    NSString *memText = usedGB > 0.05
        ? [NSString stringWithFormat:@"%.1f / %.0f GB", usedGB, totalGB]
        : @"-- GB";
    [self drawMetricCard:memCard
        title:(self.zh ? @"内存" : @"Memory") badge:(self.zh ? @"物理" : @"Physical")
        pct:_memUsage ringColor:self.memColor
        hist:_memHist sparkColor:self.memColor
        metaLabel:(self.zh ? @"已用" : @"Used") metaValue:memText hitKey:nil];

    /* ---- 行2：风扇 ---- */
    for (int i = 0; i < 2; i++) {
        NSRect card = PPDRow2Rect();
        card.origin.x += i * (card.size.width + PPD_GAP);
        NSString *badge = [NSString stringWithFormat:@"%@ · %@",
                           _running ? (self.zh ? @"曲线" : @"Curve") : (self.zh ? @"固定" : @"Fixed"), _modeName ?: @"--"];
        [self drawMetricCard:card
            title:[NSString stringWithFormat:self.zh ? @"风扇 %d" : @"Fan %d", i + 1] badge:badge
            pct:_fanRatio[i] ringColor:self.perfColor
            hist:_fanHist[i] sparkColor:self.perfColor
            metaLabel:(self.zh ? @"转速" : @"Speed") metaValue:[NSString stringWithFormat:@"%d RPM", _fanRpm[i]]
            hitKey:nil];
    }

    /* ---- 控制卡：散热模式 + 固定档位 ---- */
    NSRect ctl = PPDControlsRect();
    [self drawCard:ctl];
    [(self.zh ? @"散热模式" : @"Thermal Mode") drawAtPoint:NSMakePoint(ctl.origin.x + 10, ctl.origin.y + 8)
        withAttributes:[self attrs:10.5 weight:NSFontWeightSemibold color:self.secondaryText mono:NO]];
    {
        NSDictionary *va = [self attrs:9.5 weight:NSFontWeightMedium color:self.tertiaryText mono:YES];
        NSSize vs = [(_modeName ?: @"--") sizeWithAttributes:va];
        [(_modeName ?: @"--") drawAtPoint:NSMakePoint(ctl.origin.x + ctl.size.width - 10 - vs.width,
                                                      ctl.origin.y + 9) withAttributes:va];
    }

    NSArray *modeTitles = self.zh ? @[@"平衡", @"冷却", @"安静", @"性能", @"G 模式"]
                        : @[@"Balanced", @"Cool", @"Quiet", @"Perf", @"G Mode"];
    NSArray *modeArgs   = @[@0xA0, @0xA2, @0xA3, @0xA4, @0xAB];
    NSInteger modeSel = -1;
    NSArray *modeRaws = @[@0xA0, @0xA2, @0xA3, @0xA4, @0xAB];
    for (NSUInteger i = 0; i < modeRaws.count; i++)
        if ([modeRaws[i] intValue] == _powerRaw) modeSel = (NSInteger)i;
    NSColor *modeOnFill = [self.accentColor colorWithAlphaComponent:0.16];
    NSColor *modeOnEdge = self.accentColor;
    NSColor *modeOnText = dark ? [NSColor colorWithSRGBRed:0.26 green:0.62 blue:1.0 alpha:1]
                               : self.accentColor;
    CGFloat cy = [self drawChips:modeTitles selected:modeSel
                              y:ctl.origin.y + 26 x:ctl.origin.x + 10
                          width:ctl.size.width - 20
                         colors:@[modeOnFill, modeOnEdge, modeOnText]
                       textColor:self.secondaryText
                          hitCmd:@"setPower" args:modeArgs];

    /* 分隔线 */
    NSRect sep = NSMakeRect(ctl.origin.x + 10, cy + 8, ctl.size.width - 20, 1);
    [self.trackColor setFill]; NSRectFill(sep);

    [(self.zh ? @"固定档位" : @"Fixed Level") drawAtPoint:NSMakePoint(ctl.origin.x + 10, sep.origin.y + 8)
        withAttributes:[self attrs:10.5 weight:NSFontWeightSemibold color:self.secondaryText mono:NO]];
    {
        NSString *bv = [NSString stringWithFormat:@"%d%%", _boost];
        NSDictionary *va = [self attrs:9.5 weight:NSFontWeightMedium color:self.tertiaryText mono:YES];
        NSSize vs = [bv sizeWithAttributes:va];
        [bv drawAtPoint:NSMakePoint(ctl.origin.x + ctl.size.width - 10 - vs.width,
                                    sep.origin.y + 9) withAttributes:va];
    }
    NSArray *boostTitles = @[@"30%", @"50%", @"70%", @"85%", @"100%"];
    NSArray *boostArgs   = @[@30, @50, @70, @85, @100];
    NSInteger boostSel = -1;
    NSArray *boostVals = @[@30, @50, @70, @85, @100];
    for (NSUInteger i = 0; i < boostVals.count; i++)
        if ([boostVals[i] intValue] == _boost) boostSel = (NSInteger)i;
    [self drawChips:boostTitles selected:boostSel
                 y:sep.origin.y + 26 x:ctl.origin.x + 10
             width:ctl.size.width - 20
            colors:@[modeOnFill, modeOnEdge, modeOnText]
          textColor:self.secondaryText
             hitCmd:@"setBoost" args:boostArgs];

    /* ---- 快捷操作（一行 4 个）---- */
    NSRect act = PPDActionsRect();
    [self drawCard:act];
    NSArray *actTitles = self.zh
        ? @[@"主窗口", @"设置", _running ? @"停用曲线" : @"启用曲线", @"BIOS 控制"]
        : @[@"Window", @"Settings", _running ? @"Stop Curve" : @"Start Curve", @"BIOS Ctrl"];
    NSArray *actArgs   = @[@"showWindow", @"showSettings", @"engine", @"restoreBios"];
    NSColor *btnOnFill = [self.accentColor colorWithAlphaComponent:0.14];
    CGFloat ay = act.origin.y + 14;
    /* 第一个按钮高亮（主窗口） */
    {
        NSUInteger n = actTitles.count;
        CGFloat gap = 5;
        CGFloat w = (act.size.width - 20 - gap * (n - 1)) / n;
        for (NSUInteger i = 0; i < n; i++) {
            NSRect r = NSMakeRect(act.origin.x + 10 + i * (w + gap), ay, w, 28);
            BOOL on = (i == 0);
            NSBezierPath *p = [NSBezierPath bezierPath];
            PPDRoundPath(p, r, 7);
            [on ? btnOnFill : self.chipFill setFill]; [p fill];
            NSDictionary *a = [self attrs:10.5
                                     weight:on ? NSFontWeightSemibold : NSFontWeightMedium
                                     color:on ? modeOnText : self.secondaryText mono:NO];
            NSSize ts2 = [actTitles[i] sizeWithAttributes:a];
            [actTitles[i] drawAtPoint:NSMakePoint(NSMidX(r) - ts2.width/2, NSMidY(r) - ts2.height/2)
                       withAttributes:a];
            [_hits addObject:@{ @"rect": [NSValue valueWithRect:r],
                                @"cmd": @"action", @"arg": actArgs[i] }];
        }
    }
}

#pragma mark - 交互

- (void)mouseDown:(NSEvent *)event
{
    NSPoint p = [self convertPoint:event.locationInWindow fromView:nil];
    for (NSDictionary *hit in _hits) {
        if (NSPointInRect(p, [hit[@"rect"] rectValue])) {
            NSString *cmd = hit[@"cmd"];
            id arg = hit[@"arg"];
            if ([cmd isEqualToString:@"setPower"]) {
                if (self.onSetPower) self.onSetPower([arg intValue]);
            } else if ([cmd isEqualToString:@"setBoost"]) {
                if (self.onSetBoost) self.onSetBoost([arg intValue]);
            } else if ([cmd isEqualToString:@"action"]) {
                if (self.onAction) self.onAction(arg);
            }
            return;
        }
    }
}

@end
