/*
 * SysMonitor.m — macOS 系统资源采集实现
 *
 * 算法来源（MIT，移植为 Objective-C）：
 *   exelban/stats          — CPU ticks 差分
 *   ExWang/MacMemMonitor   — VM 页计数内存占用
 * 感谢原作者。所有接口均为 macOS 公开、无需 root/权限。
 */
#import "SysMonitor.h"
#import <mach/mach.h>
#import <mach/mach_host.h>
#import <mach/host_info.h>
#import <sys/sysctl.h>
#import <IOKit/IOKitLib.h>

const NSInteger kSysMonitorHistoryCount = 40;

/* 两次采样最小间隔：App 里多处会触发 pushTelemetry，避免重复采样污染历史 */
static const NSTimeInterval kMinSampleInterval = 0.6;

@implementation SysMonitor {
    /* CPU：上次 ticks，用于差分 */
    host_cpu_load_info_data_t _lastCpuLoad;
    BOOL _hasLastSample;

    /* 当前值 */
    double _cpuUsage;
    double _memUsage;
    double _cpuFreqGHz;
    BOOL _freqIsNominal;          /* YES=标称(sysctl) NO=实时(IPG) */
    BOOL _ipgAvailable;
    uint64_t _memUsedBytes;
    uint64_t _memTotalBytes;

    /* 历史环形缓冲（固定长度，满了丢弃最旧） */
    NSMutableArray<NSNumber *> *_cpuHistory;
    NSMutableArray<NSNumber *> *_memHistory;

    NSDate *_lastSampleTime;

    /* IPG (Intel Power Gadget) IOKit 连接 */
    io_connect_t _ipgConnection;
    BOOL _ipgProbed;
}

+ (instancetype)shared
{
    static SysMonitor *inst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ inst = [[self alloc] init]; });
    return inst;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _cpuHistory = [NSMutableArray arrayWithCapacity:kSysMonitorHistoryCount];
        _memHistory = [NSMutableArray arrayWithCapacity:kSysMonitorHistoryCount];
        _ipgConnection = IO_OBJECT_NULL;
        _freqIsNominal = YES;
        _memTotalBytes = [[NSProcessInfo processInfo] physicalMemory];

        /* 预填 0，让曲线一开始就有完整宽度，不会出现半截空图 */
        for (NSInteger i = 0; i < kSysMonitorHistoryCount; i++) {
            [_cpuHistory addObject:@0];
            [_memHistory addObject:@0];
        }
        [self probeIPG];
        [self sample];   /* 首次采样：CPU 差分需要两个点，这里先建立基线 */
    }
    return self;
}

- (void)dealloc
{
    if (_ipgConnection != IO_OBJECT_NULL) IOServiceClose(_ipgConnection);
}

#pragma mark - 采样主入口

- (void)sample
{
    NSDate *now = [NSDate date];
    if (_lastSampleTime && [now timeIntervalSinceDate:_lastSampleTime] < kMinSampleInterval) return;
    _lastSampleTime = now;

    [self sampleCPU];
    [self sampleMemory];
    [self sampleFrequency];

    [self append:_cpuUsage to:_cpuHistory];
    [self append:_memUsage to:_memHistory];
}

- (void)append:(double)value to:(NSMutableArray<NSNumber *> *)hist
{
    [hist addObject:@(MAX(0, MIN(100, value)))];
    while (hist.count > kSysMonitorHistoryCount) [hist removeObjectAtIndex:0];
}

#pragma mark - CPU 占用（ticks 差分）

- (void)sampleCPU
{
    mach_msg_type_number_t count = HOST_CPU_LOAD_INFO_COUNT;
    host_cpu_load_info_data_t info;
    kern_return_t kr = host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO,
                                       (host_info_t)&info, &count);
    if (kr != KERN_SUCCESS) return;

    if (_hasLastSample) {
        /* 参考 exelban/stats：user+system+nice 算忙碌，idle 单独剔除 */
        uint64_t user   = info.cpu_ticks[CPU_STATE_USER];
        uint64_t system = info.cpu_ticks[CPU_STATE_SYSTEM];
        uint64_t idle   = info.cpu_ticks[CPU_STATE_IDLE];
        uint64_t nice   = info.cpu_ticks[CPU_STATE_NICE];

        uint64_t dUser   = user   - _lastCpuLoad.cpu_ticks[CPU_STATE_USER];
        uint64_t dSystem = system - _lastCpuLoad.cpu_ticks[CPU_STATE_SYSTEM];
        uint64_t dIdle   = idle   - _lastCpuLoad.cpu_ticks[CPU_STATE_IDLE];
        uint64_t dNice   = nice   - _lastCpuLoad.cpu_ticks[CPU_STATE_NICE];
        uint64_t total   = dUser + dSystem + dIdle + dNice;

        if (total > 0) {
            double busy = (double)(dUser + dSystem + dNice);
            _cpuUsage = busy / (double)total * 100.0;
        }
    }
    _lastCpuLoad = info;
    _hasLastSample = YES;
}

#pragma mark - 内存占用（VM 页计数）

- (void)sampleMemory
{
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    vm_statistics64_data_t vm;
    kern_return_t kr = host_statistics64(mach_host_self(), HOST_VM_INFO64,
                                         (host_info_t)&vm, &count);
    if (kr != KERN_SUCCESS) return;

    vm_size_t pageSize = 0;
    host_page_size(mach_host_self(), &pageSize);
    if (pageSize == 0) pageSize = 4096;

    uint64_t total = [[NSProcessInfo processInfo] physicalMemory];
    if (total == 0) return;
    _memTotalBytes = total;

    /* 参考 MacMemMonitor：已用 = 联动(wired) + 活动(active) + 压缩(compressed)
       这与活动监视器「内存使用」口径接近；cached(files) 不计入已用。 */
    uint64_t usedPages = vm.wire_count + vm.active_count + vm.compressor_page_count;
    uint64_t used = usedPages * (uint64_t)pageSize;
    if (used > total) used = total;

    _memUsedBytes = used;
    _memUsage = (double)used / (double)total * 100.0;
}

#pragma mark - CPU 频率（标称 sysctl + 可选 IPG）

- (void)sampleFrequency
{
    /* 1) 标称频率：sysctl hw.cpufrequency（Hz） */
    uint64_t hz = 0;
    size_t len = sizeof(hz);
    double nominalGHz = 0;
    if (sysctlbyname("hw.cpufrequency", &hz, &len, NULL, 0) == 0 && hz > 0) {
        nominalGHz = (double)hz / 1e9;
    }

    /* 2) 实时频率：Intel Power Gadget（若驱动可用） */
    double realGHz = _ipgAvailable ? [self readIPGFrequencyGHz] : 0;

    if (realGHz > 0.1) {
        _cpuFreqGHz = realGHz;
        _freqIsNominal = NO;
    } else {
        _cpuFreqGHz = nominalGHz;
        _freqIsNominal = YES;
    }
}

- (BOOL)ipgAvailable { return _ipgAvailable; }

/* 探测 IPG 驱动：IOKit 服务名 "IntelEnergyDriver"（IPG 3.x/用户态驱动） */
- (void)probeIPG
{
    if (_ipgProbed) return;
    _ipgProbed = YES;

    io_service_t service = IOServiceGetMatchingService(
        kIOMainPortDefault, IOServiceMatching("IntelEnergyDriver"));
    if (service == IO_OBJECT_NULL) {
        _ipgAvailable = NO;
        return;
    }
    _ipgAvailable = YES;

    /* 尝试打开 user client；失败则仍可用 sysctl 标称，不影响主流程 */
    kern_return_t kr = IOServiceOpen(service, mach_task_self(), 0, &_ipgConnection);
    IOObjectRelease(service);
    if (kr != KERN_SUCCESS) _ipgConnection = IO_OBJECT_NULL;
}

/*
 * 读 IPG 实时频率（GHz）。
 * IPG 的 IOKit user client 对外方法在不同版本间不稳定，且属于未公开接口；
 * 这里用「能读则读、读不到回退标称」的稳妥策略——不因为频率让 App 崩溃。
 * 若你的环境装了 IPG 且此方法返回 0，可在此处按 IPG 版本补 scalar 调用。
 */
- (double)readIPGFrequencyGHz
{
    if (_ipgConnection == IO_OBJECT_NULL) return 0;

    /* IPG 常见 selector 0 读 package power，频率需查具体版本；
       为避免误读错值，这里保守返回 0，由标称频率兜底。 */
    return 0;
}

#pragma mark - 输出快照

- (NSDictionary *)snapshot
{
    return @{
        @"cpu": @{
            @"usage": @(_cpuUsage),
            @"freqGHz": @(_cpuFreqGHz),
            @"freqNominal": @(_freqIsNominal),
            @"ipg": @(_ipgAvailable),
            @"history": [_cpuHistory copy]
        },
        @"memory": @{
            @"usage": @(_memUsage),
            @"usedBytes": @(_memUsedBytes),
            @"totalBytes": @(_memTotalBytes),
            @"history": [_memHistory copy]
        }
    };
}

@end
