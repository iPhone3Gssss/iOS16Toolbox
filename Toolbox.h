//
//  Toolbox.h  —  iOS16Toolbox 公共头文件
//
//  只放「进程无关」的辅助函数：读取偏好、安全 hook、控制中心按钮识别、
//  Dock 视觉处理。
//  所有函数都必须做到「宁可不生效，也绝不崩溃」。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <CoreFoundation/CoreFoundation.h>

// 偏好域：必须和 prefs 里 PSSwitchCell 的 defaults 完全一致
#define TB_DOMAIN  @"com.zengyong.ios16toolbox"
// 开关变更后由 PSSwitchCell 自动发出的 Darwin 通知
#define TB_CHANGED @"com.zengyong.ios16toolbox/changed"

// 版本号：设置页里显示的那个。prefs bundle 的 Info.plist 在 Theos 打包时
// 不带 CFBundleShortVersionString，读不到就退到 1.1.0 —— 之前诊断页显示
// 「插件版本 1.1.0」就是这么来的。改成一个唯一的编译期常量，主程序 / 设置页
// / 诊断页都读它，不会再对不上。
#define TB_VERSION_STRING @"1.10.0"

// 设置页要主动发出的一条 Darwin 通知：让桌面立刻重算一次「今天要不要响」。
#define TB_NOTIFY_WORKDAY_SYNC    @"com.zengyong.ios16toolbox/workdaysync"

// ---- 偏好键（与设置界面一一对应）----
#define kDisableAppLibrary  @"DisableAppLibrary"
#define kHideHomeBar        @"HideHomeBar"
#define kTransparentDock    @"TransparentDock"
#define kRealWiFi           @"RealWiFiToggle"
#define kRealBluetooth      @"RealBluetoothToggle"
#define kDisableAutoFill    @"DisableSafariAutoFill"
#define kHideUnknownPart    @"HideUnknownPart"
// 1.0.8 新增
#define kAntiThermal        @"AntiThermalDim"     // 禁止发热降亮度 / 抑制温控
// 1.5.0 新增：工作日（含调休）闹钟总开关
#define kWorkdayAlarm       @"WorkdayAlarm"
// 1.6.1 新增：节假日数据的下载地址（设置页里选 / 手填）
//   kHolidaySource 是预设编号（jsdelivr / fastly / gcore / github / custom），
//   kHolidayCustomURL 是「自定义」那一项用的模板地址，里面的 {year} 会被换成当年年份。
//   两处都只被设置页与 tbnetd 读写，主程序（桌面/时钟）不关心。
#define kHolidaySource      @"HolidaySource"
#define kHolidayCustomURL   @"HolidayCustomURL"
// 1.9.20 新增：隐藏桌面图标文字
//   只接管 SBIconView 的「要不要显示名字」这一个返回值，不改布局、不写 ivar。
#define kHideIconLabels     @"HideIconLabels"
// 1.9.19 新增：低电量模式
//   kAutoLowPowerMode    锁屏后自动打开低电量模式，解锁后关掉它
//                        （只关「它自己打开的那一次」，用户自己开的不动）
//   kSilenceLowPowerAlert 关掉 20% / 10% 的「低电量」弹窗
#define kAutoLowPowerMode   @"AutoLowPowerMode"
#define kSilenceLowPowerAlert @"SilenceLowPowerAlert"
// ★ 1.4.0：kFloatingDock / kRecentCount 已删除（浮动 Dock 与最近使用图标功能移除）。
//   偏好 plist 里可能还留着旧值，但已经没有任何代码读它们，也不会影响系统。

// ---- 偏好读取 ----
FOUNDATION_EXPORT BOOL TBool(NSString *key);
// 整数偏好（数量类设置用），读不到就返回 fallback。
FOUNDATION_EXPORT NSInteger TBInteger(NSString *key, NSInteger fallback);
FOUNDATION_EXPORT void TBPreferencesInvalidate(void);
FOUNDATION_EXPORT void TBStartObservingPreferences(void);

// 最近一次成功读取偏好走的通道：
//   0=没读到 1=CFPreferences 2=任意用户 3=直读 plist
//   4=跨沙盒通知通道（Safari 正常走这条） 5=沙盒兜底默认值
// 沙盒进程（Safari）专用诊断：0 说明这个进程根本读不到开关。
FOUNDATION_EXPORT int TBPreferencesChannel(void);

// ---- 1.2.3 新增：跨沙盒状态通道 ----
// Safari 是沙盒进程，三条读偏好通道全断（channel=0）。
// 改用 Darwin notify 的 64 位状态：发布方是 tbnetd / 桌面，读取方是 Safari。
// 详见 TBState.h。
FOUNDATION_EXPORT void TBPublishState(void);           // 把当前开关打包发布（能读 plist 的进程才有意义）

// ---- 进程判定 ----
FOUNDATION_EXPORT BOOL TBIsSpringBoard(void);
FOUNDATION_EXPORT BOOL TBIsPreferences(void);
FOUNDATION_EXPORT BOOL TBIsSafari(void);
FOUNDATION_EXPORT BOOL TBIsClockApp(void);

// ---- 安全 hook ----
// 通用安装器：类/方法必须真实存在，参数个数（含 self + _cmd）必须一致，
// 否则直接放弃。Hooks.m 与 HooksClock.m 共用。
FOUNDATION_EXPORT BOOL TBInstallHook(Class cls, const char *selName, unsigned int expectedArgs,
                                     IMP replacement, IMP *original, BOOL asClassMethod);
// 只处理「无参 + 返回布尔」的 getter：存在性、参数个数、返回类型全部校验，
// 不符合就直接放弃并返回 NO。
FOUNDATION_EXPORT BOOL TBHookBOOLGetterEx(Class cls, const char *selName, BOOL asClassMethod, NSString *pref);
// 开关打开时强制返回指定布尔值（不是返回 NO）。
// 用于「必须返回某个固定值」的 getter，例如地址栏的 _allowsReflectedTopHit。
FOUNDATION_EXPORT BOOL TBHookBoolGetterForced(Class cls, const char *selName, BOOL asClassMethod, BOOL forced, NSString *pref);
// 整数 getter：开关打开时强制返回 forced。用于温控等级（thermalLevel → 0）。
FOUNDATION_EXPORT BOOL TBHookIntegerGetterForced(Class cls, const char *selName, BOOL asClassMethod, NSInteger forced, NSString *pref);


// ---- 功能实现 ----
FOUNDATION_EXPORT void TBHandleConnectivityTap(id button, id fallbackTitle);
FOUNDATION_EXPORT void TBDockApplyStyle(UIView *dockView);

// ---- hook 安装入口 ----
FOUNDATION_EXPORT void TBIInstallSpringBoardHooks(void);
FOUNDATION_EXPORT void TBIInstallPreferencesHooks(void);

// 1.10.0：让系统扫到 /var/jb/Library/ControlCenter/Bundles 里的第三方控制中心模块。
// 桌面与设置两个进程都要装（前者绘制控制中心，后者列出「更多控制」）。
FOUNDATION_EXPORT void TBCCInstallHooks(void);
FOUNDATION_EXPORT void TBIInstallSafariHooks(void);
FOUNDATION_EXPORT void TBIInstallThermalHooks(void);

// ---- 1.6.0：工作日（含调休）闹钟 ----
// 1.5.x 的做法是「闹钟名称里写「工作日」，插件偷偷开关这个闹钟」，用户看不见也管不住。
// 1.6.0 改成仿 iOS 27 原生的形态：**时钟 App 的「重复」里多一个「工作日（含调休）」**。
// 分工：
//   · tbnetd（root、无沙盒）联网取国内法定节假日数据，写进下面的缓存文件；
//   · 时钟 App（com.apple.mobiletimer）里的重复选项负责「让用户选」，
//     选完把这个闹钟的 ID 记进 workdayalarms 域（HooksClock.m）；
//   · 桌面（SpringBoard，自带 com.apple.private.mobiletimerd 权限）负责按节假日
//     维护这些闹钟的 repeatSchedule 位掩码 —— 只有它才能跟 mobiletimerd 通信。
// 桌面这一侧不 hook 任何方法，只做「读字典 + 算 7 个日期 + 最多一次 XPC」。
#define TB_HOLIDAY_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.holidays.plist"
// 文件结构（1.6.1 起）：{ year: 2026, updated: 时间戳, count: N,
//   days:  { "2026-01-01": 1(休息)/0(调休上班) },
//   names: { "2026-01-01": "元旦" } }   ← names 只给界面显示，判定逻辑不读它。
// 桌面只读 days；多出来的 names 和别的年份的日期都不会影响它。
#define TB_WORKDAY_STATUS_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.workday.plist"
// ★ 1.6.5：桌面自己维护的「受管闹钟」名单存成普通文件，不走 cfprefsd。
//   原因：桌面写自定义偏好域到底会不会被 cfprefsd 拦住，没有实证；
//   而同一目录下的状态文件是 writeToFile 写的、诊断页读得到 —— 这条是通的。
//   所以名单也用这个方式存，最坏情况也不会「静默丢失」。
#define TB_WORKDAY_IDS_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.workdayids.plist"
// 上一轮读到的「每个闹钟的掩码」快照（id → 掩码）。
// 认领一个闹钟时必须看到它**刚刚**从别的值变成周一至周五，
// 否则用户本来就有「每个工作日」的普通闹钟会被一起接管。
#define TB_WORKDAY_MASKS_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.workdaymasks.plist"
// ★ 1.6.4：标记不再靠两个进程传值，直接放在**闹钟自己身上** —— repeatSchedule
//   的第 20 位（0x100000）。
//
//   1.6.0 ~ 1.6.3 走的是「时钟写 ID 列表 → cfprefsd 自定义域 → 桌面读」。实测
//   这条路是断的：时钟是沙盒进程，它写自定义域只会落进自己的容器，桌面读到的
//   永远是空集合（1.6.3 的诊断里 prefSource = 3、matched = 0），于是「勾了等于
//   没勾」，桌面一个闹钟都没改。
//
//   而 repeatSchedule 是跟闹钟一起存在 mobiletimerd 里的：时钟改了它，桌面从
//   -alarms 读回来就是同一份数据，中间不需要任何沙盒跨越。
//
//   为什么可以用高位：iOS 只读低 7 位（周一 bit0 … 周日 bit6）——重复页的 7 行、
//   列表里「周一 周二…」的摘要、下一次响铃的计算，全部只看 0x7F。高位没有任何
//   代码读，写进去既不改变显示也不影响响铃，却能稳定地把「这个闹钟按工作日排程」
//   这件事存下来。
#define TB_WORKDAY_FLAG          0x100000ULL
#define TBWorkdayHasFlag(m)      (((m) & TB_WORKDAY_FLAG) != 0)

// ★ 1.6.5 兜底：万一 iOS 在保存闹钟时把第 20 位洗掉（还没在真机上证实，
//   但必须先假设它可能发生），桌面改用「时钟刚报过保存 + 某个闹钟的掩码正好
//   变成周一至周五(0x1F)」来认领这个闹钟，认领结果存进桌面自己能写的
//   全局偏好域（ids）。这样即使标记位留不住，功能照样生效。
//   凡是拿掩码比较「有没有变」，都要 & TB_WORKDAY_MASK_ALL，否则每轮都白写。

// 「周一至周五」的掩码：0x1F = bit0~bit4 = 周一~周五。
// （1.6.1 用的是 0x3E，那是按错位的映射算出来的，实际是「周二~周六」。）
#define TB_WORKDAY_MASK_WEEKDAYS 0x1FULL

// iOS 真正会读的 7 位。凡是拿掩码做「有没有变」的比较，都必须先 & 掉高位：
// 标记位（第 20 位）如果被 mobiletimerd 洗掉，带上它去比较就会每轮都判定
// 「变了」，于是每 30 分钟白写一次闹钟。
#define TB_WORKDAY_MASK_ALL      0x7FULL

// 1.6.3 及以前的 ID 列表通道，保留只作兜底（时钟那边仍然会写，读不到也无所谓）。
#define TB_WORKDAY_DOMAIN        @"com.zengyong.ios16toolbox.workdayalarms"
// 时钟 App 点完「工作日（含调休）」立刻让桌面重算一次（不用等 30 分钟心跳）。
#define TB_NOTIFY_WORKDAY_CHANGED @"com.zengyong.ios16toolbox/workdaychanged"

FOUNDATION_EXPORT void TBWorkdayStart(void);          // 桌面启动时调用一次
FOUNDATION_EXPORT void TBWorkdayApplyNow(BOOL force); // 立刻重算并应用
FOUNDATION_EXPORT void TBWorkdayRecordStatus(NSString *todayKey, BOOL todayWorkday,
                                            NSString *targetKey, BOOL targetWorkday,
                                            BOOL alarmOn, NSInteger matched,
                                            NSInteger changed, NSString *note);

// 下面这几个是时钟 App 与桌面共用的：
FOUNDATION_EXPORT BOOL TBWorkdayFeatureEnabled(void);   // 设置里的总开关（读不到按开处理）
FOUNDATION_EXPORT NSArray<NSString *> *TBWorkdayMarkedIDs(void);
FOUNDATION_EXPORT BOOL TBWorkdayAlarmMarked(NSString *alarmID);
FOUNDATION_EXPORT void TBWorkdayMarkAlarm(NSString *alarmID, BOOL marked);
// 未来 7 天里每个 weekday 该不该响的位掩码（周日=bit0 … 周六=bit6）。
// 返回 0 表示未来 7 天全是休息日，调用方要退回「周一至周五 + 临时静音」。
FOUNDATION_EXPORT uint64_t TBWorkdayMaskForNextSevenDays(void);
// 时钟 App 里安装重复选项（HooksClock.m）。
FOUNDATION_EXPORT void TBIInstallClockHooks(void);

// ---- 1.9.20：桌面图标文字 ----
// 开关打开时让 SBIconView 认为「不该显示名字」（只改返回值，不改布局）。
// 从桌面移除掉这一项后，图标恢复系统原样。
