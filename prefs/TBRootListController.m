//
//  TBRootListController.m
//
//  三次实测的结论（别再改回去）：
//
//  1) 纯 plist 驱动（1.0.5）→ iOS 16 的 PSListController 在 viewDidLoad 里
//     就把 _specifiers 定成从 bundle 读到的**空数组**，之后不再调用 -specifiers。
//     结果：标题和右上角按钮都在，内容区整页空白。
//
//  2) 代码构建 + viewDidLoad 里 setSpecifiers:（1.0.4）→ 能正常渲染。
//     当时唯一的错是 cell 枚举写成 3（PSStaticTextCell），
//     于是 8 行全是「有文字、没有开关」的静态行。
//
//  3) 代码构建失败后又把 @[] 缓存进 _tbSpecifiers（1.0.4）→
//     第二次进入永久空白。
//
//  4) cell 枚举对了、但没有给 set:/get: selector（1.0.6）→
//     PSSwitchCell 会把 UISwitch 设成 enabled = NO：开关画出来了，
//     却是灰色的、点不动，行标题仍然亮白（看着像「页面坏了」）。
//     必须给真实的 setter/getter，控件才是可交互状态。
//
//  所以现在：代码构建 + 正确的 cell 枚举（PSSwitchCell = 6）
//           + viewDidLoad 里 setSpecifiers: 覆盖
//           + 只缓存非空结果，拿不到就返回 nil 交给系统。
//

#import "TBRootListController.h"
#import "TBNetworkController.h"
#import "TBLogController.h"
#import "TBHolidayController.h"

// 只为了拿 TB_VERSION_STRING 和偏好键定义；这里不调用 Toolbox.h 里声明的
// 任何函数（它们在主 dylib 里，prefs bundle 不链接它，调用会链接失败）。
#import "Toolbox.h"

#import <CoreFoundation/CoreFoundation.h>
#import <IOKit/IOKitLib.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include <signal.h>
#include <spawn.h>
#include <string.h>
#include <unistd.h>
#include <sys/types.h>
#include <sys/stat.h>
#include <sys/sysctl.h>

extern char **environ;

#define TB_DOMAIN  @"com.zengyong.ios16toolbox"
#define TB_CHANGED @"com.zengyong.ios16toolbox/changed"

// 偏好键：必须与 Toolbox.h 里的定义逐字一致
#define kDisableAppLibrary  @"DisableAppLibrary"
#define kHideHomeBar        @"HideHomeBar"
#define kTransparentDock    @"TransparentDock"
#define kRealWiFi           @"RealWiFiToggle"
#define kRealBluetooth      @"RealBluetoothToggle"
#define kDisableAutoFill    @"DisableSafariAutoFill"
#define kHideUnknownPart    @"HideUnknownPart"
// 1.0.8 新增
#define kAntiThermal        @"AntiThermalDim"     // 禁止发热降亮度 / 降温控
// 1.9.0 新增：仿 iPad 悬浮 Dock
#define kFloatingDock        @"FloatingDock"
#define kFloatingDockRecents @"FloatingDockRecents"
// 1.9.6 新增：改用系统自带的 iPad 浮动 Dock（实验，与上面那条互斥）
#define kSystemFloatingDock  @"SystemFloatingDock"
// 1.9.14：系统版「回桌面闪一下 / 飞一下」的修法（默认关）
#define kFixDockDeferShow    @"FixDockDeferShow"

// 行标识：didSelect 靠它认行，和界面文案完全解耦（改文案也不会点错行）
// ★ 1.8.0：删掉 TBRowRespring / TBRowRefreshBatt —— 对应的两行已经移除。
//   导航栏的「注销」不走行标识，直接调 tbRespring:，所以不受影响。
#define TBRowNetworkApps @"tb_row_networkapps"
#define TBRowLogs        @"tb_row_logs"
// 1.6.1：「立即检查一次」改成真的联网取数据；另开一页管数据源
#define TBRowHolidayFetch @"tb_row_holidayfetch"
#define TBRowHolidayData  @"tb_row_holidaydata"
#define TBRowDockRecents  @"tb_row_dockrecents"

#pragma mark - 偏好读写（1.2.1 重写）

// ★ 为什么要「直接写 plist 文件」而不是只用 CFPreferences
//
// 只写 CFPreferences 时，桌面的读取会被 cfprefsd 的进程内缓存挡住：
// 设置里明明已经改了，桌面日志里读到的还是旧值。
// 现在两边都以 plist 文件为准：
//   · 写：CFPreferences 写一份（保持和别的插件、系统设置一致），
//         再把同样的值合并进 plist（桌面直读这个文件）；
//   · 读：先读文件，读不到再走 CFPreferences。
static NSString *TBPrefFilePath(void) {
    return [@"/var/mobile/Library/Preferences"
            stringByAppendingPathComponent:[TB_DOMAIN stringByAppendingString:@".plist"]];
}

static id TBReadPrefFileValue(NSString *key) {
    if (key.length == 0) return nil;
    @try {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:TBPrefFilePath()];
        if ([dict isKindOfClass:[NSDictionary class]]) return dict[key];
    } @catch (__unused NSException *e) {}
    return nil;
}

static void TBWritePrefFileValue(NSString *key, id value) {
    if (key.length == 0 || value == nil) return;
    @try {
        NSString *path = TBPrefFilePath();
        NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:path];
        NSMutableDictionary *dict = [existing isKindOfClass:[NSDictionary class]]
            ? [existing mutableCopy] : [NSMutableDictionary dictionary];
        dict[key] = value;
        if ([dict writeToFile:path atomically:YES]) {
            chmod(path.UTF8String, 0644);
        }
    } @catch (__unused NSException *e) {}
}

// 发两次：立刻一次（界面立即刷新），0.45 秒后一次（plist / cfprefsd 落盘
// 完成后的那次才是桌面真正读到新值的时机）。
static void TBPostPrefsChanged(void) {
    for (int i = 0; i < 2; i++) {
        double delay = (i == 0) ? 0.0 : 0.45;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                     (__bridge CFStringRef)TB_CHANGED,
                                                     NULL, NULL, true);
            } @catch (__unused NSException *e) {}
        });
    }
}

static void TBWritePrefValue(NSString *key, id value) {
    if (key.length == 0 || value == nil) return;
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)value,
                                 (__bridge CFStringRef)TB_DOMAIN);
        CFPreferencesAppSynchronize((__bridge CFStringRef)TB_DOMAIN);
    } @catch (__unused NSException *e) {}
    TBWritePrefFileValue(key, value);
    TBPostPrefsChanged();
}

// 1.9.0：最近应用数量（1~3，默认 3）。和开关一样，先读 plist 文件再退回 CFPreferences。
static NSInteger TBDockRecentsSetting(void) {
    NSInteger value = 0;
    BOOL found = NO;
    @try {
        id raw = TBReadPrefFileValue(kFloatingDockRecents);
        if (!raw) {
            CFPreferencesAppSynchronize((__bridge CFStringRef)TB_DOMAIN);
            raw = (__bridge_transfer id)CFPreferencesCopyAppValue(
                (__bridge CFStringRef)kFloatingDockRecents, (__bridge CFStringRef)TB_DOMAIN);
        }
        if ([raw isKindOfClass:[NSNumber class]]) {
            value = [(NSNumber *)raw integerValue];
            found = YES;
        }
    } @catch (__unused NSException *e) {}
    if (!found) value = 3;
    if (value < 1) value = 1;
    if (value > 3) value = 3;
    return value;
}

// Preferences.framework 的单元格类型枚举（值必须与系统一致，不能猜）：
//   0 = PSGroupCell        分组标题 / 组尾说明
//   2 = PSButtonCell       可点击按钮
//   3 = PSStaticTextCell   纯文本行（没有控件！）
//   6 = PSSwitchCell       带 UISwitch 的开关
// 1.0.4 把开关写成 3，于是 8 行全部渲染成「有文字、无开关」的静态行 —— 这是
// 「进去后没有开关」的真正原因。1.0.5 改用 Root.plist 后，iOS 16 的
// PSListController 又不会自动加载 bundle 里的 plist，于是整页空白。
// 所以 1.0.6 回到「代码构建 + setSpecifiers: 覆盖」这条已验证能渲染的路径，
// 并且把枚举值写对。
typedef NS_ENUM(NSInteger, TBCellType) {
    TBCellGroup  = 0,
    TBCellButton = 2,
    TBCellSwitch = 6,
};

#pragma mark - 电池信息（IOKit）

static long long TBIOInt(io_registry_entry_t service, CFStringRef key) {
    long long value = -1;
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (property) {
        if (CFGetTypeID(property) == CFNumberGetTypeID()) {
            CFNumberGetValue((CFNumberRef)property, kCFNumberLongLongType, &value);
        }
        CFRelease(property);
    }
    return value;
}

// ExternalConnected / IsCharging 是 CFBoolean（不是 CFNumber），必须单独判断，
// 否则读出来永远 -1，供电状态那一行就不显示了。
static long long TBIOBool(io_registry_entry_t service, CFStringRef key) {
    long long value = -1;
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (property) {
        if (CFGetTypeID(property) == CFBooleanGetTypeID()) {
            value = CFBooleanGetValue((CFBooleanRef)property) ? 1 : 0;
        } else if (CFGetTypeID(property) == CFNumberGetTypeID()) {
            CFNumberGetValue((CFNumberRef)property, kCFNumberLongLongType, &value);
        }
        CFRelease(property);
    }
    return value;
}

static NSString *TBIOString(io_registry_entry_t service, CFStringRef key) {
    NSString *value = nil;
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (property) {
        if (CFGetTypeID(property) == CFStringGetTypeID()) {
            value = [(__bridge NSString *)property copy];
        }
        CFRelease(property);
    }
    return value;
}

static NSString *TBBatterySummary(void) {
    io_service_t battery = IOServiceGetMatchingService(MACH_PORT_NULL,
                                                       IOServiceMatching("AppleSmartBattery"));
    if (!battery) {
        return @"读不到电池节点：当前系统限制了设置进程访问 IOKit 电池服务。\n"
               @"这属于预期情况，不影响上面的开关。";
    }

    long long design   = TBIOInt(battery, CFSTR("DesignCapacity"));
    long long rawMax   = TBIOInt(battery, CFSTR("AppleRawMaxCapacity"));
    long long nominal  = TBIOInt(battery, CFSTR("NominalChargeCapacity"));
    long long fallback = TBIOInt(battery, CFSTR("MaxCapacity"));
    long long cycles   = TBIOInt(battery, CFSTR("CycleCount"));
    long long temp     = TBIOInt(battery, CFSTR("Temperature"));
    long long external = TBIOBool(battery, CFSTR("ExternalConnected"));
    long long charging = TBIOBool(battery, CFSTR("IsCharging"));
    NSString *serial   = TBIOString(battery, CFSTR("BatterySerialNumber"));
    if (serial.length == 0) serial = TBIOString(battery, CFSTR("Serial"));

    long long maxCapacity = rawMax > 0 ? rawMax : (nominal > 0 ? nominal : fallback);

    NSMutableString *text = [NSMutableString string];

    if (design > 0)       [text appendFormat:@"设计容量　　%lld mAh\n", design];
    if (maxCapacity > 0)  [text appendFormat:@"满充容量　　%lld mAh\n", maxCapacity];

    if (design > 0 && maxCapacity > 0) {
        double health = (double)maxCapacity / (double)design * 100.0;
        if (health > 110.0) health = 110.0;
        if (health < 1.0)   health = 1.0;
        [text appendFormat:@"电池健康　　%.0f%%\n", health];
    }
    if (cycles >= 0)      [text appendFormat:@"循环次数　　%lld 次\n", cycles];
    if (temp > 0)         [text appendFormat:@"电池温度　　%.1f ℃\n", (double)temp / 10.0 - 273.15];
    if (external >= 0 || charging >= 0) {
        NSString *state = (charging == 1) ? @"充电中" : ((external == 1) ? @"已接电源" : @"使用电池");
        [text appendFormat:@"供电状态　　%@\n", state];
    }
    if (serial.length) {
        [text appendFormat:@"电池序列号　%@\n", serial];
    } else {
        [text appendString:@"电池序列号　读不到（第三方电池的典型特征）\n"];
    }

    [text appendString:@"\n健康度 = 满充容量 ÷ 设计容量，与系统显示的数值可能相差 1~2%，属正常。\n"
                       @"打开下面的开关后：关于本机里的未验证部件提示、电池健康页顶部的"
                       @"电池验证提示都会隐藏，「最大容量」改用这里读到的真实值显示；"
                       @"不写入、不伪造任何硬件数据。\n"
                       @"该开关作用于「设置」App，切换后请完全退出设置再打开。"];

    IOObjectRelease(battery);
    return text;
}

// 电池数据 3 秒内复用：-specifiers 在一次页面生命周期里会被调用多次，
// 每次都去翻 IOKit 没必要。
static NSString *gTBBatteryText = nil;
static CFAbsoluteTime gTBBatteryStamp = 0;

static NSString *TBBatterySummaryCached(BOOL force) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!force && gTBBatteryText && (now - gTBBatteryStamp) < 3.0) {
        return gTBBatteryText;
    }
    NSString *text = nil;
    @try {
        text = TBBatterySummary();
    } @catch (__unused NSException *e) {
        text = @"读取电池信息时出现异常。";
    }
    if (text.length == 0) text = @"读取电池信息失败。";
    gTBBatteryText = text;
    gTBBatteryStamp = now;
    return text;
}

#pragma mark - 运行状态（诊断，一行就够）

// 各进程挂载 hook 后会往这个文件里写一条记录。
// 用法：看「桌面」这一项 —— 有数字就说明 dylib 注入成功、hook 接管能力就绪。
static NSString *TBHookStatusLine(void) {
    @try {
        NSString *path = @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.status.plist";
        NSDictionary *all = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![all isKindOfClass:[NSDictionary class]] || all.count == 0) {
            return @"插件状态：还没有运行记录 —— 注销一次桌面后这里才会出现数字。";
        }
        NSInteger springboard = [all[@"SpringBoard"][@"attached"] integerValue];
        NSInteger prefs = [all[@"Preferences"][@"attached"] integerValue];
        NSInteger safari = [all[@"Safari"][@"attached"] integerValue];
        NSInteger safariHits = [all[@"SafariBlocked"][@"count"] integerValue];
        // 1.7.0：发热降频 / 降亮度改成在温控服务里接管，桌面那份 Thermal 只剩
        // 「本进程读数」，显示它只会被误解成「温控已经生效」，所以改看这份。
        NSInteger thermalDaemon = [all[@"ThermalDaemon"][@"count"] integerValue];
        NSInteger battery = [all[@"Battery"][@"attached"] integerValue];
        NSInteger parts = [all[@"SystemHealth"][@"attached"] integerValue];

        NSMutableString *line = [NSMutableString stringWithFormat:
                                 @"插件状态：桌面 %ld 项已接管", (long)springboard];
        if (prefs > 0)  [line appendFormat:@" · 设置 %ld 项", (long)prefs];
        if (safari > 0) [line appendFormat:@" · Safari %ld 项", (long)safari];
        // 这个计数只在「Safari 真的被拦下过一次补全请求」时才出现：
        // 地址栏输入几个字母再回来看，数字变大就说明钩对了位置。
        if (safariHits > 0) [line appendFormat:@" · 已拦截网址补全 %ld 次", (long)safariHits];
        if (thermalDaemon > 0) [line appendFormat:@" · 温控服务 %ld 项", (long)thermalDaemon];
        if (battery > 0) [line appendFormat:@" · 电池页 %ld 项", (long)battery];
        if (parts > 0)   [line appendFormat:@" · 部件页 %ld 项", (long)parts];

        // Safari 是沙盒进程：如果它连开关值都读不到（channel = 0），
        // 那 Safari 里的功能一定不会生效。这里直接点出来，
        // 免得每次都只能靠「再用一次看看」来猜。
        NSDictionary *safariPref = all[@"SafariPref"];
        NSInteger safariChannel = [safariPref isKindOfClass:[NSDictionary class]]
                                  ? [safariPref[@"channel"] integerValue] : -1;
        if (safariChannel == 0) {
            [line appendString:@"\n· Safari 读不到开关值：1.2.3 起应自动切到通知通道，"
                               @"仍为 0 说明 tbnetd 没在运行。"];
        } else if (safariChannel == 5) {
            [line appendString:@"\n· 状态通道尚未就绪，Safari 暂时按「开」处理，几秒后会自动纠正。"];
        }

        [line appendString:@"（数字为 0 说明对应进程还没加载插件）"];
        return line;
    } @catch (__unused NSException *e) {
        return @"插件状态：读取失败。";
    }
}

#pragma mark - 注销桌面

// 优先 sysctl 找到 SpringBoard 的 pid 直接 kill：不需要 fork/exec，
// 在设置 App 的沙盒里成功率最高（设置和桌面同属 mobile 用户，允许发信号）。
static BOOL TBKillProcessNamed(const char *name) {
    if (!name) return NO;

    int mib[4] = {CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0};
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return NO;

    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return NO;

    BOOL found = NO;
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        int count = (int)(size / sizeof(struct kinfo_proc));
        for (int i = 0; i < count; i++) {
            if (strcmp(procs[i].kp_proc.p_comm, name) != 0) continue;
            pid_t pid = procs[i].kp_proc.p_pid;
            if (pid > 1 && kill(pid, SIGKILL) == 0) {
                found = YES;
                break;
            }
        }
    }
    free(procs);
    return found;
}

// 兜底：调用系统自带的 killall。rootless 环境下 ldid 签名过的进程可以 fork/exec。
static BOOL TBSpawnKillall(const char *name) {
    const char *paths[] = {"/usr/bin/killall", "/var/jb/usr/bin/killall", "/bin/killall"};
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        if (access(paths[i], X_OK) != 0) continue;
        pid_t pid = 0;
        char *argv[] = {(char *)paths[i], (char *)"-9", (char *)name, NULL};
        if (posix_spawn(&pid, paths[i], NULL, NULL, argv, environ) == 0) return YES;
    }
    return NO;
}

static void TBRespringSpringBoard(void) {
    if (TBKillProcessNamed("SpringBoard")) return;
    TBSpawnKillall("SpringBoard");
}

#pragma mark - Safari 网址自动填充

// 辅助项：只关掉「预载最常访问的网站」（PreloadTopHit），减少后台预载。
// 它并不负责阻止补全 —— 真正的拦截在 Safari 进程里做（Hooks.m 里接管
// WBSURLCompletionSessionProxy 的补全入口）。这里只动这一个键，
// 密码、通行密钥、信用卡的自动填充完全不碰。
static void TBApplySafariURLAutoFill(BOOL disabled) {
    NSArray<NSString *> *domains = @[@"com.apple.mobilesafari", @"com.apple.Safari"];
    for (NSString *domain in domains) {
        CFStringRef d = (__bridge CFStringRef)domain;
        @try {
            CFPreferencesSetAppValue(CFSTR("PreloadTopHit"),
                                     disabled ? kCFBooleanFalse : kCFBooleanTrue, d);
            CFPreferencesAppSynchronize(d);
        } @catch (__unused NSException *e) {}
    }
}

// 直接读自己的偏好（不需要 PSSpecifier 参数），供 viewDidLoad 做一致性同步。
static BOOL TBReadBoolPref(NSString *key) {
    if (key.length == 0) return NO;
    BOOL on = NO;
    @try {
        CFStringRef domain = (__bridge CFStringRef)TB_DOMAIN;
        CFPreferencesAppSynchronize(domain);
        CFPropertyListRef raw = CFPreferencesCopyAppValue((__bridge CFStringRef)key, domain);
        if (raw) {
            if (CFGetTypeID(raw) == CFBooleanGetTypeID()) {
                on = CFBooleanGetValue((CFBooleanRef)raw);
            } else if (CFGetTypeID(raw) == CFNumberGetTypeID()) {
                long long value = 0;
                CFNumberGetValue((CFNumberRef)raw, kCFNumberLongLongType, &value);
                on = (value != 0);
            }
            CFRelease(raw);
        }
    } @catch (__unused NSException *e) {
        on = NO;
    }
    return on;
}

#pragma mark -

// 私有方法统一在类扩展里声明：方法定义在调用点之后时，
// 没有声明会触发 "no visible @interface declares the selector" 警告。
@interface TBRootListController ()
- (NSArray *)tb_buildSpecifiers;
- (id)tb_getPref:(PSSpecifier *)specifier;
- (void)tb_setPref:(id)value specifier:(PSSpecifier *)specifier;
- (PSSpecifier *)tb_specifierAtIndexPath:(NSIndexPath *)indexPath;
- (void)tb_reloadRows;
- (void)tb_ensureContent;
- (PSSpecifier *)tb_button:(NSString *)title action:(NSString *)actionName id:(NSString *)identifier;
- (void)tb_alert:(NSString *)message;
- (void)tb_fetchHolidaysNow;
- (void)tb_installRespringButton;
- (UITableView *)tb_tableView;
- (void)tbRespring:(id)sender;
- (void)tb_applyBuiltSpecifiers;
- (void)tb_registerLifecycleNotifications;
- (NSString *)tb_workdaySummary;
@end

@implementation TBRootListController {
    // 只缓存「构建成功且非空」的结果。空结果永不缓存 —— 这是 1.0.4
    // 「第二次进入就空白」的根因（当年缓存了 @[]）。
    NSArray *_tbBuilt;
    // reloadSpecifiers 的递归保护：setSpecifiers: 在某些版本内部会回调
    // reloadSpecifiers，不挡一下就会无限递归。
    BOOL _tbReloading;
    BOOL _tbObservingLifecycle;
}

#pragma mark 构建

// 1.6.1：节假日数据的两个文件级状态。
//   gTBRootFetching       —— 正在联网取数据（把按钮标题换成「正在获取…」）
//   gTBRootHolidayStamp   —— 上次构建时「数据 + 数据源 + 桌面判定结果」的指纹，
//                            用来判断从时钟 / 数据页回来要不要重画
static BOOL gTBRootFetching = NO;
static NSString *gTBRootHolidayStamp = nil;

// 桌面写下的判定结果（有没有闹钟在用、开关状态、note）
static NSString *TBWorkdayStatusPath(void) {
    return @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.workday.plist";
}

// 只要这三样里任何一样变了，主页 footer 就该重画：
// 节假日数据 / 数据源、桌面判定结果的时间戳。
static NSString *TBRootRefreshStamp(void) {
    id time = nil;
    @try {
        NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:TBWorkdayStatusPath()];
        if ([status isKindOfClass:[NSDictionary class]]) time = status[@"time"];
    } @catch (__unused NSException *e) {}
    return [NSString stringWithFormat:@"%@|%@",
            TBHolidaySignature() ?: @"",
            [time isKindOfClass:[NSNumber class]] ? time : @0];
}

- (PSSpecifier *)tb_group:(NSString *)title footer:(NSString *)footer {
    @try {
        PSSpecifier *group = [PSSpecifier preferenceSpecifierNamed:title ?: @""
                                                            target:nil
                                                               set:NULL
                                                               get:NULL
                                                            detail:nil
                                                              cell:TBCellGroup
                                                              edit:nil];
        if (!group) return nil;
        if (footer.length) [group setProperty:footer forKey:@"footerText"];
        return group;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (PSSpecifier *)tb_switch:(NSString *)title key:(NSString *)key {
    @try {
        // ★ set:/get: 必须给真实 selector —— 这是 1.0.6「开关灰色按不动」的根因。
        //   PSSwitchCell 在 set:/get: 都为 NULL 时（哪怕写了 defaults + key），
        //   会把自己的 UISwitch 设成 enabled = NO：控件画出来但变灰、点不动，
        //   而行标题依然是亮白色（所以看起来「像页面坏了」而不是「像被禁用」）。
        //   给上 setter/getter 之后控件才是可交互状态。
        PSSpecifier *specifier = [PSSpecifier preferenceSpecifierNamed:title
                                                                target:self
                                                                   set:@selector(tb_setPref:specifier:)
                                                                   get:@selector(tb_getPref:)
                                                                detail:nil
                                                                  cell:TBCellSwitch
                                                                  edit:nil];
        if (!specifier) return nil;
        // defaults + key 仍然写上：PSListController 的默认实现、以及别的插件
        // 读取同一份偏好时都靠这两个键定位，属于「写清楚比省事重要」。
        [specifier setProperty:TB_DOMAIN forKey:@"defaults"];
        [specifier setProperty:key forKey:@"key"];
        // 1.8.0：日志开关的默认值是「开」，其它开关默认「关」。
        [specifier setProperty:@([key isEqualToString:kEnableLogging]) forKey:@"default"];
        [specifier setProperty:@YES forKey:@"enabled"];
        [specifier setProperty:TB_CHANGED forKey:@"PostNotification"];
        return specifier;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 读取：设置界面显示的状态必须和 SpringBoard 读到的完全一致，
// 所以两个进程走同一份 CFPreferences，不另建缓存。
- (id)tb_getPref:(PSSpecifier *)specifier {
    NSString *key = nil;
    @try {
        // 必须先确认拿到的真的是 PSSpecifier：万一某个系统版本调用 getter 时
        // 不传参数，这里的形参会是野指针，直接 propertyForKey: 会把设置 App 打崩。
        if ([specifier isKindOfClass:[PSSpecifier class]]) {
            id value = [specifier propertyForKey:@"key"];
            if ([value isKindOfClass:[NSString class]]) key = value;
        }
    } @catch (__unused NSException *e) {
        key = nil;
    }
    if (key.length == 0) return @NO;

    BOOL on = NO;
    BOOL found = NO;
    @try {
        id obj = TBReadPrefFileValue(key);
        if (!obj) {
            CFPreferencesAppSynchronize((__bridge CFStringRef)TB_DOMAIN);
            obj = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                                  (__bridge CFStringRef)TB_DOMAIN);
        }
        if (obj) found = YES;
        if ([obj isKindOfClass:[NSNumber class]]) {
            on = [(NSNumber *)obj boolValue];
        } else if ([obj isKindOfClass:[NSString class]]) {
            NSString *s = [(NSString *)obj lowercaseString];
            on = ([s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"]);
        }
    } @catch (__unused NSException *e) {
        on = NO;
    }

    // ★ 1.8.0：日志总开关没设过时默认是「开」。
    //   必须在这里兜住 —— TBLoggingEnabled() 的缺省值就是 YES，
    //   如果界面读不到就显示「关」，用户会看到「关着但日志还在写」，这个开关就成了假开关。
    if (!found && [key isEqualToString:kEnableLogging]) return @YES;

    return on ? @YES : @NO;
}

// 写入：Preferences 框架对不同版本的 setter 参数顺序有过差异，
// 这里按「哪个参数是 PSSpecifier」自动判别，参数反过来也照样正确落盘。
- (void)tb_setPref:(id)value specifier:(PSSpecifier *)specifier {
    PSSpecifier *spec = nil;
    id raw = nil;
    if ([value isKindOfClass:[PSSpecifier class]]) {
        spec = value;
        raw = specifier;
    } else {
        spec = specifier;
        raw = value;
    }
    if (![spec isKindOfClass:[PSSpecifier class]]) return;

    NSString *key = nil;
    @try {
        id k = [spec propertyForKey:@"key"];
        if ([k isKindOfClass:[NSString class]]) key = k;
    } @catch (__unused NSException *e) {}
    if (key.length == 0) return;

    BOOL on = NO;
    if ([raw isKindOfClass:[NSNumber class]]) {
        on = [(NSNumber *)raw boolValue];
    } else if ([raw isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)raw lowercaseString];
        on = ([s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"]);
    }

    // 写一份 CFPreferences（对系统 / 其它插件可见）+ 一份 plist 文件
    // （桌面直读，绕开 cfprefsd 的进程内缓存），然后发两次变更通知。
    TBWritePrefValue(key, on ? @YES : @NO);

    // 顺带把 Safari 的 PreloadTopHit 也写掉（减少后台预载）。
    // 真正阻止「自动补全」的是 Safari 进程里接管补全入口的那组 hook
    // （Hooks.m: WBSURLCompletionSessionProxy / *URLCompletion* 的
    //  -getBestMatchesForTypedString:...completionHandler:），
    // 它每次调用都实时读这个开关，所以改完立即生效。
    if ([key isEqualToString:kDisableAutoFill]) {
        TBApplySafariURLAutoFill(on);
    }

    // Darwin 通知是本插件「改完立刻生效」的唯一通道：
    // SpringBoard 里的 TBStartVisualRefreshObserver 收到后会重画 Dock / 手势横条。
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_CHANGED,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

- (PSSpecifier *)tb_button:(NSString *)title action:(NSString *)actionName id:(NSString *)identifier {
    @try {
        PSSpecifier *specifier = [PSSpecifier preferenceSpecifierNamed:title
                                                                target:self
                                                                   set:NULL
                                                                   get:NULL
                                                                detail:nil
                                                                  cell:TBCellButton
                                                                  edit:nil];
        if (!specifier) return nil;
        // action + target 是 PSButtonCell 的标准派发方式，保留；
        // 但 iOS 16 上它可能被渲染成「灰色不可点」的行（1.0.7 实测），
        // 所以真正的点击统一由 -tableView:didSelectRowAtIndexPath: 兜底处理，
        // 靠 id 认行 —— 这条路径不依赖 Preferences 框架的派发逻辑。
        if (actionName.length) [specifier setProperty:actionName forKey:@"action"];
        [specifier setTarget:self];
        [specifier setProperty:@YES forKey:@"enabled"];
        if (identifier.length) [specifier setProperty:identifier forKey:@"id"];
        return specifier;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 单项构建失败绝不能拖垮整页：addObject:nil 会直接崩，这里统一挡掉。
static void TBAppend(NSMutableArray *array, id object) {
    if (array && object) [array addObject:object];
}

// 极简提示框：只用来告诉用户「刚才那一按做了什么 / 接下来该看哪里」。
- (void)tb_alert:(NSString *)message {
    if (message.length == 0) return;
    @try {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"iOS16 工具箱"
                                                                      message:message
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    } @catch (__unused NSException *e) {}
}

// 1.6.1：「立即获取节假日数据」。
// 以前这一行只发一条通知让桌面重算（不会联网），所以永远看不到数据更新。
// 现在真的去取，取完弹结果；失败时 TBHolidayFetchNow 会自己转交后台服务再试。
- (void)tb_fetchHolidaysNow {
    if (gTBRootFetching) {
        [self tb_alert:@"正在获取，请稍候…"];
        return;
    }
    gTBRootFetching = YES;
    dispatch_async(dispatch_get_main_queue(), ^{ [self tb_reloadRows]; });

    __weak TBRootListController *weakSelf = self;
    TBHolidayFetchNow(^(BOOL ok, NSString *message) {
        TBRootListController *strongSelf = weakSelf;
        if (!strongSelf) return;
        gTBRootFetching = NO;
        [strongSelf tb_reloadRows];
        [strongSelf tb_alert:message.length ? message : (ok ? @"已更新。" : @"获取失败。")];
    });
}

#pragma mark 行定位 / 点击派发

// 不调用私有的 -cellType（不同版本返回类型宽度不一致，按 long long 读会读进垃圾）：
// 分组行既没有 key（开关用）也没有 id（按钮用），据此区分足够可靠。
- (PSSpecifier *)tb_specifierAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *list = _tbBuilt;
    if (![list isKindOfClass:[NSArray class]] || !indexPath) return nil;

    NSInteger targetSection = indexPath.section;
    NSInteger targetRow = indexPath.row;
    NSInteger section = -1;
    NSInteger row = 0;

    for (PSSpecifier *specifier in list) {
        if (![specifier isKindOfClass:[PSSpecifier class]]) continue;

        BOOL isGroup = NO;
        @try {
            // 分组行：既没有 key（开关）也没有 id（按钮）。
            isGroup = ([specifier propertyForKey:@"key"] == nil &&
                       [specifier propertyForKey:@"id"] == nil);
        } @catch (__unused NSException *e) {
            isGroup = NO;
        }

        if (isGroup) {
            section++;
            row = 0;
            if (section > targetSection) break;
            continue;
        }
        if (section == targetSection) {
            if (row == targetRow) return specifier;
            row++;
        }
    }
    return nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *selected = [self tb_specifierAtIndexPath:indexPath];

    NSString *identifier = nil;
    @try {
        id value = [selected propertyForKey:@"id"];
        if ([value isKindOfClass:[NSString class]]) identifier = value;
    } @catch (__unused NSException *e) {
        identifier = nil;
    }

    if (identifier.length) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        if ([identifier isEqualToString:TBRowLogs]) {
            @try {
                TBLogController *controller = [[TBLogController alloc] init];
                [self.navigationController pushViewController:controller animated:YES];
            } @catch (__unused NSException *e) {}
            return;
        }
        if ([identifier isEqualToString:TBRowNetworkApps]) {
            @try {
                TBNetworkController *controller = [[TBNetworkController alloc] init];
                [self.navigationController pushViewController:controller animated:YES];
            } @catch (__unused NSException *e) {}
            return;
        }
        if ([identifier isEqualToString:TBRowHolidayData]) {
            @try {
                TBHolidayController *controller = [[TBHolidayController alloc] init];
                [self.navigationController pushViewController:controller animated:YES];
            } @catch (__unused NSException *e) {}
            return;
        }
        if ([identifier isEqualToString:TBRowHolidayFetch]) {
            @try {
                [self tb_fetchHolidaysNow];
            } @catch (__unused NSException *e) {}
            return;
        }
        if ([identifier isEqualToString:TBRowDockRecents]) {
            // 点一次 +1，1 → 2 → 3 → 1 循环。只改我们自己的数据数组长度，
            // 不碰系统建议块的任何容量。
            @try {
                NSInteger next = TBDockRecentsSetting() + 1;
                if (next > 3) next = 1;
                TBWritePrefValue(kFloatingDockRecents, @(next));
                dispatch_async(dispatch_get_main_queue(), ^{ [self tb_reloadRows]; });
            } @catch (__unused NSException *e) {}
            return;
        }
    }

    // 其它行交回框架（例如系统自己的链接行）。
    // 不用 [super ...] 直接调用：头文件里 PSListController 没有声明这个协议方法，
    // 而且某些版本可能由别的类接管，所以按「父类真的有实现才调用」处理。
    @try {
        SEL sel = @selector(tableView:didSelectRowAtIndexPath:);
        Class superClass = class_getSuperclass([self class]);
        if (superClass && class_getInstanceMethod(superClass, sel)) {
            IMP superIMP = class_getMethodImplementation(superClass, sel);
            if (superIMP) {
                ((void (*)(id, SEL, UITableView *, NSIndexPath *))superIMP)(self, sel, tableView, indexPath);
            }
        }
    } @catch (__unused NSException *e) {}
}

- (NSString *)tb_version {
    // 不用 bundle 的 Info.plist：Theos 的 bundle.mk 生成的那份里
    // CFBundleShortVersionString 要么没有、要么是 "1.0"，
    // 之前诊断页显示「插件版本 1.1.0」就是这么来的。
    // 统一用编译期常量（Toolbox.h），和 control 里的 Version 一起改。
    return TB_VERSION_STRING;
}

- (NSString *)tb_workdaySummary {
    // 1.6.1：这一段只讲「怎么用」和「现在到底会不会响」，不超过 8 行。
    // 数据的取用、换源、7 天对照都挪到了「节假日数据」子页，主页保持干净。
    NSMutableString *out = [NSMutableString stringWithString:
        @"在「时钟」→ 闹钟 →「重复」里勾选「工作日（含调休）」即可。\n"
        @"法定节假日与周末不响，调休上班日照响；闹钟本身始终是「开着」的。"];

    // 按同一份数据算出「今天 / 明天」，和桌面用的规则完全一致
    @try {
        NSArray *week = [TBHolidayWeekTable() componentsSeparatedByString:@"\n"];
        NSMutableArray *lines = [NSMutableArray array];
        for (NSString *line in week) {
            if (line.length == 0) continue;
            if ([line hasPrefix:@"今天"] || [line hasPrefix:@"明天"]) [lines addObject:line];
        }
        if (lines.count) {
            [out appendFormat:@"\n\n%@", [lines componentsJoinedByString:@"\n"]];
        }
    } @catch (__unused NSException *e) {}

    // 节假日数据一行：有没有数据、覆盖到哪年、什么时候更新的
    @try {
        if (TBHolidayDayMap().count == 0) {
            [out appendString:@"\n\n节假日数据：还没有"
                              @"\n没有数据时只能按「周一到周五」判断，点下面的按钮取一次。"];
        } else {
            NSString *line = TBHolidayDataLine();
            if (line.length) [out appendFormat:@"\n\n节假日数据：%@", line];
        }
    } @catch (__unused NSException *e) {}

    // 桌面写下的判定结果：有没有闹钟在用、开关状态
    @try {
        NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:TBWorkdayStatusPath()];
        if ([status isKindOfClass:[NSDictionary class]] && status.count) {
            NSInteger matched = [status[@"matched"] integerValue];
            NSString *note = [status[@"note"] isKindOfClass:[NSString class]] ? status[@"note"] : nil;

            if (matched > 0) {
                [out appendFormat:@"\n已有 %ld 个闹钟在用「工作日（含调休）」", (long)matched];
            } else {
                [out appendString:@"\n还没有闹钟选「工作日（含调休）」"];
            }
            if (note.length) [out appendFormat:@"\n%@", note];
        }
    } @catch (__unused NSException *e) {}

    gTBRootHolidayStamp = TBRootRefreshStamp();
    return out;
}

- (NSArray *)tb_buildSpecifiers {
    NSMutableArray *list = [NSMutableArray array];

    // ---------- 顶部信息 ----------
    // ★ 1.8.0：用户要求去掉每个分组下的说明文字，只留分组标题和开关本身。
    //   顶部这一行是版本信息（不是介绍），留着 —— 出问题时第一个要问的就是版本号。
    NSString *headerFooter = [NSString stringWithFormat:
        @"版本 %@ · iOS 16.0 – 16.6.1（Dopamine rootless）", [self tb_version]];
    TBAppend(list, [self tb_group:@"iOS16 工具箱" footer:headerFooter]);

    // ---------- 桌面 ----------
    // ★ 1.4.0：移除「iPad 风格浮动 Dock」与「最近使用图标」两个功能。
    TBAppend(list, [self tb_group:@"桌面" footer:nil]);
    TBAppend(list, [self tb_switch:@"禁用 App 资源库" key:kDisableAppLibrary]);
    TBAppend(list, [self tb_switch:@"隐藏底部手势横条" key:kHideHomeBar]);
    TBAppend(list, [self tb_switch:@"透明 Dock" key:kTransparentDock]);

    // ---------- 悬浮 Dock（1.9.0）----------
    // 独立自绘的一套 Dock：底板 + 固定应用区 + 分隔线 + 最近应用区。
    // 不接管系统 Dock 的任何容量或布局，关掉立刻回到系统原生 Dock。
    // ★ 1.9.3：不再因为「暂时算不出几何」而锁死自己。
    //   1.9.1 要求先关→开拿到批准；1.9.2 虽然改成开机自动尝试，但位置复核仍把
    //   「App 在前台、桌面没显示、正在转场」当成真失败，连续三次就写安全锁 → 用户看到
    //   「开关是开的、桌面没变化」。现在这类状态一律按「环境未就绪」跳过，不撤除、
    //   不计数、不写盘；只有坐标真的算错才停本次会话，重启即恢复。
    // ★ 1.9.4：点图标改走系统自己的图标点击入口（毫秒级、不卡桌面），
    //   「最近使用」补了一条不依赖通知的来源（运行中的应用按最后激活时间排序）。
    TBAppend(list, [self tb_group:@"悬浮 Dock"
                           footer:@"两条路二选一，都开时下面那条（系统版）优先，「仿 iPad 悬浮 Dock」不会挂载。\n① 仿 iPad 悬浮 Dock：自绘胶囊，常驻在桌面底部。不需要手动关开；点图标走系统原生启动，回桌面不会跳位。它不响应系统 Dock 的长按菜单与拖拽。\n② 系统自带：只打开系统自己的能力位，让 iPad 那套 Dock 自己跑（App 内从底部上滑叫出）。不接管手势、不写任何系统字段，关掉即恢复。\n「最近应用数量」两条路都生效。① 走自绘那套；② 走系统自己的两个容量方法（1.9.10 起，真机取证拿到真名后接上）。\n★ 系统版「回桌面闪一下 / 飞一下」：1.9.12 的帧数据拍到了它的真身 —— Dock 先以 iPad 左侧竖排形态出现在屏幕左边缘，再变形成底部横条。1.9.13 的两个修法（改几何 / 压 setHidden:）真机验证都没接上：那两个 hook 一次都没被调用，画面与 1.9.12 完全一致。1.9.14 换第三条路：只在「此刻 Dock 已经是左侧竖排形态」时，把整个 Dock 窗口短暂藏起来（约 0.46 秒，最迟 1.05 秒一定放出），等系统把它摆成底部横条再显示。竖屏回桌面时 Dock 是底部横条，完全不受影响。打开后请注销一次（右上角）。\n★ 1.9.15：修法本身没改，只补了取证 —— 上一版回传的日志里一条 Dock 记录都没有，分不清是「开关没开」还是「根本没触发」。现在只要那条手势闸门被调用过，日志里就一定有「侧边修法：上滑判定到达（系统版=开/关 修法=开/关）」；装好后什么也不做、等 4 秒也会有「系统浮动 Dock 自检」。诊断日志最上面的「悬浮 Dock」一节会直接列出三个开关的真实值，先看那一节再复现。\n★ 1.9.16：日志拿到了，问题也定位了 —— 上一版的判据命中的是 Dock 里 1pt 宽的装饰细条（命中 UIView{194,9,1,38}），不是 Dock 本体，所以**竖屏回桌面也会触发**，Dock 被白藏 1.07 秒，看起来就是「Dock 不见了又冒出来」。现在要求「类名是 SBFloatingDockView」且「高 > 宽×2」两条同时成立（真机数据：竖排 115×844 命中，底部 390×77 不命中）；释放也从「1.05 秒强制放出」改成最多等 1.62 秒——真机上它到 1.40 秒才归位，提前放就会把竖排 Dock 露出来 0.36 秒。\n★ 系统版是实验功能：切换开关后请注销一次（右上角）；如果出现异常，把开关关掉再注销就回到原样。\n★ 系统版改数量后请注销一次才生效 —— 运行中把槽位说小会让列表里留下孤儿图标（1.2.13 的老坑），所以数量在进程启动时定死。"]);
    TBAppend(list, [self tb_switch:@"仿 iPad 悬浮 Dock" key:kFloatingDock]);
    TBAppend(list, [self tb_switch:@"改用系统自带 iPad Dock（实验）" key:kSystemFloatingDock]);
    TBAppend(list, [self tb_switch:@"修法：左侧竖排时先隐藏 Dock 窗口（实验）" key:kFixDockDeferShow]);
    TBAppend(list, [self tb_button:[NSString stringWithFormat:@"最近应用数量：%ld 个", (long)TBDockRecentsSetting()]
                            action:nil id:TBRowDockRecents]);

    // ---------- 控制中心 ----------
    TBAppend(list, [self tb_group:@"控制中心" footer:nil]);
    TBAppend(list, [self tb_switch:@"真实关闭 Wi-Fi" key:kRealWiFi]);
    TBAppend(list, [self tb_switch:@"真实关闭蓝牙" key:kRealBluetooth]);

    // ---------- Safari ----------
    TBAppend(list, [self tb_group:@"Safari" footer:nil]);
    TBAppend(list, [self tb_switch:@"禁用网址自动补全" key:kDisableAutoFill]);

    // ---------- 工作日（含调休）闹钟 ----------
    // 1.6.0：改成仿 iOS 27 的形态 —— 选项放在时钟 App 的「重复」里，
    // 这里只负责总开关与状态显示。1.5.x 的「名称里写工作日」已经废弃。
    // 1.6.1：加一行「节假日数据与数据源」，并把「立即检查一次」换成真的联网获取 ——
    // 原来那一行只让桌面重算，根本不联网，所以看起来永远是「没有数据」。
    //
    // ★ 这一组的 footer 保留：它不是介绍，是**当前状态**（今天上不上班、
    //   有几个闹钟在用、数据到哪一年）。删掉用户就没法确认功能有没有在跑。
    TBAppend(list, [self tb_group:@"工作日（含调休）闹钟" footer:[self tb_workdaySummary]]);
    TBAppend(list, [self tb_switch:@"按法定节假日自动开关" key:kWorkdayAlarm]);
    TBAppend(list, [self tb_button:(gTBRootFetching ? @"正在获取节假日数据…" : @"立即获取节假日数据")
                            action:nil id:TBRowHolidayFetch]);
    TBAppend(list, [self tb_button:@"节假日数据与数据源  ›" action:nil id:TBRowHolidayData]);

    // ---------- App 联网控制（国行「无线数据」） ----------
    TBAppend(list, [self tb_group:@"App 联网控制" footer:nil]);
    TBAppend(list, [self tb_button:@"选择要断网的 App" action:nil id:TBRowNetworkApps]);

    // ---------- 电池 ----------
    // ★ 同样的理由：这一组的 footer 是电池健康状态（循环次数 / 最大容量），
    //   不是介绍。1.8.0 按用户要求去掉了「刷新电池数据」按钮，这块摘要
    //   就是电池信息的唯一出口，必须留着。
    TBAppend(list, [self tb_group:@"电池" footer:TBBatterySummaryCached(NO)]);
    // 注意：标题里刻意不写「未知部件 / 重要电池信息」这几个字面量。
    // 设置进程里挂着 UILabel 的兜底过滤（见 Hooks.m），如果本页标题恰好
    // 含那几个词，开关打开时自己这行标题也会被清空 —— 这个坑必须避开。
    TBAppend(list, [self tb_switch:@"隐藏未验证部件与电池提示" key:kHideUnknownPart]);

    // ---------- 性能 ----------
    TBAppend(list, [self tb_group:@"性能" footer:nil]);
    TBAppend(list, [self tb_switch:@"禁止发热降亮度与降频" key:kAntiThermal]);

    // ---------- 诊断 ----------
    // ★ 1.8.0：新增日志总开关。它必须排在「诊断日志」前面 —— 用户先看到
    //   「原来日志是可以关的」，再决定要不要点进去看。
    // ★ 1.8.0：删除了「维护 / 注销桌面」整组（用户要求）。导航栏右上角的
    //   「注销」按钮仍然保留：它是某些改动生效的最后手段，而且不占列表空间。
    TBAppend(list, [self tb_group:@"诊断" footer:nil]);
    TBAppend(list, [self tb_switch:@"启用日志" key:kEnableLogging]);
    TBAppend(list, [self tb_button:@"诊断日志  ›" action:nil id:TBRowLogs]);

    // ---------- 页脚 ----------
    // ★ 1.8.0：只留「插件状态」这一行。其余说明文字一律去掉。
    NSString *aboutFooter = TBHookStatusLine();
    TBAppend(list, [self tb_group:nil footer:aboutFooter]);

    return list;
}

#pragma mark 生命周期

- (NSArray *)specifiers {
    NSArray *list = _tbBuilt;
    if (![list isKindOfClass:[NSArray class]] || list.count == 0) {
        list = [self tb_buildSpecifiers];
        if ([list isKindOfClass:[NSArray class]] && list.count) _tbBuilt = list;
    }
    // 代码构建都失败才交给系统（bundle 里的 Root.plist 作为最后的文档/兜底）。
    if (![list isKindOfClass:[NSArray class]] || list.count == 0) {
        @try {
            list = [super specifiers];
        } @catch (__unused NSException *e) {
            list = nil;
        }
    }
    return list;   // 拿不到就返回 nil，绝不返回 @[]
}

- (void)viewDidLoad {
    [super viewDidLoad];
    @try {
        self.title = @"iOS16 工具箱";
    } @catch (__unused NSException *e) {}
    [self tb_installRespringButton];
    [self tb_registerLifecycleNotifications];

    // 开关是「写 Safari 偏好」实现的，重装或重启后要保证一次一致：
    // 开关是开的，就把 PreloadTopHit 再压一次 false（幂等，不会反复折腾）。
    if (TBReadBoolPref(kDisableAutoFill)) {
        TBApplySafariURLAutoFill(YES);
    }

    // ★ 这一句是「页面有内容」的关键。
    //   iOS 16 的 PSListController 在 viewDidLoad 里会先把 _specifiers 定成
    //   「从 bundle 里读到的空数组」，之后不再调用 -specifiers。
    //   1.0.5 去掉这句后就整页空白（截图实证）。
    //   1.0.4 有这句所以有内容，只是 cell 枚举写错成 3（PSStaticTextCell）
    //   才导致「只有文字没有开关」。
    @try {
        SEL setSel = NSSelectorFromString(@"setSpecifiers:");
        if ([self respondsToSelector:setSel]) {
            NSArray *built = [self tb_buildSpecifiers];
            if (built.count) {
                _tbBuilt = built;      // 先记下来，setSpecifiers: 内部若回调 -specifiers 也不会重建
                ((void (*)(id, SEL, id))objc_msgSend)(self, setSel, built);
            }
        }
    } @catch (__unused NSException *e) {}
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 某些系统版本会在 viewWillAppear 里重设 navigationItem，这里补一次（幂等）。
    [self tb_installRespringButton];
    // 1.0.7 实测：从桌面回到设置时，系统会复用同一个控制器实例并重新加载，
    // _specifiers 被换回空数组 → 标题和「注销」还在、内容区全黑。
    // 每次出现都检查一次，空就重新灌数据。
    [self tb_ensureContent];

    // 1.6.1：从「节假日数据」页回来时，如果数据或数据源变了就重画一次，
    // footer 里的「今天 / 明天」和「节假日数据」那一行要跟着更新。
    // 用指纹比较：没变就不动，不打断用户已经滚动到的位置。
    @try {
        NSString *now = TBRootRefreshStamp();
        if (gTBRootHolidayStamp.length && now.length &&
            ![gTBRootHolidayStamp isEqualToString:now]) {
            [self tb_reloadRows];
        }
        gTBRootHolidayStamp = now;
    } @catch (__unused NSException *e) {}
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    // 布局完成后再确认一次：某些版本是在 viewDidAppear 之后才把表格清空的。
    [self tb_ensureContent];
}

// 表格里有行就什么都不做（绝不打断用户已经滚动到的位置）；
// 一行都没有，才把整页数据重建一遍塞回去。
- (void)tb_ensureContent {
    UITableView *table = [self tb_tableView];
    NSInteger rows = 0;
    @try {
        NSInteger sections = table ? [table numberOfSections] : 0;
        for (NSInteger s = 0; s < sections; s++) {
            rows += [table numberOfRowsInSection:s];
        }
    } @catch (__unused NSException *e) {
        rows = 0;
    }
    if (rows > 0) return;
    [self tb_reloadRows];
}

// 重建数据并让表格重画。
- (void)tb_reloadRows {
    [self tb_applyBuiltSpecifiers];
}

// 把代码构建的数组灌进 PSListController，并让表格重画。
// 这是唯一被真机验证过能渲染的路径（1.0.4 / 1.0.6 / 1.0.7 / 1.0.8 都靠它）。
- (void)tb_applyBuiltSpecifiers {
    NSArray *built = [self tb_buildSpecifiers];
    if (![built isKindOfClass:[NSArray class]] || built.count == 0) return;
    _tbBuilt = built;

    @try {
        SEL setSel = NSSelectorFromString(@"setSpecifiers:");
        if ([self respondsToSelector:setSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(self, setSel, built);
        }
    } @catch (__unused NSException *e) {}

    @try {
        UITableView *table = [self tb_tableView];
        if (table) [table reloadData];
    } @catch (__unused NSException *e) {}
}

// ★ 1.0.9 关键修复：「回到桌面再进设置就空白」。
//
// 系统在「设置 App 从后台回到前台」时会对当前页面调一次 reloadSpecifiers，
// PSListController 的默认实现会重新走「从 bundle 读 plist」的流程 ——
// 而 bundle 里的 Root.plist 不是系统的数据源，读出来是空数组，
// 于是 _specifiers 被清空、表格变成 0 行：标题和右上角按钮还在，内容全黑。
// 用户必须退到设置根目录再点进来（新建了控制器实例）才恢复。
//
// 这里接管这个方法：先让父类做完它自己的记账，再把我们构建的数据灌回去。
- (void)reloadSpecifiers {
    if (_tbReloading) return;          // 递归保护
    _tbReloading = YES;
    @try {
        [super reloadSpecifiers];
    } @catch (__unused NSException *e) {}
    @try {
        [self tb_applyBuiltSpecifiers];
    } @catch (__unused NSException *e) {}
    _tbReloading = NO;
}

- (void)tb_registerLifecycleNotifications {
    if (_tbObservingLifecycle) return;
    _tbObservingLifecycle = YES;
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    // 两个都监听：不同系统版本「回到前台」时发的通知不完全一样。
    [center addObserver:self
               selector:@selector(tb_appDidBecomeActive:)
                   name:UIApplicationDidBecomeActiveNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(tb_appWillEnterForeground:)
                   name:UIApplicationWillEnterForegroundNotification
                 object:nil];
}

- (void)tb_appDidBecomeActive:(NSNotification *)note {
    [self tb_ensureContent];
}

- (void)tb_appWillEnterForeground:(NSNotification *)note {
    [self tb_ensureContent];
}

- (void)dealloc {
    @try {
        [[NSNotificationCenter defaultCenter] removeObserver:self];
    } @catch (__unused NSException *e) {}
}

// 导航栏右上角的「注销」：走 UIBarButtonItem 的 target-action，
// 是 UIKit 最基础的派发路径，不依赖 PSButtonCell 的 action 键。
- (void)tb_installRespringButton {
    @try {
        if (self.navigationItem.rightBarButtonItem) return;
        UIBarButtonItem *item = [[UIBarButtonItem alloc] initWithTitle:@"注销"
                                                                 style:UIBarButtonItemStylePlain
                                                                target:self
                                                                action:@selector(tbRespring:)];
        self.navigationItem.rightBarButtonItem = item;
    } @catch (__unused NSException *e) {}
}

#pragma mark 按钮动作

// ★ 1.8.0：tbRefreshBattery: 已删除。用户不再需要「刷新电池数据」这一行，
//   电池摘要仍然每次进页面时按 3 秒缓存重算（TBBatterySummaryCached），
//   数据一样是新的，只是少了一个手动按钮。

// PSListController 的 self.view 在绝大多数系统版本上就是 UITableView，
// 但为了不依赖这个假设，再按属性名兜底找一次。
- (UITableView *)tb_tableView {
    @try {
        if ([self.view isKindOfClass:[UITableView class]]) {
            return (UITableView *)self.view;
        }
        id table = [self valueForKey:@"table"];
        if ([table isKindOfClass:[UITableView class]]) return table;
        id ivarTable = [self valueForKey:@"_tableView"];
        if ([ivarTable isKindOfClass:[UITableView class]]) return ivarTable;
    } @catch (__unused NSException *e) {}
    return nil;
}

- (void)tbRespring:(id)sender {
    TBRespringSpringBoard();
}

@end
