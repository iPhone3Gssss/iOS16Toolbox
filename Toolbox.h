//
//  Toolbox.h  —  iOS16Toolbox 公共头文件
//
//  只放「进程无关」的辅助函数：读取偏好、安全 hook、控制中心按钮识别、
//  Dock 视觉处理、hook 状态记录。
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
#define TB_VERSION_STRING @"1.2.10"

// 设置页要主动发出的两条 Darwin 通知（与 Toolbox.m 里的私有常量同一个名字）
#define TB_NOTIFY_PROBE           @"com.zengyong.ios16toolbox/probe"
#define TB_NOTIFY_RELAUNCH_SAFARI @"com.zengyong.ios16toolbox/relaunchsafari"

// ---- 偏好键（与设置界面一一对应）----
#define kDisableAppLibrary  @"DisableAppLibrary"
#define kHideHomeBar        @"HideHomeBar"
#define kTransparentDock    @"TransparentDock"
#define kFloatingDock       @"FloatingDockStyle"
#define kRealWiFi           @"RealWiFiToggle"
#define kRealBluetooth      @"RealBluetoothToggle"
#define kDisableAutoFill    @"DisableSafariAutoFill"
#define kHideUnknownPart    @"HideUnknownPart"
// 1.0.8 新增
#define kRecentCount        @"RecentAppCount"     // 浮动 Dock 最近使用图标数量（0=关闭 1/2/3=个数）
#define kAntiThermal        @"AntiThermalDim"     // 禁止发热降亮度 / 抑制温控

// ---- 偏好读取 ----
FOUNDATION_EXPORT BOOL TBool(NSString *key);
// 整数偏好（数量类设置用），读不到就返回 fallback。
FOUNDATION_EXPORT NSInteger TBInteger(NSString *key, NSInteger fallback);
FOUNDATION_EXPORT void TBPreferencesInvalidate(void);
FOUNDATION_EXPORT void TBStartObservingPreferences(void);

// ---- 1.2.6 新增：开关判定 resolver ----
// Dock 的实时 getter 内部要判「功能开着吗」。装了这个之后，判定改走
// Hooks.m 里带 0.6 秒快照的版本，避免过渡动画期间开关值抖动。
// 不装（或传 NULL）就退回普通的 TBool()。
FOUNDATION_EXPORT void TBSetPrefGateResolver(BOOL (*resolver)(NSString *key));
// 最近一次成功读取偏好走的通道：
//   0=没读到 1=CFPreferences 2=任意用户 3=直读 plist
//   4=跨沙盒通知通道（Safari 正常走这条） 5=沙盒兜底默认值
// 沙盒进程（Safari）专用诊断：0 说明这个进程根本读不到开关。
FOUNDATION_EXPORT int TBPreferencesChannel(void);

// ---- 1.2.3 新增：跨沙盒状态通道 ----
// Safari 是沙盒进程，三条读偏好通道全断（诊断里 channel=0）。
// 改用 Darwin notify 的 64 位状态：发布方是 tbnetd / 桌面，读取方是 Safari。
// 详见 TBState.h。
FOUNDATION_EXPORT void TBPublishState(void);           // 把当前开关打包发布（能读 plist 的进程才有意义）
FOUNDATION_EXPORT BOOL TBStateChannelValid(void);      // 有没有收到过有效状态（诊断用）

// ---- 进程判定 ----
FOUNDATION_EXPORT BOOL TBIsSpringBoard(void);
FOUNDATION_EXPORT BOOL TBIsPreferences(void);
FOUNDATION_EXPORT BOOL TBIsSafari(void);

// ---- 安全 hook ----
// 只处理「无参 + 返回布尔」的 getter：存在性、参数个数、返回类型全部校验，
// 不符合就直接放弃并返回 NO。
FOUNDATION_EXPORT BOOL TBHookBOOLGetterEx(Class cls, const char *selName, BOOL asClassMethod, NSString *pref);
// 开关打开时强制返回指定布尔值（不是返回 NO）：用于「必须为真」的能力，
// 例如 SBFloatingDockDefaults.recentsEnabled 必须是 YES 才会显示最近使用。
FOUNDATION_EXPORT BOOL TBHookBoolGetterForced(Class cls, const char *selName, BOOL asClassMethod, BOOL forced, NSString *pref);
// 整数 getter：开关打开时强制返回 forced。用于温控等级（thermalLevel → 0）
// 与浮动 Dock 最近使用数量（recentsCount → 2/3）。
FOUNDATION_EXPORT BOOL TBHookIntegerGetterForced(Class cls, const char *selName, BOOL asClassMethod, NSInteger forced, NSString *pref);

// 整数 getter：开关打开时返回「每次调用实时计算」的值。
// 用于浮动 Dock 最近使用数量：2 / 3 之间切换后，桌面下一次重建图标时
// 就会按新数量走，不需要把安装那一刻的数字固化下来。
// provider 为 NULL 时返回 0。
FOUNDATION_EXPORT BOOL TBHookIntegerGetterLive(Class cls, const char *selName,
                                               BOOL asClassMethod,
                                               NSInteger (*provider)(void),
                                               NSString *pref);

// 布尔 getter 的「实时」版本：开关打开时返回 provider() 的当前值。
// 用于 recentsEnabled —— 选「关闭」时必须真的返回 NO，
// 所以不能用「装的那一刻算好」的 Forced 版本。
FOUNDATION_EXPORT BOOL TBHookBoolGetterLive(Class cls, const char *selName,
                                            BOOL asClassMethod,
                                            BOOL (*provider)(void),
                                            NSString *pref);

// ---- 功能实现 ----
FOUNDATION_EXPORT void TBHandleConnectivityTap(id button, id fallbackTitle);
FOUNDATION_EXPORT void TBDockApplyStyle(UIView *dockView);

// ---- hook 安装入口 ----
FOUNDATION_EXPORT void TBIInstallSpringBoardHooks(void);
FOUNDATION_EXPORT void TBIInstallPreferencesHooks(void);
FOUNDATION_EXPORT void TBIInstallSafariHooks(void);
FOUNDATION_EXPORT void TBIInstallThermalHooks(void);

// ---- 诊断：记录本次进程成功挂载了多少 hook ----
FOUNDATION_EXPORT void TBWriteHookStatus(NSString *process, NSInteger attached, NSInteger total);
FOUNDATION_EXPORT NSString *TBHookStatusPath(void);
// Safari 进程里「真的拦住了一次网址补全」的计数（写进同一个状态文件）。
// 设置页把它显示出来：有数字就说明 hook 真的在被系统调用，不是白装。
// Safari 是沙盒进程写不了盘，所以它改发 Darwin 通知，由桌面代为累计写盘。
FOUNDATION_EXPORT void TBNoteSafariBlocked(void);
// 同上，但带上被接管的方法名（写进日志，用于确认「到底哪一个方法被调用了」）。
FOUNDATION_EXPORT void TBNoteSafariBlockedNamed(NSString *name);
// Safari 把「读不读得到开关、走的哪条通道」也报给桌面（沙盒里写不了盘）。
FOUNDATION_EXPORT void TBNoteSafariPrefState(int channel, BOOL on);
// 1.2.3：Safari 分层接管数也走通知（它写不了盘，日志和状态文件都看不见）。
// layer: 0=取数据出口 1=地址栏反射 2=proxy/snapshot 3=关键字扫描
FOUNDATION_EXPORT void TBNoteSafariLayerCount(int layer, NSInteger count);

// ---- 1.2.2 新增：Safari 探针（唯一一种「不依赖写盘」的在场证明）----
// 之前几轮全靠日志判断 Safari 有没有加载插件，而 Safari 是沙盒进程：
// 日志能不能落到盘上本身就不确定，于是「没有日志」既可能是没注入，
// 也可能是注入了但写不进去 —— 两种结论完全相反，却长得一模一样。
// Darwin 通知不受沙盒限制（notify_post 任何 App 都能发），于是做一次往返：
//   设置页点「Safari 探针」→ 广播 probe → 收到 probe 的进程回 alive。
// 桌面负责把「有没有回应」写进主日志（桌面写盘一直是好的）。
FOUNDATION_EXPORT void TBPostSafariProbe(void);       // 任何进程都能发
FOUNDATION_EXPORT void TBAnswerSafariProbe(void);     // 被注入的进程收到 probe 后调用
// Safari 装完 hook 后把「装了几项」报给桌面：0 项说明类名又对不上，
// 不是开关的问题。
FOUNDATION_EXPORT void TBNoteSafariHookCount(NSInteger count);

// ---- 诊断日志 ----
// 追加一行日志。所有进程共用同一份文本日志：
//   · 桌面 / 设置 / 后台服务 → /var/mobile/Library/Preferences/com.zengyong.ios16toolbox.log
//   · Safari（沙盒）→ 先试上面那个路径；被沙盒拒了就退到自己的 tmp 目录
//     （由 tbnetd 以 root 身份转发到 ...toolbox.safari.log，设置页才能读到）。
// 任何一步失败都只忽略，绝不影响主功能。
FOUNDATION_EXPORT void TBLog(NSString *tag, NSString *format, ...) NS_FORMAT_FUNCTION(2, 3);
// 同一 key 在 interval 秒内只记一次（hook 级追踪用，避免刷屏）。
FOUNDATION_EXPORT void TBLogThrottled(NSString *tag, NSString *key, double interval,
                                      NSString *format, ...) NS_FORMAT_FUNCTION(4, 5);
FOUNDATION_EXPORT NSString *TBLogPath(void);
FOUNDATION_EXPORT NSString *TBSafariRelayLogPath(void);
FOUNDATION_EXPORT NSString *TBProcessName(void);
