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
#define TB_VERSION_STRING @"1.9.17"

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
// 1.8.0 新增：日志总开关（默认开）。
//   关掉之后 TBLog / TBLogThrottled 直接返回，一个字节都不写；
//   Safari 的探针计数也不再往桌面报（那是每次开 Safari 几十条通知 + 几十次写盘的开销）。
//   「插件状态」不受影响：它来自 TBWriteHookStatus，只在进程启动时写一次。
#define kEnableLogging      @"EnableLogging"
// ★ 1.9.0：仿 iPad 悬浮 Dock（独立自绘实现，默认关闭）。
//   kFloatingDock        总开关
//   kFloatingDockRecents 分隔线右侧显示几个最近应用（1~3，默认 3）
//   注意：这两个键只有桌面与设置页读，不参与跨沙盒状态通道。
#define kFloatingDock        @"FloatingDock"
#define kFloatingDockRecents @"FloatingDockRecents"
// ★ 1.9.6：改用「系统自带的 iPad 浮动 Dock」（实验，默认关闭）。
//   与 kFloatingDock 互斥：两个都开时本开关优先，自绘那套不挂载。
//   实现只有两条「返回 BOOL 的 getter」，不接管手势、不写 ivar、不碰排版。
#define kSystemFloatingDock  @"SystemFloatingDock"
// ★ 1.9.14：系统版「回桌面闪一下 / 飞一下」的修法（默认关）。
//   kFixDockDeferShow 侧边形态期间压成透明：手势之后 1.1 秒内做 17 次采样，
//                     只要看到 Dock 本体是「iPad 左侧竖排」就把它的 alpha 写 0；
//                     一变回底部横条立刻恢复，1.10 秒还没恢复则无条件恢复。
//                     竖屏回桌面：17 次采样全是底部横条，一次都不动。
//   1.9.13 的两个开关（FixDockSnap 改几何 / FixDockDeferShow 压 setHidden:）已作废：
//   两份真机日志证明那两个 hook 从未被调用过，画面与 1.9.12 完全一致。
// ★ 1.9.15：只补取证 —— 1.9.14 回传的日志里 dock 一行都没有，分不清「开关没开」
//   和「闸门没被调用」。现在手势 getter 里会无条件留一条 60 秒一次的
//   「上滑判定到达（系统版=? 修法=?）」，启动 4 秒后还会写一次「系统浮动 Dock 自检」；
//   诊断报告也新增了「悬浮 Dock」一节直接列出三个开关值。
// ★ 1.9.16：判据修正。1.9.15 命中的是 1pt 宽的装饰细条（UIView{194,9,1,38}），
//   不是 Dock 本体，于是竖屏回桌面也会触发，Dock 被白白藏 1.07 秒。
//   现在要求「类名是 *FloatingDockView」且「高 > 宽 × 2」两条同时成立。
// ★ 1.9.17：藏窗口这条路被两次实测否掉 —— 1.9.15 第 4 轮把窗口藏了 1.05 秒，
//   SBFloatingDockView 就在 {0,0,115,844} 一动不动地停了一秒，放出来才归位；
//   而 1.9.16 两轮什么都不藏，竖排只活 0.12 秒（可见部分 50~80ms）。
//   结论：窗口 hidden 会冻住系统的归位流程。现在只压 Dock 本体的 alpha，
//   不参与 layout、不参与转场编排。另外手势那一刻 Dock 一定还是底部横条
//   （竖排 12ms 后才出现），所以也不能在那时就判断形态 —— 改成采样。
#define kFixDockDeferShow    @"FixDockDeferShow"
//   偏好 plist 里可能还留着 FixDockSnap 的旧值，但已经没有任何代码读它。
// ★ 1.4.0：kFloatingDock / kRecentCount 已删除（浮动 Dock 与最近使用图标功能移除）。
//   偏好 plist 里可能还留着旧值，但已经没有任何代码读它们，也不会影响系统。
//   ↑ 1.9.0 重新启用了新的键名（FloatingDock / FloatingDockRecents），语义与旧键不同：
//     旧键控制的是「改系统 suggestions 容量」，新键控制的是「挂一套自绘的 Dock」。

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
// Safari 是沙盒进程，三条读偏好通道全断（诊断里 channel=0）。
// 改用 Darwin notify 的 64 位状态：发布方是 tbnetd / 桌面，读取方是 Safari。
// 详见 TBState.h。
FOUNDATION_EXPORT void TBPublishState(void);           // 把当前开关打包发布（能读 plist 的进程才有意义）
FOUNDATION_EXPORT BOOL TBStateChannelValid(void);      // 有没有收到过有效状态（诊断用）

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
FOUNDATION_EXPORT void TBIInstallSafariHooks(void);
FOUNDATION_EXPORT void TBIInstallThermalHooks(void);

// ---- 1.9.0：仿 iPad 悬浮 Dock（独立实现，见 dock/ 目录）----
// 三个入口都在 dock/TBDockCoordinator.h 里声明，这里转一次，
// 让 Hooks.m 不必额外包含子目录头文件。
FOUNDATION_EXPORT void TBFloatingDockStart(void);
FOUNDATION_EXPORT void TBFloatingDockDockViewAttached(UIView *dockView);
FOUNDATION_EXPORT void TBFloatingDockPreferencesChanged(void);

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
// Safari 装完 hook 后把「装了几项」报给桌面：0 项说明类名又对不上，不是开关的问题。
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
// 日志总开关（1.8.0）。返回 NO 时上面两个函数直接丢弃、Safari 探针也不再上报。
// 结果在进程内缓存，收到开关变更通知时失效重读 —— 切换后立刻生效，不用注销。
FOUNDATION_EXPORT BOOL TBLoggingEnabled(void);
FOUNDATION_EXPORT void TBLoggingInvalidate(void);
FOUNDATION_EXPORT NSString *TBLogPath(void);
FOUNDATION_EXPORT NSString *TBSafariRelayLogPath(void);
FOUNDATION_EXPORT NSString *TBProcessName(void);
