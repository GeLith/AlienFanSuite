/*
 * SysMonitor — macOS 系统资源采集（CPU / 内存 / 频率）
 *
 * 采集算法移植自两个 MIT 开源项目，改成 Objective-C 以融入 FanControl 架构：
 *   - exelban/stats         CPU 占用：host_statistics(HOST_CPU_LOAD_INFO) ticks 差分
 *   - ExWang/MacMemMonitor  内存占用：host_statistics64(HOST_VM_INFO64) 页计数
 * 全部使用无需特权的公开系统接口，不申请权限、不依赖 kext。
 *
 * 频率：优先读 sysctl hw.cpufrequency（标称值，黑苹果上 min/max 相同即标称）；
 *       若检测到 Intel Power Gadget 驱动则读实时频率（见 .m 的 IPG 部分）。
 */
#import <Foundation/Foundation.h>

@interface SysMonitor : NSObject

/* 采样历史点数（用于首页曲线图） */
extern const NSInteger kSysMonitorHistoryCount;

+ (instancetype)shared;

/* 采样一次并追加历史。调用方用 1s 定时器驱动；内部有最小间隔保护，避免重复采样 */
- (void)sample;

/* 生成推送给 Web UI 的字典（cpu/memory 当前值 + 历史数组） */
- (NSDictionary *)snapshot;

/* 当前是否有 Intel Power Gadget 驱动（决定频率是实时还是标称） */
- (BOOL)ipgAvailable;

@end
