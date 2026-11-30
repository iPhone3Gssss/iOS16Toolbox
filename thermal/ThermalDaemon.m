//
//  ThermalDaemon.m
//  iOS16ToolboxThermal —— 只注入温控服务（thermalmonitord）的独立 dylib
//
//  为什么必须有这么一份东西（1.7.0 的结论，别再改回「在桌面里压 thermalLevel」）：
//
//    真机诊断（2026-11-30 17:13，iOS 16.6.1 / iPhone 13 Pro）显示
//    `Thermal = { attached = 1; total = 1 }` —— 桌面进程里针对
//    SBThermalController 的 7 个整数 getter + 3 个布尔 getter 一个都没装上，
//    唯一成功的是 NSProcessInfo -thermalState。也就是说：
//    **「禁止发热降亮度」这一项在桌面侧从来没有真正接管过温控。**
//    原因很简单：降亮度、降频都不是桌面自己算的，而是温控服务算完再通知出去。
//
//  参考实现：be-huge/insulation（开源，Installer 源里那个「去温控」插件）。
//  它做的就是注入 thermalmonitord，然后：
//    ① 把 /System/Library/ThermalMonitor/<机型>.plist 里的背光表在内存里抹平：
//       backlightComponentControl.BacklightBrightness / BacklightPower 这两个数组，
//       每一档都改成第一档的值 —— 「越热越暗」这张表就不存在了；
//       同时把 expectsCPMSSupport 置 0；
//    ② CommonProduct（温控服务里真正执行降温决策的对象）：
//       -initProduct: 之后把设备置成 nominal 的「温度模拟」状态，
//       并把 tryTakeAction / simulateLightThermalPressure / updatePowerzoneTelemetry
//       变成空函数 —— 于是它既不算、也不执行降频/降功率；
//    ③ HidSensors 不再把温度事件交给上层，服务对温度「瞎掉」。
//  以上全部只在内存里发生：不改任何系统文件、不写盘、不联网。
//
//  本插件的取舍：**只保留「不降亮度 + 不降频」**这两件事，
//  所以不做 ② 里额外的功率上限改写，也不加任何 CPU 模式之类的开关。
//
//  安全设计（比参考实现更保守，都是为「宁可功能不生效，也不能把系统搞崩」）：
//    · 这是一个**独立 dylib**，只链接 Foundation。桌面那份会链接 UIKit，
//      把 UIKit 拖进系统守护进程既没必要，也会平白增加崩溃面；
//    · 开关关着时：构造函数直接 return，一个 hook 都不装（等同于没装插件）；
//    · 每个方法都要「存在 + 参数个数对」才接管，装不上就跳过，不猜；
//    · 同一个「类 + 方法」只装一次（和 1.6.3 的教训一致：重复装会把我们自己的
//      实现当成原始实现，一关开关就无限递归）；
//    · 全程 @try，任何异常都咽掉；不写日志、不写状态文件 ——
//      root 进程往 /var/mobile 写文件会把属主改成 root，反而弄坏别的进程的日志；
//    · 装了几项用 Darwin 通知报给桌面，由桌面记进 status.plist，诊断页才看得到。
//

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>
#include <stdlib.h>
#include <unistd.h>

#define TD_PREF_DOMAIN   @"com.zengyong.ios16toolbox"
#define TD_PREF_KEY      @"AntiThermalDim"
#define TD_PREF_FILE     @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"
// 桌面侧按 0~20 逐个注册，尾部数字就是装上的项数。
#define TD_NOTIFY_PREFIX @"com.zengyong.ios16toolbox/thermal/"

// ---------------------------------------------------------------------------
// 开关
// ---------------------------------------------------------------------------

// 本进程是 root，CFPreferencesCopyAppValue 会读成 root 自己的域（永远空的）。
// 必须先按 mobile 用户名去读，读不到再直接读 plist 文件。
static BOOL TDPrefOn(void) {
    @try {
        CFPropertyListRef raw = CFPreferencesCopyValue((__bridge CFStringRef)TD_PREF_KEY,
                                                       (__bridge CFStringRef)TD_PREF_DOMAIN,
                                                       CFSTR("mobile"),
                                                       kCFPreferencesAnyHost);
        if (raw) {
            id value = (__bridge_transfer id)raw;
            if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
        }
    } @catch (__unused NSException *e) {}

    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:TD_PREF_FILE];
        if ([prefs isKindOfClass:[NSDictionary class]]) {
            id value = prefs[TD_PREF_KEY];
            if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
        }
    } @catch (__unused NSException *e) {}

    return NO;
}

// ---------------------------------------------------------------------------
// 安全安装器（本文件专用，不依赖主 dylib，避免把 UIKit 拖进来）
// ---------------------------------------------------------------------------

static NSMutableSet *gTDHooked = nil;

static BOOL TDReplace(Class cls, const char *selName, BOOL asClassMethod,
                      unsigned int expectedArgs, char expectedReturn,
                      IMP replacement, IMP *originalOut) {
    if (!cls || !selName || !replacement) return NO;

    static dispatch_once_t once;
    dispatch_once(&once, ^{ gTDHooked = [NSMutableSet set]; });

    NSString *token = [NSString stringWithFormat:@"%p/%s/%d", (void *)cls, selName, asClassMethod ? 1 : 0];
    @synchronized (gTDHooked) {
        if ([gTDHooked containsObject:token]) return NO;
    }

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return NO;

    Method method = class_getInstanceMethod(target, sel);
    if (!method) return NO;
    if (method_getNumberOfArguments(method) != expectedArgs) return NO;

    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] == '\0') return NO;
    // 返回类型也要对得上：参数个数对了但返回值类型不同，调用方读到的就是垃圾值。
    if (expectedReturn && types[0] != expectedReturn) return NO;

    IMP original = class_getMethodImplementation(target, sel);
    if (!original) return NO;

    class_replaceMethod(target, sel, replacement, types);
    if (originalOut) *originalOut = original;

    @synchronized (gTDHooked) { [gTDHooked addObject:token]; }
    return YES;
}

// ---------------------------------------------------------------------------
// ① 温度配置表：把背光表抹平
// ---------------------------------------------------------------------------

// 数组每一档都改成第一档。原表是「温度等级越高 → 亮度上限越低」，
// 抹平之后不管多热都按最亮那一档走。
static void TDFlattenArray(NSMutableDictionary *owner, NSString *key) {
    id array = owner[key];
    if (![array isKindOfClass:[NSArray class]] || [array count] < 2) return;
    id first = [array firstObject];
    if (!first) return;
    NSMutableArray *flat = [NSMutableArray arrayWithCapacity:[array count]];
    for (NSUInteger i = 0; i < [array count]; i++) [flat addObject:first];
    owner[key] = flat;
}

static NSDictionary *TDPatchConfig(NSDictionary *config) {
    NSMutableDictionary *dict = [config mutableCopy];
    if (!dict) return config;

    id backlight = dict[@"backlightComponentControl"];
    if ([backlight isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *section = [backlight mutableCopy];
        TDFlattenArray(section, @"BacklightBrightness");
        TDFlattenArray(section, @"BacklightPower");
        // 温控服务不再向 CPMS 请求背光侧的支持，少一条降亮度路径。
        section[@"expectsCPMSSupport"] = @NO;
        dict[@"backlightComponentControl"] = section;
    }
    return dict;
}

static id (*gTDOrigDictFile)(id, SEL, id);
static id TDDictFile(id self, SEL _cmd, NSString *path) {
    id result = gTDOrigDictFile ? gTDOrigDictFile(self, _cmd, path) : nil;
    @try {
        if (!result || ![result isKindOfClass:[NSDictionary class]]) return result;
        if (![path isKindOfClass:[NSString class]]) return result;
        if ([path rangeOfString:@"/System/Library/ThermalMonitor/"].location == NSNotFound) return result;
        return TDPatchConfig(result);
    } @catch (__unused NSException *e) {}
    return result;
}

// ---------------------------------------------------------------------------
// ② 温控决策：不执行任何降温动作
// ---------------------------------------------------------------------------

static id (*gTDOrigInitProduct)(id, SEL, id);
static id TDInitProduct(id self, SEL _cmd, id argument) {
    id result = gTDOrigInitProduct ? gTDOrigInitProduct(self, _cmd, argument) : nil;
    @try {
        // 让温控服务认为设备处于 nominal（正常温度），后续就不会升级到
        // 「轻/中/重」三档里的任何一档。这一步是参考实现的核心。
        SEL simulate = sel_registerName("putDeviceInThermalSimulationMode:");
        if (self && [self respondsToSelector:simulate]) {
            ((void (*)(id, SEL, id))objc_msgSend)(self, simulate, @"nominal");
        }
    } @catch (__unused NSException *e) {}
    return result;
}

static void TDNoop(id self, SEL _cmd) {}

static void TDNoop2(id self, SEL _cmd, id a, id b) {}

// ---------------------------------------------------------------------------
// 安装
// ---------------------------------------------------------------------------

static NSInteger TDInstall(void) {
    // 用位掩码报「具体接管了哪几项」，不只是个数：
    // 只有 NSDictionary 那一条装上、CommonProduct 全没装时，个数是 1，
    // 看上去像「成功了」，实际上降频根本没关。诊断页必须能分清这种情况。
    NSInteger mask = 0;

    // ① 读取温度配置表时改写（内存里，磁盘上的文件一个字节都不动）
    Class dict = objc_getClass("NSDictionary");
    if (TDReplace(dict, "dictionaryWithContentsOfFile:", YES, 3, '@',
                  (IMP)TDDictFile, (IMP *)&gTDOrigDictFile)) {
        mask |= (1 << 0);          // 位 0：背光表
    }

    // ② 温控决策
    Class product = objc_getClass("CommonProduct");
    if (product) {
        if (TDReplace(product, "initProduct:", NO, 3, '@',
                      (IMP)TDInitProduct, (IMP *)&gTDOrigInitProduct)) {
            mask |= (1 << 1);      // 位 1：模拟正常温度
        }
        if (TDReplace(product, "tryTakeAction", NO, 2, 'v', (IMP)TDNoop, NULL)) {
            mask |= (1 << 2);      // 位 2：不执行降温动作
        }
        if (TDReplace(product, "simulateLightThermalPressure", NO, 2, 'v', (IMP)TDNoop, NULL)) {
            mask |= (1 << 3);
        }
        if (TDReplace(product, "updatePowerzoneTelemetry", NO, 2, 'v', (IMP)TDNoop, NULL)) {
            mask |= (1 << 4);
        }
    }

    // ③ 温度事件不再交给上层
    Class sensors = objc_getClass("HidSensors");
    if (sensors) {
        if (TDReplace(sensors, "handleTemperatureEvent:service:", NO, 4, 'v',
                      (IMP)TDNoop2, NULL)) {
            mask |= (1 << 5);      // 位 5：温度事件
        }
    }

    return mask;
}

static void TDReport(NSInteger mask) {
    @try {
        NSString *name = [NSString stringWithFormat:@"%@%ld", TD_NOTIFY_PREFIX, (long)mask];
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)name, NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

__attribute__((constructor))
static void TDInitialize(void) {
    @autoreleasepool {
        // 过滤器已经限定只注入温控服务，这里再挡一道：别的进程一律不碰。
        // 用 strstr 而不是严格相等：个别启动方式下 getprogname() 会带路径。
        const char *process = getprogname();
        if (!process || !strstr(process, "thermalmonitord")) return;

        // 开关关着：什么都不装，行为与没装插件完全一致。
        if (!TDPrefOn()) return;

        @try {
            NSInteger mask = TDInstall();
            TDReport(mask);        // mask = 0 也要报：诊断页要能看出「一项都没装上」
        } @catch (__unused NSException *e) {}
    }
}
