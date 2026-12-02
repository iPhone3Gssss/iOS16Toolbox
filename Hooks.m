//
//  Hooks.m
//
//  所有 hook 都用手写 C 函数 + class_replaceMethod 完成，不使用 Logos / substrate。
//  这样做的好处：
//  1. 不链接 CydiaSubstrate，插件只依赖系统库，Dopamine 上不会因为找不到
//     substrate 兼容层而「装了没反应」；
//  2. 每个方法在挂载前都检查「类是否存在、方法是否存在」，不存在就跳过，
//     绝不会凭空往系统类里加一个方法（这正是很多插件进安全模式的根源）；
//  3. 每个 hook 都会保存原始 IMP，开关关闭时原样回落，行为可逆。
//

#import "Toolbox.h"

#import <IOKit/IOKitLib.h>
#include <math.h>
#include <string.h>

#pragma mark - 通用安装器

// expectedArgs == 0 表示不校验参数个数；否则必须严格一致
// （例如 buttonTapped: 必须是 self + _cmd + 1 个参数）。
BOOL TBInstallHook(Class cls,
                          const char *selName,
                          unsigned int expectedArgs,
                          IMP replacement,
                          IMP *original,
                          BOOL asClassMethod) {
    if (!cls || !selName || !replacement || !original) return NO;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return NO;

    Method method = class_getInstanceMethod(target, sel);
    if (!method) return NO;                       // 方法不存在 → 直接放弃

    if (expectedArgs > 0 && method_getNumberOfArguments(method) != expectedArgs) return NO;

    IMP originalIMP = class_getMethodImplementation(target, sel);
    if (!originalIMP) return NO;
    if (originalIMP == replacement) return NO;    // 已经装过：避免重复挂载导致自我递归

    class_replaceMethod(target, sel, replacement, method_getTypeEncoding(method));
    *original = originalIMP;
    return YES;
}

#pragma mark - 资源库

static BOOL (*tb_orig_isAppLibraryAllowed)(id, SEL);
static BOOL tb_isAppLibraryAllowed(id self, SEL _cmd) {
    if (TBool(kDisableAppLibrary)) return NO;
    return tb_orig_isAppLibraryAllowed ? tb_orig_isAppLibraryAllowed(self, _cmd) : NO;
}

static BOOL (*tb_orig_isAppLibrarySupported)(id, SEL);
static BOOL tb_isAppLibrarySupported(id self, SEL _cmd) {
    if (TBool(kDisableAppLibrary)) return NO;
    return tb_orig_isAppLibrarySupported ? tb_orig_isAppLibrarySupported(self, _cmd) : NO;
}

static id (*tb_orig_trailingCustomViewController)(id, SEL);
static id tb_trailingCustomViewController(id self, SEL _cmd) {
    if (TBool(kDisableAppLibrary)) return nil;
    return tb_orig_trailingCustomViewController ? tb_orig_trailingCustomViewController(self, _cmd) : nil;
}

static id (*tb_orig_trailingCustomView)(id, SEL);
static id tb_trailingCustomView(id self, SEL _cmd) {
    if (TBool(kDisableAppLibrary)) return nil;
    return tb_orig_trailingCustomView ? tb_orig_trailingCustomView(self, _cmd) : nil;
}

#pragma mark - 底部手势横条

// 用「视图自己的标记」记录是不是我们把它隐藏了（不能用全局变量：
// 桌面上可能同时存在多个手势横条视图，全局变量会互相覆盖）。
static const void *kTBHomeBarHiddenKey = &kTBHomeBarHiddenKey;

static void (*tb_orig_homeGrabberSetAlpha)(id, SEL, CGFloat);
static void tb_homeGrabberSetAlpha(id self, SEL _cmd, CGFloat alpha) {
    BOOL hide = TBool(kHideHomeBar);
    CGFloat finalAlpha = hide ? 0.0 : alpha;
    if (tb_orig_homeGrabberSetAlpha) tb_orig_homeGrabberSetAlpha(self, _cmd, finalAlpha);
    objc_setAssociatedObject(self, kTBHomeBarHiddenKey, hide ? @YES : nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static void (*tb_orig_homeGrabberLayout)(id, SEL);
static void tb_homeGrabberLayout(id self, SEL _cmd) {
    if (tb_orig_homeGrabberLayout) tb_orig_homeGrabberLayout(self, _cmd);
    @try {
        UIView *view = (UIView *)self;
        if (TBool(kHideHomeBar)) {
            view.alpha = 0.0;
            objc_setAssociatedObject(self, kTBHomeBarHiddenKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        } else if (objc_getAssociatedObject(self, kTBHomeBarHiddenKey)) {
            // 只在「关闭开关」的那一次还原，之后完全交还给系统。
            view.alpha = 1.0;
            objc_setAssociatedObject(self, kTBHomeBarHiddenKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark - Dock

// 1.9.9 起的只读取证（定义在「系统自带的 iPad 浮动 Dock」那一段里）。
// 1.9.11 把入口改名成 TBDockProbeArm，多带一个「这次是被谁引爆的」参数 ——
// 两份真机日志（1.9.9 / 1.9.10）都只拍到注销后的静止态，必须先看清引爆点到底有没有到。
static void TBDockProbeArm(NSString *why);
static void TBDockStartProbeObserver(void);
// 1.9.17：侧边形态透明压制（定义在「系统自带的 iPad 浮动 Dock」那一段里）。
static void TBDockSideGateArm(NSString *why);

// ---- 透明 Dock：只在「挂载到窗口」时应用，绝不挂在排版回调里 ----
//
// ★ 1.4.0：只剩这一条路径 —— 普通 Dock（SBDockView）挂载到窗口时应用一次，
//   用户拨开关时由 TBRefreshSpringBoardVisuals 再走一遍。
//
//   1.2.5 ~ 1.2.15 曾长期 hook -layoutSubviews，在系统排版回调里同步改
//   backgroundView.hidden。八轮真机日志证明：只要我们在这个回调里改任何
//   视图状态，就会让那次布局失效、系统再跑一遍 —— 这正是「同一次过渡里
//   摆两遍图标」的可能来源。所以这条 hook 已彻底删除，且不再加回来。
//
//   -didMoveToWindow 只在视图挂载到窗口时调用一次（不是排版热路径），
//   作用是把「用户关掉透明 Dock」后该还原的背景 / 高亮还原回来。
static void (*tb_orig_dockDidMoveToWindow)(id, SEL);
static void tb_dockDidMoveToWindow(id self, SEL _cmd) {
    if (tb_orig_dockDidMoveToWindow) tb_orig_dockDidMoveToWindow(self, _cmd);
    @try {
        TBDockApplyStyle((UIView *)self);
    } @catch (__unused NSException *e) {}
    @try {
        // ★ 1.9.0：悬浮 Dock 的挂载时机。
        //   只借用这一条已经存在的「挂到窗口」回调 —— 它不在排版链上，
        //   每个 Dock 视图生命周期里只触发一两次，而且我们自己不再新增任何系统 hook。
        //   开关关着时这个调用会立刻返回，什么都不做。
        TBFloatingDockDockViewAttached((UIView *)self);
    } @catch (__unused NSException *e) {}
    @try {
        // ★ 1.9.9：只在「改用系统自带 iPad Dock」开着时取证。
        //   Dock 重新挂到窗口的那一刻，正是「App 回桌面」的转场开始，
        //   错位就发生在接下来的 1 秒里。只读 frame，不改任何状态。
        //   ★ 1.9.11：这条只在「普通 Dock（SBDockView）」上会走；
        //     开了系统浮动 Dock 之后 SBDockView 根本不存在（真机证据：
        //     取证日志里 命中=4 全是 SBFloatingDock*，没有 SBDockView），
        //     所以主力引爆点改挂到手势判定上，见 tb_floatingDockGesturePossible。
        if (TBool(kSystemFloatingDock)) {
            TBDockStartProbeObserver();
            TBDockProbeArm(@"Dock 重新挂载");
        }
    } @catch (__unused NSException *e) {}
}

// ★ 1.4.0：**「iPad 风格浮动 Dock」与「最近使用图标」整个功能已移除。**
//
//   1.2.0 ~ 1.3.0 一共十一版都在修「横屏回桌面时最近使用图标错位一下」，
//   把系统排版链、模型容量、视图槽位、集合、动画、间距、几何全部试过一遍，
//   结论是这条路在 iOS 16.6.1 上没有可控的收敛点。用户决定放弃该功能。
//
//   当时这里因此一条相关 hook 都不再保留，也没有数量快照、ivar 写入、几何采样。
//
//   ★ 1.9.6 起的更正：那次放弃的结论「iPhone 上没有这条链路」是错的。
//     链路存在，只是被两个能力位关掉（见下面一段）。1.9.6 重新以「只翻能力位」
//     的方式接回来，1.9.8 起数量改用视图的实时 getter，不再重建任何对象。
//     与 1.2.x 的区别就在这一点：**不写 ivar、不 hook 排版链、不重建视图**。
//
//   仍然保留的是「透明 Dock」——它只作用于普通 Dock（SBDockView），
//   见下面一段与 TBDockApplyStyle。

#pragma mark - 系统自带的 iPad 浮动 Dock（1.9.6 实验）

// 思路：**不接管手势、不写 ivar、不动排版**，只翻系统自己的能力位，
// 让系统自己那套「iPad Dock（App 内从底部上滑浮出）」跑起来。
//
// ★ 依据（可查证的源码，不是推测）：
//   github.com/nahtedetihw/FloatingDockXVI 的 Tweak.xm，iOS 16 分支上用的就是：
//     %hook SBFloatingDockController
//       + (BOOL)isFloatingDockSupported { return YES; }
//     %hook SBFluidSwitcherViewController
//       - (BOOL)isFloatingDockGesturePossible { ... return YES / NO; }
//   前者是「iPhone 支不支持浮动 Dock」的总能力位；
//   后者才是 iOS 16 上「上滑能不能把 Dock 叫出来」的闸门。
//   两个都翻才有效 —— 只翻前一个是 1.4.0 之前那批版本没做到位的地方。
//
// ★ 为什么这样是安全的（对照 1.2.x 的两次安全模式）：
//   · 两条都是「无参 + 返回 BOOL」的 getter，不改任何视图、不写任何 ivar；
//   · 安装前校验：类存在、方法存在、参数个数 == 2、返回类型是 c/B/b，
//     任何一项不符就直接放弃，绝不往系统类里加方法；
//   · 开关关着时原样转调系统实现 —— 拨回去立刻恢复原生行为，不需要注销；
//   · 不碰 suggestions 的容量 / 槽位 / init，也就是当年真正把桌面搞崩的那一层。
//
// ★ 已知代价（如实写在这里）：打开后 Dock 由系统管，我们那条自绘胶囊必须让位
//   （见 TBDockRuntime.m 的互斥），且「最近使用」会按系统默认来。切换后可能需要注销一次。

// ★ 为什么这里要缓存：-isFloatingDockGesturePossible 会在手势判定里被高频查询
//   （一次上滑可能几十到上百次），而 TBool() 每次都要读一遍 plist。
//   在手势热路径上读盘会掉帧，所以最多每 0.5 秒读一次；
//   关掉开关后 0.5 秒内也会自动回到系统原值，不需要注销。
static BOOL TBSystemFloatingDockOn(void) {
    static BOOL cached = NO;
    static CFAbsoluteTime cachedAt = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cachedAt > 0 && (now - cachedAt) < 0.5) return cached;
    cached = TBool(kSystemFloatingDock);
    cachedAt = now;
    return cached;
}

static BOOL (*tb_orig_systemFloatingDockSupported)(id, SEL);
static BOOL tb_systemFloatingDockSupported(id self, SEL _cmd) {
    if (TBSystemFloatingDockOn()) return YES;
    return tb_orig_systemFloatingDockSupported ? tb_orig_systemFloatingDockSupported(self, _cmd) : NO;
}

// ★ 1.9.11：把「取证」挂到这条 getter 上。
//   两份真机日志（1.9.9 的 07:17、1.9.10 的 07:56）里，采到的帧全都停在
//   「SpringBoard 启动后 2 秒」这一个时刻，之后一条都没有 —— 说明
//   UIApplicationDidBecomeActive / UISceneDidActivate 在 App 回桌面时**根本不发**
//   （SpringBoard 的 UIApplication 状态与普通 App 不同）。
//   而上滑呼出 Dock 的手势判定一定会查这条 getter，**在转场之前**，
//   这是唯一能在正确的时刻拍到那几帧的位置。
//   这里只多一次函数调用（内部自带 1.5 秒节流 + 轮数上限），不改返回值以外的任何东西。
static BOOL (*tb_orig_floatingDockGesturePossible)(id, SEL);
static BOOL tb_floatingDockGesturePossible(id self, SEL _cmd) {
    // ★ 1.9.15：这条调用挪到开关判断**外面**。
    //   1.9.14 把它放在 if 里面，于是「开关关着」时它连一行都不会写 ——
    //   而 1.9.14 回传的日志恰恰一行 dock 记录都没有，无法判断是
    //   ① getter 根本没被调用，还是 ② 开关没开所以什么都没做。
    //   TBDockSideGateArm 内部自己判开关（关着时只留一条 60 秒一次的低频到达记录），
    //   所以这一步只多一次时间比较，不改返回值、不改任何状态。
    TBDockSideGateArm(@"上滑判定");
    if (TBSystemFloatingDockOn()) {
        TBDockProbeArm(@"上滑判定");
        return YES;
    }
    return tb_orig_floatingDockGesturePossible ? tb_orig_floatingDockGesturePossible(self, _cmd) : NO;
}

// ---- 1.9.7 / 1.9.8：最近使用（1 / 2 / 3 个） ----
//
// ★ 1.9.6 的「最近应用数量」为什么不起作用：
//   那一行只写偏好 FloatingDockRecents，而读它的只有自绘 Dock；
//   系统 Dock 打开后自绘那套被互斥关掉，于是系统完全按自己的默认值走。
//
// ★ 1.9.7 改了数量，但引入了新的不一致（1.9.8 修正的就是这条）：
//   1.9.7 用「模型 getter 改数 + 视图 init 注入槽位」两条路。
//   但 SpringBoard 的浮动 Dock 在 hook 装好之前就已经创建好了，
//   init 永远不会为这个活着的实例再跑一次 —— 于是：
//     模型只给 1 个条目，视图仍然按系统默认（3 个槽）排版；
//   胶囊底板的宽度按 3 个槽算，右边留一大片空白；
//   关 App 回桌面时那个图标要飞进的槽位框对不上，看着就是「错位一下」。
//
//   可靠依据（同为浮动 Dock 的开源实现 tomaszpoliszuk/DockController）：
//   它在这一层 hook 的是 -[SBFloatingDockSuggestionsViewController maxNumberOfIcons]
//   —— 一个无参 getter，让「已经存在的视图」当场换容量，而不是重建对象。
//
// ★ 1.9.8 的做法：
//   · 视图侧改 hook 实时 getter maxNumberOfIcons（不再注入 init）；
//   · 模型侧保留 maxSuggestions；
//   · **两边都装成功才允许改数量**（gTBRecentsCountLive），
//     任一没装上就一律返回系统原值 —— 从结构上保证「模型 N 个、视图 M 个槽」不再出现；
//   · 两条都是无参 getter：不写 ivar、不调 reload、不碰排版链、不重建视图。
//   · 原来那两个 init 注入已删除：它们对活着的实例无效，却会改掉
//     与 App 切换器共用的同一个类的容量，是纯风险。

// 数量与开关都读同一份偏好；缓存 0.5 秒，理由同上（这些会在布局时被连续查询）。
static NSInteger TBSystemDockRecentsCount(void) {
    static NSInteger cached = 3;
    static CFAbsoluteTime cachedAt = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cachedAt > 0 && (now - cachedAt) < 0.5) return cached;
    NSInteger n = TBInteger(kFloatingDockRecents, 3);
    if (n < 1) n = 1;
    if (n > 3) n = 3;
    cached = n;
    cachedAt = now;
    return cached;
}

static BOOL (*tb_orig_recentsEnabled)(id, SEL);
static BOOL tb_recentsEnabled(id self, SEL _cmd) {
    if (TBSystemFloatingDockOn()) return YES;
    return tb_orig_recentsEnabled ? tb_orig_recentsEnabled(self, _cmd) : NO;
}

static void (*tb_orig_setRecentsEnabled)(id, SEL, BOOL);
static void tb_setRecentsEnabled(id self, SEL _cmd, BOOL value) {
    // 系统启动时会按「iPhone 不支持」把它设成 NO，那之后只改 getter 是没用的，
    // 必须让写入值也保持一致（照 FloatingDockXVI 的 %orig(YES)）。
    if (!TBSystemFloatingDockOn()) {
        if (tb_orig_setRecentsEnabled) tb_orig_setRecentsEnabled(self, _cmd, value);
        return;
    }
    if (!tb_orig_setRecentsEnabled) return;

    // ★ 1.9.12：开关开着时，如果库里已经是 YES，就**不转调**。
    //   依据是 1.9.11 的 8 轮帧数据：整个「回桌面」过程里横向一格都没动，
    //   只有纵向在上浮回弹（模型层冲到 751、落点 767）。同一个值被反复写，
    //   是唯一还可能让系统在动画中途再排一次版的入口 —— 这里直接把它堵掉。
    //   读当前值用**原始 getter**（tb_orig_recentsEnabled），不会回到我们自己。
    if (tb_orig_recentsEnabled) {
        BOOL current = tb_orig_recentsEnabled(self, sel_registerName("recentsEnabled"));
        if (current) return;                  // 已经是想要的値，再写只会多一次排版
    }
    tb_orig_setRecentsEnabled(self, _cmd, YES);
}

// ★ 1.9.9：数量控制整段停用（当时的判断）。
//
//   1.9.8 的真机日志给了确定结论：
//     `SBFloatingDockSuggestionsViewController 上没有 maxNumberOfIcons（视图容量），跳过`
//     → TBInstallMethodGuarded 返回 NO → gTBRecentsCountLive = NO
//     → 两条 getter 都原样转调系统实现，数量完全走系统默认值。
//
//   而用户在这个状态下**仍然错位**。所以 1.9.9 判定：
//     ① `maxNumberOfIcons` 在 16.6.1 上确实不存在（DockController 里那条
//        针对的是别的系统版本或别的类）；
//     ② 错位与「改数量」无关，1.9.7 里那个「模型 1 个、视图 3 个槽」的推断是错的。
//   于是 1.9.9 只做只读取证，把真机上的真实方法名写进日志。
//
// ★ 1.9.10：真名拿到了 —— 真机日志原文（2026-12-02 07:17）：
//     `取证方法 SBFloatingDockSuggestionsViewController：… numberOfRecents(2)Q …`
//     `取证方法 SBFloatingDockSuggestionsModel：… maxSuggestions(2)Q …`
//   即：视图侧的容量方法叫 `numberOfRecents`（无参、返回 unsigned long long），
//   不是 DockController 里那个 maxNumberOfIcons。模型侧 `maxSuggestions` 存在且签名一致
//   （1.9.8 装上的就是它）。
//
//   所以第二件事可以确定地做了：**两条 getter 同时接管，数量才改**。
//   硬约束与 1.9.8 相同 —— 两条都装成功才启用（gTBSystemDockCountLive），
//   任一没装上一律返回系统原值，绝不出现「模型 N 个、视图 M 个槽」。
//   与 1.2.x 的区别：**只读 getter，不写 ivar、不注入 init、不调 reload、不碰排版**。
//
//   为什么数值「整进程固定」：1.2.13 的教训是「容量说小、列表里还有 cell」时
//   会留下孤儿图标甚至崩溃。这里第一次读到的值就锁死，改设置后需注销一次才换 ——
//   宁可让用户多注销一次，也不制造「运行中缩小槽位」这个已知危险动作。

// 0 = 未启用。非 0 时两条 getter 都返回它。
static unsigned long long gTBSystemDockRecentsFixed = 0;
static BOOL gTBSystemDockCountLive = NO;

static unsigned long long (*tb_orig_viewNumberOfRecents)(id, SEL);
static unsigned long long tb_viewNumberOfRecents(id self, SEL _cmd) {
    if (gTBSystemDockCountLive && gTBSystemDockRecentsFixed > 0 && TBSystemFloatingDockOn()) {
        return gTBSystemDockRecentsFixed;
    }
    return tb_orig_viewNumberOfRecents ? tb_orig_viewNumberOfRecents(self, _cmd) : 0;
}

static unsigned long long (*tb_orig_modelMaxSuggestions)(id, SEL);
static unsigned long long tb_modelMaxSuggestions(id self, SEL _cmd) {
    if (gTBSystemDockCountLive && gTBSystemDockRecentsFixed > 0 && TBSystemFloatingDockOn()) {
        return gTBSystemDockRecentsFixed;
    }
    return tb_orig_modelMaxSuggestions ? tb_orig_modelMaxSuggestions(self, _cmd) : 0;
}

// ---- 1.9.14 起：侧边形态的修法（默认关，只在系统版开着时才有意义） ----
//
// ★ 症状的真机证据（1.9.12 日志 2026-12-02 08:20，两轮 18 帧，摘录）：
//   +0.00s  容器 {-134, 0, 115, 844}（hidden）· platter {-113,135,94,574}
//           7 个图标竖排在 y = 152/229/306/383/478/555/632（步长 77）
//   +0.05s  容器 {-2, 0, 115, 844}（已可见）· platter {-2,135,94,574}
//           → **屏幕左边缘先出现一条竖直的 Dock**，这是「错位」的第一段
//   +0.12s  容器直接变成 {0,767,390,77}（底部横条），但呈现层落后：
//           Δ0,-477（容器）/ Δ108,0（platter）/ Δ18（每个图标）
//           → **整条 Dock 从左侧竖排位置飞到底部**，这是第二段
//   +0.45s 之后完全正确（Δ 归零），两轮落点与最高点一致。
//
//   由此可以确定三件事：
//     ① 横向布局与最终位置都是对的，不用再改布局；
//     ② 错的是这 0.2 秒里「Dock 先以 iPad 左侧竖排形态出现、再变形到底部」这个过程；
//     ③ 不是单个图标飞错 —— 是**整体**先竖着闪一下再飞（图标 Δ 只有 18，容器 Δ 是 477）。
//
// ★ 1.9.15 / 1.9.16 两次实测，把「藏窗口」这条路彻底否掉（两份日志都还在）：
//
//   1.9.15 第 4 轮（09:09:01，横屏回桌面）：窗口从 +0.00s 一直藏到 1.05s 强制放出，
//     而 SBFloatingDockView 在这整整 1 秒里**一字不差地停在 {0,0,115,844}**
//     （+0.12 / +0.20 / +0.30 / +0.45 / +0.65 / +0.95 六帧全同），
//     强制放出后到 +1.40s 才变成 {0,767,390,77}。
//     → 藏窗口把系统「换成底部横条」这一步**冻住了**：藏得越久，露馅越久。
//       「藏起来」恰恰是让错位变得明显 1 秒的原因。
//
//   1.9.16 两轮（09:19:58 / 09:20:03，判据已改对、一次都没来得及藏）：
//     +0.00s {-134,0,115,844}（系统自己 hidden）→ +0.05s {-7,0,115,844} 可见
//     → +0.12s 已经是 {0,767,390,77} 底部横条。
//     → 真实可见的错位只有 50~80ms；1.9.15 里那 1 秒是我们自己造的。
//
//   两轮时序完全一致，还暴露了第二个错误：**手势那一刻 Dock 还是 {0,856,390,77}
//   的底部横条，竖排要等 12ms 之后才出现**。所以「在手势那一刻判断是不是竖排」
//   必然判成「不是，不动」—— 1.9.16 的两轮日志里就是这样，一行「命中」都没有。
//
// ★ 1.9.17：第五条路 —— **不藏窗口、不改几何、不碰布局，只把 Dock 本体的 alpha 压成 0**。
//   · alpha 只影响绘制，不参与 layout、不参与转场编排（窗口 hidden 会参与，这就是 1.9.15
//     那种「冻住」的来源），所以系统该 0.12 秒归位还是 0.12 秒归位。
//   · 系统全程没动过 alpha（所有帧都是 a1.00，只有 hidden 在变），所以这个值不会被它覆盖；
//     反过来说，恢复的责任全在我们身上 —— 所以有下面 1.10 秒的兜底。
//   · 触发方式也换掉：手势那一刻不再判断「是不是竖排」，改为串起一串一次性采样，
//     任一次看到竖排就压住；一变成底部横条立刻恢复；1.10 秒还没恢复则无条件恢复并记一行。
//     竖屏那条路 17 次采样全部只看到底部横条 → 一次都不动，与 1.9.12 完全一致。
static unsigned int gTBDockSideGateGen = 0;
static BOOL gTBDockSideGateActive = NO;
static CFAbsoluteTime gTBDockSideGateLastAt = 0;
static NSInteger gTBDockSideGateLogs = 0;
static CFAbsoluteTime gTBDockSideGateNoteAt = 0;   // 「没找到窗口」这类说明的节流（5 秒）
static CFAbsoluteTime gTBDockSideGateHitAt = 0;    // 「到达」证据的节流（1.9.15，60 秒）

// 被我们压成透明的那个 Dock 本体。弱引用：万一系统换了新视图，这里自动变 nil，
// 后面就不会去改一个已经不在屏幕上的对象。
static __weak UIView *gTBDockSideQuietView = nil;
static CGFloat gTBDockSideQuietAlpha = 1.0;

// 开关：系统版 + 这条修法都开着才动手（0.5 秒缓存 —— 这个判断在手势热路径上）。
static BOOL TBDockSideGateWanted(void) {
    static BOOL cached = NO;
    static CFAbsoluteTime cachedAt = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cachedAt > 0 && (now - cachedAt) < 0.5) return cached;
    cached = (TBSystemFloatingDockOn() && TBool(kFixDockDeferShow));
    cachedAt = now;
    return cached;
}

// ---- 1.9.16：只认 Dock 本体，不再拿「任意一个竖细条子视图」当判据 ----
//
// 1.9.15 的真机日志把误判拍得很清楚（2026-12-02 09:08~09:09）：
//   09:08:57.916  侧边修法[上滑判定]：命中 UIView{194,9,1,38}，先把 Dock 窗口藏起来
//   09:09:01.931  侧边修法：仍是竖排 UIView{325,16,1,62}，再等 0.29 秒
// 命中的都是 1pt 宽的装饰细条（1×38 / 1×62），一次都没碰到 Dock 本体。
// 1.9.15 的判据只有「高 > 宽×2 且宽 < 200」，1×38、1×62 全部满足 ——
// 于是**竖屏回桌面也会命中**：第 3 轮 Dock 明明是 {0,856,390,77} 的底部横条，
// 窗口却被白白藏了 1.07 秒（57.916 → 58.991），用户看到的就是「Dock 不见了又冒出来」。
//
// 真机几何（同一份日志，全部是 SBFloatingDockView 本体）：
//   竖排 {-134,0,115,844} / {0,0,115,844} → 844 > 115×2，命中
//   底部 {0,767,390,77} / {0,856,390,77}  → 77 < 390×2，不命中
// 所以判据必须两条同时成立：类名是 *FloatingDockView，且 高 > 宽 × 2。
// 用类名而不是「容器」，是因为 Dock 窗口是 {0,0,390,844}（全屏），窗口本身没有形态可言。
static BOOL TBDockViewIsSideShapedDock(UIView *view) {
    if (!view) return NO;
    NSString *cls = NSStringFromClass(object_getClass(view));
    if (![cls hasSuffix:@"FloatingDockView"]) return NO;
    CGRect rect = view.frame;
    if (rect.size.width <= 0.0 || rect.size.height <= 0.0) return NO;
    return rect.size.height > rect.size.width * 2.0;
}

// 当前所有窗口（与取证那段同一套枚举方式，不新增任何系统调用）。
static NSArray<UIWindow *> *TBDockAllWindows(void) {
    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window) [windows addObject:window];
            }
        }
    } @catch (__unused NSException *e) {}
    return windows;
}

// 在 Dock 窗口的子树里找 Dock 本体、且它此刻是竖排。深度与节点预算都卡死，
// 这是一次性调用（只在采样那几次走一下），不是周期遍历。
static UIView *TBDockFindSideShaped(UIView *view, NSInteger depth, NSInteger *budget) {
    if (!view || depth > 9 || *budget <= 0) return nil;
    (*budget)--;
    if (TBDockViewIsSideShapedDock(view)) {
        return view;
    }
    for (UIView *sub in view.subviews) {
        UIView *hit = TBDockFindSideShaped(sub, depth + 1, budget);
        if (hit) return hit;
    }
    return nil;
}

// 压住：只写 alpha，不动 frame、不动 hidden、不动 layer、不碰窗口。
// 这是整条修法里唯一会写系统对象的地方，所以处处 @try。
static void TBDockSideQuietApply(UIView *view) {
    if (!view) return;
    @try {
        if (!gTBDockSideQuietView) {
            gTBDockSideQuietAlpha = view.alpha;
            if (gTBDockSideQuietAlpha <= 0.01) gTBDockSideQuietAlpha = 1.0;
        }
        gTBDockSideQuietView = view;
        if (view.alpha != 0.0) view.alpha = 0.0;
    } @catch (__unused NSException *e) {}
}

// 恢复：还原成第一次动手时记下的透明度（真机上恒为 1.00）。
static void TBDockSideQuietRestore(void) {
    UIView *view = gTBDockSideQuietView;
    CGFloat alpha = gTBDockSideQuietAlpha;
    gTBDockSideQuietView = nil;
    if (!view) return;
    @try {
        view.alpha = (alpha > 0.01 ? alpha : 1.0);
    } @catch (__unused NSException *e) {}
}

// 采样时刻（秒，相对「手势那一刻」）。前密后疏：真实转场全在 0.12 秒内结束，
// 后面的点只是兜底 —— 万一某次系统特别慢，也不会把 Dock 一直压着。
static const double kTBDockSideWatchTimes[] = {
    0.00, 0.02, 0.04, 0.06, 0.09, 0.12, 0.16, 0.20,
    0.25, 0.30, 0.36, 0.44, 0.54, 0.66, 0.80, 0.95, 1.10
};
static const NSInteger kTBDockSideWatchCount =
    (NSInteger)(sizeof(kTBDockSideWatchTimes) / sizeof(kTBDockSideWatchTimes[0]));

static void TBDockSideWatchTick(UIWindow *window, NSUInteger gen, NSInteger index);

// 一次采样。看到竖排就压住；看到「已经不是竖排」就立刻恢复并收工；
// 到了最后一个点还没恢复，无条件恢复（宁可露一下，也不能让 Dock 一直看不见）。
static void TBDockSideWatchTick(UIWindow *window, NSUInteger gen, NSInteger index) {
    if (gen != gTBDockSideGateGen) return;      // 新一次手势已经接管，旧链作废
    if (![NSThread isMainThread]) return;
    if (index < 0 || index >= kTBDockSideWatchCount) return;

    BOOL last = (index >= kTBDockSideWatchCount - 1);
    UIView *side = nil;
    @try {
        NSInteger budget = 400;
        side = TBDockFindSideShaped(window, 0, &budget);
    } @catch (__unused NSException *e) {}

    if (side) {
        if (!gTBDockSideQuietView) {
            if (gTBDockSideGateLogs < 30) {
                gTBDockSideGateLogs++;
                TBLog(@"dock", @"侧边修法：竖排出现 %@{%.0f,%.0f,%.0f,%.0f}（+%.2fs），压成透明",
                      NSStringFromClass(object_getClass(side)),
                      side.frame.origin.x, side.frame.origin.y,
                      side.frame.size.width, side.frame.size.height,
                      kTBDockSideWatchTimes[index]);
            }
        }
        TBDockSideQuietApply(side);
    } else if (gTBDockSideQuietView) {
        TBDockSideQuietRestore();
        gTBDockSideGateActive = NO;
        TBLog(@"dock", @"侧边修法：已恢复（+%.2fs 时已是底部横条）",
              kTBDockSideWatchTimes[index]);
        return;
    }

    if (last) {
        BOOL stillQuiet = (gTBDockSideQuietView != nil);
        TBDockSideQuietRestore();
        gTBDockSideGateActive = NO;
        if (stillQuiet) {
            TBLog(@"dock", @"侧边修法：1.10 秒仍是竖排，强制恢复（这一次没有归位）");
        } else if (gTBDockSideGateLogs < 30) {
            gTBDockSideGateLogs++;
            TBLog(@"dock", @"侧边修法：本次没出现竖排形态，一次都没动（共 %ld 次采样）",
                  (long)kTBDockSideWatchCount);
        }
        return;
    }

    double delay = kTBDockSideWatchTimes[index + 1] - kTBDockSideWatchTimes[index];
    if (delay < 0.001) delay = 0.001;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        TBDockSideWatchTick(window, gen, index + 1);
    });
}

// 手势判定里调用。1.9.17 起：**这一刻不再判断 Dock 是什么形态**（真机上它一定还是底部横条，
// 竖排要 12ms 后才出现），只把采样链拉起来。
static void TBDockSideGateArm(NSString *why) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    (void)why;

    // ★ 1.9.15：到达证据。60 秒最多一行，无论开关开还是关都记。
    //   这条是这个修法里唯一「不依赖任何前置条件」的输出：
    //   只要 -isFloatingDockGesturePossible 被调用过，日志里就一定会有它，
    //   并且直接带上「系统版开关 / 修法开关」当时的真实值。
    //   这样「没触发」和「触发了但开关没开」终于能分开。
    if (now - gTBDockSideGateHitAt > 60.0) {
        gTBDockSideGateHitAt = now;
        TBLog(@"dock", @"侧边修法：上滑判定到达（系统版=%@ 修法=%@）",
              TBSystemFloatingDockOn() ? @"开" : @"关",
              TBool(kFixDockDeferShow) ? @"开" : @"关");
    }

    // 窗口列表只能在主线程碰。这条 getter 平时由 SpringBoard 在主线程调用；
    // 1.9.15 把它挪到了开关判断外面（为了留到达证据），执行次数变多，
    // 所以这里显式挡一下非主线程：不是主线程就直接放弃这次窗口操作，
    // 不排队、不阻塞 —— 下一次主线程调用会照常处理。
    if (![NSThread isMainThread]) return;

    if (!TBDockSideGateWanted()) return;
    if (gTBDockSideGateActive) return;           // 上一条采样链还没走完，它自己会继续观察
    if (gTBDockSideGateLastAt > 0 && (now - gTBDockSideGateLastAt) < 0.8) return;

    @try {
        UIWindow *dockWindow = nil;
        for (UIWindow *window in TBDockAllWindows()) {
            NSString *name = NSStringFromClass(object_getClass(window));
            if ([name hasPrefix:@"SBFloatingDockWindow"]) { dockWindow = window; break; }
        }
        if (!dockWindow) {
            // 只有「修法开关开着、却找不到窗口」才写一行，5 秒最多一行。
            if (now - gTBDockSideGateNoteAt > 5.0) {
                gTBDockSideGateNoteAt = now;
                TBLog(@"dock", @"侧边修法：没找到 Dock 窗口（类名不匹配），本次跳过");
            }
            return;
        }

        gTBDockSideGateLastAt = now;
        gTBDockSideGateActive = YES;
        NSUInteger gen = ++gTBDockSideGateGen;

        // 第一次采样异步投出去：手势 getter 是 SpringBoard 的热路径，
        // 不在里面做任何视图遍历。真机上竖排要 12ms 后才出现，异步完全来得及。
        dispatch_async(dispatch_get_main_queue(), ^{
            TBDockSideWatchTick(dockWindow, gen, 0);
        });
    } @catch (__unused NSException *e) {
        gTBDockSideGateActive = NO;
    }
}

// 只装「无参 + 返回 BOOL」的 getter。返回 NO 时日志写清是哪一项没过，
// 这样真机上一眼能看出「是类没有、方法没有，还是签名不符」。
static BOOL TBInstallBoolGetterGuarded(const char *clsName, const char *selName,
                                       BOOL asClassMethod, IMP replacement, IMP *original,
                                       NSInteger *attached, NSInteger *total) {
    if (!clsName || !selName || !replacement || !original) return NO;

    Class cls = objc_getClass(clsName);
    if (!cls) {
        TBLog(@"dock", @"系统浮动 Dock：类 %@ 不存在，跳过", @(clsName));
        return NO;
    }
    (*total)++;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    Method method = target ? class_getInstanceMethod(target, sel) : NULL;
    if (!method) {
        TBLog(@"dock", @"系统浮动 Dock：%@ 上没有 %@，跳过", @(clsName), @(selName));
        return NO;
    }
    if (method_getNumberOfArguments(method) != 2) {
        TBLog(@"dock", @"系统浮动 Dock：%@ 的参数个数不是 2，跳过", @(selName));
        return NO;
    }
    const char *types = method_getTypeEncoding(method);
    char ret = (types && types[0]) ? types[0] : '\0';
    if (ret != 'c' && ret != 'B' && ret != 'b') {
        TBLog(@"dock", @"系统浮动 Dock：%@ 返回类型不是 BOOL（%c），跳过", @(selName), ret ? ret : '?');
        return NO;
    }

    if (!TBInstallHook(cls, selName, 2, replacement, original, asClassMethod)) {
        TBLog(@"dock", @"系统浮动 Dock：%@ 安装失败（已装过或取不到原始实现）", @(selName));
        return NO;
    }
    (*attached)++;
    TBLog(@"dock", @"系统浮动 Dock：%@ 已接管（开关关着时原样返回）", @(selName));
    return YES;
}

// 通用版：校验「参数个数 + 返回类型首字符」后再装。用于带参数的 init 与
// 返回整数/void 的方法。allowedReturns 里列出允许的返回类型首字符（如 "Qq"、"v"、"@"）。
static BOOL TBInstallMethodGuarded(const char *clsName, const char *selName,
                                   unsigned int expectedArgs, BOOL asClassMethod,
                                   const char *allowedReturns,
                                   IMP replacement, IMP *original,
                                   NSInteger *attached, NSInteger *total,
                                   NSString *tag) {
    if (!clsName || !selName || !replacement || !original || !allowedReturns) return NO;

    Class cls = objc_getClass(clsName);
    if (!cls) {
        TBLog(@"dock", @"系统浮动 Dock：类 %@ 不存在，跳过 %@", @(clsName), tag ?: @"");
        return NO;
    }
    (*total)++;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    Method method = target ? class_getInstanceMethod(target, sel) : NULL;
    if (!method) {
        TBLog(@"dock", @"系统浮动 Dock：%@ 上没有 %@，跳过", @(clsName), tag ?: @(selName));
        return NO;
    }
    if (expectedArgs > 0 && method_getNumberOfArguments(method) != expectedArgs) {
        TBLog(@"dock", @"系统浮动 Dock：%@ 参数个数是 %u（期望 %u），跳过",
              tag ?: @(selName), method_getNumberOfArguments(method), expectedArgs);
        return NO;
    }
    const char *types = method_getTypeEncoding(method);
    char ret = (types && types[0]) ? types[0] : '\0';
    BOOL allowed = NO;
    for (const char *p = allowedReturns; *p; p++) {
        if (*p == ret) { allowed = YES; break; }
    }
    if (!allowed) {
        TBLog(@"dock", @"系统浮动 Dock：%@ 返回类型 %c 不在允许列表，跳过",
              tag ?: @(selName), ret ? ret : '?');
        return NO;
    }

    if (!TBInstallHook(cls, selName, expectedArgs, replacement, original, asClassMethod)) {
        TBLog(@"dock", @"系统浮动 Dock：%@ 安装失败（已装过或取不到原始实现）", tag ?: @(selName));
        return NO;
    }
    (*attached)++;
    TBLog(@"dock", @"系统浮动 Dock：%@ 已接管", tag ?: @(selName));
    return YES;
}

// ===== 1.9.9 只读取证 =====
//
// 目的只有一个：把真机上真实存在的方法名、以及「回桌面那几帧」的几何带回诊断日志。
// 全段只读 —— 不装 hook、不改任何视图状态、不建常驻定时器、不遍历整个类表。
// 方法名那一半放后台队列；几何那一半必须在主线程，但只读 frame，开销很小。

// 只挑与「数量 / 容量 / 图标 / 建议」相关的名字，避免把几百个方法全打出来撑爆日志。
static BOOL TBDockNameLooksLikeCapacity(NSString *name) {
    if (name.length < 4 || name.length > 140) return NO;
    if ([name hasPrefix:@"_"]) return NO;              // 私有实现细节，不关心
    static NSArray<NSString *> *keys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        keys = @[@"icon", @"suggest", @"recent", @"max", @"limit", @"capacity"];
    });
    NSString *lower = [name lowercaseString];
    for (NSString *key in keys) {
        if ([lower containsString:key]) return YES;
    }
    return NO;
}

// 输出格式：选择器(参数个数)返回类型首字符 —— 这三个信息就够写一条正确的 hook。
static NSString *TBDockDescribeCapacityMethods(const char *clsName) {
    Class cls = objc_getClass(clsName);
    if (!cls) return @"类不存在";
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    if (!list) return @"取不到方法表";

    NSMutableArray<NSString *> *picked = [NSMutableArray array];
    for (unsigned int i = 0; i < count; i++) {
        NSString *sel = NSStringFromSelector(method_getName(list[i]));
        if (!TBDockNameLooksLikeCapacity(sel)) continue;
        const char *types = method_getTypeEncoding(list[i]);
        char ret = (types && types[0]) ? types[0] : '?';
        [picked addObject:[NSString stringWithFormat:@"%@(%u)%c",
                           sel, method_getNumberOfArguments(list[i]), ret]];
        if (picked.count >= 22) break;                // 单类最多 22 条，控日志长度
    }
    free(list);

    if (picked.count == 0) return [NSString stringWithFormat:@"共 %u 个方法，无匹配", count];
    return [picked componentsJoinedByString:@" "];
}

static void TBDockDumpClassMethodsOnce(void) {
    static BOOL done = NO;
    if (done) return;
    done = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSArray<NSString *> *names = @[
            @"SBFloatingDockController",
            @"SBFloatingDockSuggestionsModel",
            @"SBFloatingDockSuggestionsViewController",
            @"SBFloatingDockPlatterView",
            @"SBRecentDisplayItemsController",
        ];
        for (NSString *name in names) {
            NSString *desc = TBDockDescribeCapacityMethods(name.UTF8String);
            TBLog(@"dock", @"取证方法 %@：%@", name, desc);
        }
    });
}

// ---- 几何取证（1.9.11：窗口清单 + 图标全量 + 可靠引爆点）----
//
// 1.9.10 那份日志暴露了两件事，这一版就是针对这两件事改的：
//
//   ① **引爆点根本没响**。8 帧（+0.00 / 0.06 / 0.14 / 0.25 / 0.40 / 0.60 / 0.90 / 1.35s）
//      数值完全一致，全是 方向=1（竖屏）、窗口 390x844，而且全部落在
//      `07:56:18.28 ~ 07:56:19.57` —— 就是注销（07:56:16.62）之后 2 秒。
//      此后到导出日志（07:56:48）之间一条都没有。结论：SpringBoard 里
//      UIApplicationDidBecomeActive / UISceneDidActivate 在「App 回桌面」时不发。
//      → 主力引爆点改挂到 `-isFloatingDockGesturePossible`（手势判定，转场之前），
//        `SBDockView -didMoveToWindow` 与两条通知保留作备份，每条都带来源标签。
//
//   ② **量到的可能不是屏幕上那一棵**。`SBFloatingDockWindow{0,0,390,844}a1.00H`
//      一直 hidden=YES，而 Dock 明明可见。所以每轮第一帧先打一份「窗口清单」
//      （类名 / 矩形 / hidden / alpha / windowLevel / 是否 key），
//      并在每帧带上「这棵 Dock 属于哪个窗口、那个窗口 hidden 与否」。
//
// 图标从「最多 3 个」放宽到 10 个并**按指针去重**：4 个固定图标 + 最近使用，
// 能直接看出建议块这一帧到底有几个 —— 1.9.11 的日志里第 8 条是重复的 x=22，
// 这正是没去重造成的名额浪费。
//
// ★ 1.9.12 从 1.9.11 的 8 轮数据里得到的确定结论（写在这里免得以后重复推断）：
//   · 横向**从不变化**：固定图标恒为 x=22/68/114/160，最近使用恒为 216/262/308；
//   · 只有纵向在动：SBFloatingDockView 从 y=857（屏幕外、hidden）起，到 767 落定，
//     中途模型层会冲到 751（比落点高 16pt），再回落 —— 是系统自己的上浮弹簧；
//   · `Δ` 最大 88（+0.05s），说明呈现层比布局层落后最多 88pt。
//   所以「错位」只可能是纵向的这一次上浮回弹，横向没有可修的东西。
//
// 每一条仍带 `Δdx,dy`（layer.frame vs presentationLayer.frame）：
//   · 布局目标本身就错 → 每帧的 {} 都错、Δ 很小；
//   · 动画没走完     → {} 对、但 Δ 明显不为 0。
static NSInteger gTBDockProbeRuns = 0;          // 本会话最多采 8 轮（控日志体积：96KB 上限）
static CFAbsoluteTime gTBDockProbeLastAt = 0;   // 1.5 秒节流，避免手势里连发
static CFAbsoluteTime gTBDockProbeSkipAt = 0;   // 「跳过」这条日志自身的节流
static BOOL gTBDockProbeWindowDumped = NO;      // 窗口清单每轮打一次（arm 里复位）

static void TBDockCollectDockViews(UIView *view, NSMutableArray<UIView *> *out,
                                   NSInteger depth, NSInteger *budget) {
    if (!view || depth > 9 || *budget <= 0) return;
    (*budget)--;
    NSString *name = NSStringFromClass(object_getClass(view));
    if ([name hasPrefix:@"SBFloatingDock"] || [name isEqualToString:@"SBDockView"]) {
        // 1.9.12：按指针去重。窗口自己也会命中前缀，而它的子树里又有同名视图，
        // 不去重会让「命中」虚高、还会把图标名额挤掉。
        if ([out indexOfObjectIdenticalTo:view] == NSNotFound) [out addObject:view];
    }
    for (UIView *sub in view.subviews) {
        TBDockCollectDockViews(sub, out, depth + 1, budget);
    }
}

// 只在一个 Dock 子树里找图标视图，最多 8 个（1.9.11 从 3 放宽）——
// 4 个固定图标 + 最多 3 个最近使用，正好能看出建议块这一帧有没有内容。
// 不遍历整个窗口 —— 桌面上的 App 图标有几十个，全扫既慢又没意义。
static void TBDockCollectIconViews(UIView *view, NSMutableArray<UIView *> *out,
                                   NSInteger depth, NSInteger *budget) {
    if (!view || depth > 8 || *budget <= 0 || out.count >= 10) return;
    (*budget)--;
    NSString *name = NSStringFromClass(object_getClass(view));
    if ([name containsString:@"IconView"] && ![name containsString:@"Image"]) {
        // 1.9.12：按指针去重。1.9.11 的日志里第 8 条又是 x=22 的那个图标，
        // 说明同一个图标被重复收集了 —— 既浪费名额，也让人误判图标总数。
        if ([out indexOfObjectIdenticalTo:view] == NSNotFound) [out addObject:view];
    }
    for (UIView *sub in view.subviews) {
        TBDockCollectIconViews(sub, out, depth + 1, budget);
    }
}

// 一条视图描述：类名 + 窗口坐标 + alpha + hidden + 布局/呈现差异。
static void TBDockAppendView(UIView *view, UIView *key, NSMutableString *detail) {
    CGRect rect = [view convertRect:view.bounds toView:key];
    double dx = 0.0, dy = 0.0;
    CALayer *layer = view.layer;
    CALayer *pres = layer.presentationLayer;
    if (pres) {
        CGRect lf = layer.frame;
        CGRect pf = pres.frame;
        dx = pf.origin.x - lf.origin.x;
        dy = pf.origin.y - lf.origin.y;
    }
    [detail appendFormat:@"%@{%.0f,%.0f,%.0f,%.0f}a%.2f%@",
     NSStringFromClass(object_getClass(view)),
     rect.origin.x, rect.origin.y, rect.size.width, rect.size.height,
     (double)view.alpha,
     view.hidden ? @"H" : @""];
    if (fabs(dx) > 0.5 || fabs(dy) > 0.5) {
        [detail appendFormat:@"Δ%.0f,%.0f", dx, dy];
    }
    [detail appendString:@" "];
}

static void TBDockSnapshotDockGeometry(NSString *stage) {
    @try {
        NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
        UIWindow *key = nil;
        for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                [windows addObject:window];
                if (window.isKeyWindow) key = window;
            }
        }
        if (!key) key = windows.firstObject;

        // 每轮只打一次（1.9.12 从「每进程一次」改成每轮一次）：屏幕上到底有几个窗口、
        // 哪个是 key、谁 hidden、谁正在动。关 App 那一侧到底有没有独立窗口在动，
        // 只能靠这张清单看出来。
        if (windows.count && !gTBDockProbeWindowDumped) {
            gTBDockProbeWindowDumped = YES;
            NSMutableString *inventory = [NSMutableString string];
            NSInteger count = 0;
            for (UIWindow *window in windows) {
                if (count >= 6) break;
                [inventory appendFormat:@"%@{%.0f,%.0f,%.0f,%.0f}h%d a%.2f lvl%.0f%@ ",
                 NSStringFromClass(object_getClass(window)),
                 window.frame.origin.x, window.frame.origin.y,
                 window.frame.size.width, window.frame.size.height,
                 window.hidden ? 1 : 0, (double)window.alpha, (double)window.windowLevel,
                 window.isKeyWindow ? @"K" : @""];
                count++;
            }
            TBLog(@"dock", @"取证窗口清单（共 %lu 个）：%@",
                  (unsigned long)windows.count, count ? inventory : @"(空)");
        }

        if (!key) {
            TBLog(@"dock", @"取证几何[%@] 没有可用窗口，跳过", stage);
            return;
        }

        NSMutableArray<UIView *> *views = [NSMutableArray array];
        NSInteger budget = 700;                   // 节点预算，防止大树上耗时
        for (UIWindow *window in windows) {
            TBDockCollectDockViews(window, views, 0, &budget);
        }

        NSMutableString *detail = [NSMutableString string];
        NSInteger shown = 0;
        for (UIView *view in views) {
            if (shown >= 5) break;                    // 5 个容器就够看清层级，多打只占日志
            TBDockAppendView(view, key, detail);
            shown++;
        }

        // 图标：从 Dock 子树里取，最多 10 个（去重后）。
        NSMutableArray<UIView *> *icons = [NSMutableArray array];
        for (UIView *view in views) {
            NSInteger iconBudget = 260;
            TBDockCollectIconViews(view, icons, 0, &iconBudget);
            if (icons.count >= 10) break;
        }
        for (UIView *icon in icons) {
            TBDockAppendView(icon, key, detail);
        }

        // 这棵 Dock 到底挂在哪个窗口上、那个窗口是不是 hidden ——
        // 用来判断「我们量的这棵树」是不是屏幕上那一棵。
        // ★ 1.9.12：1.9.11 这里恒打「归属=(无窗口)」，是取错了对象 ——
        //   views 的第一条就是 SBFloatingDockWindow 自己，而 UIWindow 的 -window 返回 nil。
        //   改成取「第一个不是窗口的视图」的窗口。
        NSString *owner = views.count ? @"(无窗口)" : @"-";
        for (UIView *view in views) {
            if ([view isKindOfClass:[UIWindow class]]) continue;
            UIWindow *own = view.window;
            if (!own) continue;
            owner = [NSString stringWithFormat:@"%@h%d",
                     NSStringFromClass(object_getClass(own)), own.hidden ? 1 : 0];
            break;
        }

        TBLog(@"dock", @"取证几何[%@] 方向=%ld 窗口=%.0fx%.0f 透明Dock=%d 隐藏横条=%d 归属=%@ 命中=%lu 图标=%lu %@",
              stage,
              (long)key.windowScene.interfaceOrientation,
              key.bounds.size.width, key.bounds.size.height,
              TBool(kTransparentDock) ? 1 : 0,
              TBool(kHideHomeBar) ? 1 : 0,
              owner,
              (unsigned long)views.count,
              (unsigned long)icons.count,
              shown ? detail : @"(没有系统 Dock 视图)");
    } @catch (__unused NSException *e) {}
}

// 引爆入口。每条引爆路径都带上来源名，日志里一眼能看出「这一次是谁叫醒的」。
// 1.9.11 的主力来源是 `上滑判定`（-isFloatingDockGesturePossible），它在转场之前；
// 其余三条（Dock 重新挂载 / 应用激活 / 场景激活）只作备份。
static void TBDockProbeArm(NSString *why) {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            TBDockProbeArm(why);
        });
        return;
    }
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL overLimit = (gTBDockProbeRuns >= 8);
    BOOL throttled = (gTBDockProbeLastAt > 0 && (now - gTBDockProbeLastAt) < 1.5);
    if (overLimit || throttled) {
        // 以前被跳过时一行都不写，看日志的人无法判断「到底有没有触发」。
        // 这里补一行，但自己再节流 10 秒，避免连发时刷屏。
        if (now - gTBDockProbeSkipAt > 10.0) {
            gTBDockProbeSkipAt = now;
            TBLog(@"dock", @"取证几何：跳过（%@，已采 %ld 轮）",
                  overLimit ? @"已达本轮上限 8" : @"距上一轮不足 1.5 秒",
                  (long)gTBDockProbeRuns);
        }
        return;
    }
    gTBDockProbeLastAt = now;
    gTBDockProbeRuns++;
    gTBDockProbeWindowDumped = NO;      // 1.9.12：每轮第一帧重新打一次窗口清单
    TBLog(@"dock", @"取证开始[%@] 第 %ld 轮，共 9 帧",
          why, (long)gTBDockProbeRuns);

    // 一次性阶梯采样（不是常驻定时器）。引爆点在转场之前，所以前段要更密：
    // 错位如果真的存在，应该落在第一个 0.5 秒里。
    NSArray<NSNumber *> *delays = @[@0.0, @0.05, @0.12, @0.20, @0.30, @0.45, @0.65, @0.95, @1.40];
    NSString *label = why ?: @"采样";
    for (NSNumber *number in delays) {
        double sec = number.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            TBDockSnapshotDockGeometry([NSString stringWithFormat:@"%@+%.2fs", label, sec]);
        });
    }
}

// 备份引爆点：通知派。
// 两份真机日志已经证明：这两条通知在「App 回桌面」时根本不发（帧全停在注销后 2 秒）。
// 保留它们只是为了让「注销 / 启动」这一类时刻也能留一份基线，不作为主力。
// 全是普通通知观察，不是 hook，也不改任何状态。
static NSMutableArray *gTBDockProbeObservers = nil;

static void TBDockStartProbeObserver(void) {
    if (gTBDockProbeObservers.count) return;
    static BOOL started = NO;
    if (started) return;
    started = YES;
    gTBDockProbeObservers = [NSMutableArray array];
    NSArray<NSString *> *names = @[ @"UIApplicationDidBecomeActiveNotification",
                                    @"UISceneDidActivateNotification" ];
    for (NSString *name in names) {
        @try {
            // 标签用短名，日志行才不会太长；两个名字各对应一条来源。
            NSString *label = [name containsString:@"Scene"] ? @"场景激活" : @"应用激活";
            id token = [[NSNotificationCenter defaultCenter]
                addObserverForName:name
                            object:nil
                             queue:[NSOperationQueue mainQueue]
                        usingBlock:^(__unused NSNotification *note) {
                if (TBool(kSystemFloatingDock)) TBDockProbeArm(label);
            }];
            if (token) [gTBDockProbeObservers addObject:token];
        } @catch (__unused NSException *e) {}
    }
}

static void TBInstallSystemFloatingDockHooks(NSInteger *attached, NSInteger *total) {
    // 每个进程只装一次：这两个 orig 指针是全局唯一的，
    // 对同一位置装第二次会让「关掉开关」变成递归调用自己（1.6.3 的老坑）。
    static BOOL installed = NO;
    if (installed) return;
    installed = YES;

    TBInstallBoolGetterGuarded("SBFloatingDockController", "isFloatingDockSupported",
                               YES, (IMP)tb_systemFloatingDockSupported,
                               (IMP *)&tb_orig_systemFloatingDockSupported, attached, total);

    // 上滑闸门：iOS 16 上这个 getter 可能挂在 SBFluidSwitcherViewController，
    // 也可能只在子类 SBMainSwitcherViewController 上。先试前者，装不上再试后者。
    // ★ 两者只能装一个 —— tb_orig_floatingDockGesturePossible 是唯一指针，
    //   两边都装会让「开关关着时转调原始实现」调回我们自己（1.6.3 的递归坑）。
    BOOL gestureHooked = TBInstallBoolGetterGuarded("SBFluidSwitcherViewController",
                                                    "isFloatingDockGesturePossible", NO,
                                                    (IMP)tb_floatingDockGesturePossible,
                                                    (IMP *)&tb_orig_floatingDockGesturePossible,
                                                    attached, total);
    if (!gestureHooked) {
        gestureHooked = TBInstallBoolGetterGuarded("SBMainSwitcherViewController",
                                                   "isFloatingDockGesturePossible", NO,
                                                   (IMP)tb_floatingDockGesturePossible,
                                                   (IMP *)&tb_orig_floatingDockGesturePossible,
                                                   attached, total);
    }

    // ---- 最近使用：开关（getter + setter）----
    // 这两个方法挂在 SBFloatingDockDefaults 上，就是「桌面设置 → 主屏幕与程序坞」
    // 里那个「在程序坞中显示建议与最近使用」的底层开关。
    TBInstallBoolGetterGuarded("SBFloatingDockDefaults", "recentsEnabled", NO,
                               (IMP)tb_recentsEnabled,
                               (IMP *)&tb_orig_recentsEnabled, attached, total);
    TBInstallMethodGuarded("SBFloatingDockDefaults", "setRecentsEnabled:", 3, NO, "v",
                           (IMP)tb_setRecentsEnabled,
                           (IMP *)&tb_orig_setRecentsEnabled, attached, total,
                           @"setRecentsEnabled:");

    // ---- 最近使用：数量（1.9.10 起按真名接管）----
    // 真机取证（1.9.9 日志）给出两个真实方法：
    //   视图 SBFloatingDockSuggestionsViewController -numberOfRecents → Q
    //   模型 SBFloatingDockSuggestionsModel          -maxSuggestions  → Q
    // 两条都必须装上才启用；任一失败就两边都走系统原值（硬不变量）。
    BOOL viewCountOK = TBInstallMethodGuarded("SBFloatingDockSuggestionsViewController",
                                              "numberOfRecents", 2, NO, "Qq",
                                              (IMP)tb_viewNumberOfRecents,
                                              (IMP *)&tb_orig_viewNumberOfRecents,
                                              attached, total, @"numberOfRecents（视图槽位）");
    BOOL modelCountOK = TBInstallMethodGuarded("SBFloatingDockSuggestionsModel",
                                               "maxSuggestions", 2, NO, "Qq",
                                               (IMP)tb_modelMaxSuggestions,
                                               (IMP *)&tb_orig_modelMaxSuggestions,
                                               attached, total, @"maxSuggestions（模型容量）");
    if (viewCountOK && modelCountOK) {
        gTBSystemDockRecentsFixed = (unsigned long long)TBSystemDockRecentsCount();
        gTBSystemDockCountLive = YES;
        TBLog(@"dock", @"系统浮动 Dock 最近使用：数量=%llu（视图+模型两条 getter 均已接管，本进程固定；改数量后请注销一次）",
              gTBSystemDockRecentsFixed);
    } else {
        gTBSystemDockCountLive = NO;
        gTBSystemDockRecentsFixed = 0;
        TBLog(@"dock", @"系统浮动 Dock 最近使用：数量控制未启用（视图=%@ 模型=%@），两边都走系统默认",
              viewCountOK ? @"已装" : @"未装", modelCountOK ? @"已装" : @"未装");
    }

    // ---- 1.9.14 起：侧边形态修法（**零新增 hook**）----
    // 1.9.13 的 setFrame: / setHidden: 两条 hook 已删除：两份真机日志证明它们从未被调用
    // （日志里连一行「扶正 / 压住」都没有，画面形态与 1.9.12 完全一致）。
    // 1.9.17 起只把 Dock 本体 alpha 压成 0（不藏窗口、不改几何）；仍不 hook 任何 setter。
    // 因此这一节的 hook 数回到 6 项（2 能力位 + 2 最近使用开关 + 2 数量 getter）。
    TBLog(@"dock", @"系统浮动 Dock 修法：侧边形态压成透明=%@（开关关着时手势里一次都不采样）",
          TBDockSideGateWanted() ? @"开关已开" : @"开关关着");

    // 只读：把两个类的真实存在情况写一行，下一轮不用再猜。
    // 不调用任何方法、不装 hook，只问 objc_getClass 与 class_getInstanceMethod。
    Class fluid = objc_getClass("SBFluidSwitcherViewController");
    Class mainSwitcher = objc_getClass("SBMainSwitcherViewController");
    BOOL fluidHas = (fluid != Nil) && (class_getInstanceMethod(fluid, sel_registerName("isFloatingDockGesturePossible")) != NULL);
    BOOL mainHas = (mainSwitcher != Nil) && (class_getInstanceMethod(mainSwitcher, sel_registerName("isFloatingDockGesturePossible")) != NULL);
    TBLog(@"dock", @"系统浮动 Dock：闸门类 SBFluidSwitcher=%@ 有方法=%d · SBMainSwitcher=%@ 有方法=%d · 已接管=%d",
          fluid ? @"在" : @"无", fluidHas ? 1 : 0,
          mainSwitcher ? @"在" : @"无", mainHas ? 1 : 0,
          gestureHooked ? 1 : 0);
    TBLog(@"dock", @"系统浮动 Dock 最近使用：开关=%@ 设置值=%ld 生效=%lld",
          tb_orig_recentsEnabled ? @"已接管" : @"未接管",
          (long)TBSystemDockRecentsCount(),
          gTBSystemDockCountLive ? (long long)gTBSystemDockRecentsFixed : -1LL);

    // 取证①：把相关类的真实方法名带回来（只读，后台队列，每进程一次）。
    TBDockDumpClassMethodsOnce();

    // 取证②：注册「回到桌面」这个引爆点（普通通知观察，不是 hook）。
    if (TBool(kSystemFloatingDock)) {
        TBDockStartProbeObserver();
    }

    // ★ 1.9.15：启动后 4 秒写一次 Dock 实况（一次性 dispatch_after，不是常驻定时器）。
    //   1.9.14 回传的日志里一行 dock 记录都没有，连「已接管」那几行都不在，
    //   于是「开关没开 / 窗口没找到 / 太早导出」三种情况完全混在一起。
    //   这一行让「装完什么都不做、直接导出诊断」也能看到真实状态。@try 包住，
    //   最坏结果只是少一行日志，不会影响任何功能。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            UIWindow *dock = nil;
            for (UIWindow *w in TBDockAllWindows()) {
                if ([NSStringFromClass(object_getClass(w)) hasPrefix:@"SBFloatingDockWindow"]) {
                    dock = w;
                    break;
                }
            }
            NSString *shape = @"窗口=(没找到：可能太早，或类名不是 SBFloatingDockWindow)";
            if (dock) {
                NSInteger budget = 400;
                UIView *side = TBDockFindSideShaped(dock, 0, &budget);
                CGRect f = dock.frame;
                shape = [NSString stringWithFormat:@"窗口=%@ {%.0f,%.0f,%.0f,%.0f} 隐藏=%d 竖排=%@ 方向=%ld",
                         NSStringFromClass(object_getClass(dock)),
                         f.origin.x, f.origin.y, f.size.width, f.size.height,
                         dock.hidden ? 1 : 0, side ? @"有" : @"无",
                         (long)dock.windowScene.interfaceOrientation];
            }
            TBLog(@"dock", @"系统浮动 Dock 自检：系统版=%@ 修法=%@ %@",
                  TBSystemFloatingDockOn() ? @"开" : @"关",
                  TBool(kFixDockDeferShow) ? @"开" : @"关",
                  shape);
        } @catch (__unused NSException *e) {}
    });
}

#pragma mark - 控制中心

static void (*tb_orig_buttonTapped)(id, SEL, id);
static void tb_buttonTapped(id self, SEL _cmd, id sender) {
    if (tb_orig_buttonTapped) tb_orig_buttonTapped(self, _cmd, sender);
    @try {
        TBHandleConnectivityTap(self, nil);
    } @catch (__unused NSException *e) {}
}

// 第二个候选类（不同 Class）必须用独立的 orig 指针，
// 否则两个类会互相覆盖对方保存的原始实现。
static void (*tb_orig_ccButtonTapped)(id, SEL, id);
static void tb_ccButtonTapped(id self, SEL _cmd, id sender) {
    if (tb_orig_ccButtonTapped) tb_orig_ccButtonTapped(self, _cmd, sender);
    @try {
        TBHandleConnectivityTap(self, nil);
    } @catch (__unused NSException *e) {}
}

#pragma mark - 设置：隐藏「未知部件 / 重要电池信息」

static NSArray *TBPartMarkers(void) {
    static NSArray *markers = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 只匹配「警告类」字样。像「正品 Apple 电池 / 服务历史」这种是正常信息，
        // 不能一起删掉，否则会误伤原装电池用户的正常展示。
        markers = @[
            @"unknown part", @"未知部件", @"未知的部件", @"无法验证",
            @"unable to verify", @"non-genuine", @"非正品",
            @"未验证的部件", @"unknown component",
            // 1.0.9：电池健康页顶部那一整块
            //「重要电池信息 / 无法验证此 iPhone 电池是正品 Apple 电池。此电池的健康信息不可用。」
            // 这一块通常是「一个分组 + 组尾长文案」，匹配到就直接整块移除。
            @"重要电池信息", @"健康信息不可用"
        ];
    });
    return markers;
}

// 电池健康页里「峰值性能容量」那一组的组尾文案：
// 第三方电池会被写成「此 iPhone 无法确认电池健康状况。」
// 这句是系统给出的结论，不是我们要隐藏的警告（用户要的是「最大容量」能显示），
// 所以只把文案换成正常状态，不删这一组。
static BOOL TBFixPeakPerformanceFooter(id specifier) {
    if (!specifier) return NO;
    NSString *footer = nil;
    @try {
        id value = [specifier propertyForKey:@"footerText"];
        if ([value isKindOfClass:[NSString class]]) footer = value;
    } @catch (__unused NSException *e) {
        return NO;
    }
    if (footer.length == 0) return NO;
    if ([footer containsString:@"无法确认电池健康"] ||
        [footer containsString:@"无法确认此 iPhone 电池健康"]) {
        @try {
            [specifier setProperty:@"此 iPhone 的电池目前支持正常的峰值性能。"
                            forKey:@"footerText"];
            return YES;
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

static BOOL TBSpecifierLooksLikePartWarning(id specifier) {
    if (!specifier) return NO;

    NSMutableString *blob = [NSMutableString string];
    @try {
        SEL nameSel = NSSelectorFromString(@"name");
        if ([specifier respondsToSelector:nameSel]) {
            id name = ((id (*)(id, SEL))objc_msgSend)(specifier, nameSel);
            if ([name isKindOfClass:[NSString class]]) [blob appendFormat:@" %@", name];
        }

        SEL propSel = NSSelectorFromString(@"propertyForKey:");
        if ([specifier respondsToSelector:propSel]) {
            // headerText / title 也要看：「重要电池信息」这四个字在分组上，
            // 只查 name / value / footer 会漏掉它。
            NSArray *keys = @[@"value", @"subtitle", @"footerText", @"headerText",
                              @"label", @"title"];
            for (NSString *key in keys) {
                id value = ((id (*)(id, SEL, id))objc_msgSend)(specifier, propSel, key);
                if ([value isKindOfClass:[NSString class]]) [blob appendFormat:@" %@", value];
            }
        }
    } @catch (__unused NSException *e) {
        return NO;
    }

    if (blob.length == 0) return NO;
    NSString *lower = [blob lowercaseString];
    for (NSString *marker in TBPartMarkers()) {
        if ([lower containsString:marker]) return YES;
    }
    return NO;
}

static NSArray *(*tb_orig_specifiers)(id, SEL);

// 只在「电池 / 关于本机 / 电源」这类页面做过滤：
// 这个 hook 挂在 PSListController 上，会作用于所有设置页，
// 不加限制可能误删别的页面里恰好含「无法验证」字样的正常行。
static BOOL TBShouldFilterSpecifiers(id controller) {
    if (!controller) return NO;
    NSString *cls = nil;
    @try {
        cls = NSStringFromClass([controller class]);
    } @catch (__unused NSException *e) {
        return NO;
    }
    if (cls.length == 0) return NO;
    NSString *lower = cls.lowercaseString;
    // systemhealth / repair 必须在内：iOS 16 的「部件和服务历史记录」由
    // CoreRepairUI 的 SystemHealthUI（PSListController 子类）产出，
    // 类名里既没有 about 也没有 part，1.0.9 就是在这里被漏掉的。
    NSArray *allowed = @[@"battery", @"about", @"power", @"part", @"hardware",
                         @"systemhealth", @"repair"];
    for (NSString *keyword in allowed) {
        if ([lower containsString:keyword]) return YES;
    }
    return NO;
}

// ---------------------------------------------------------------- 最大容量

// 第三方电池被系统判成「非正品」后，电池健康页会把「最大容量」显示成「—」，
// 并且整页的健康数据都不可用。但硬件读数本身是好的：
// AppleSmartBattery 里的 DesignCapacity / AppleRawMaxCapacity 一直可读，
// 所以这里自己算一次百分比，把「—」换成真实数值。
// 只读 IORegistry，不写任何硬件数据 —— 卸载插件即恢复原样。
static NSInteger TBHealthPercent(void) {
    NSInteger result = -1;
    io_service_t service = IOServiceGetMatchingService(MACH_PORT_NULL,
                                                       IOServiceMatching("AppleSmartBattery"));
    if (!service) return result;

    long long design = -1, rawMax = -1, nominal = -1, maxCap = -1;
    const char *intKeys[] = {"DesignCapacity", "AppleRawMaxCapacity",
                             "NominalChargeCapacity", "MaxCapacity"};
    long long *slots[] = {&design, &rawMax, &nominal, &maxCap};
    for (size_t i = 0; i < sizeof(intKeys) / sizeof(intKeys[0]); i++) {
        NSString *key = [NSString stringWithUTF8String:intKeys[i]];
        if (key.length == 0) continue;
        CFTypeRef property = IORegistryEntryCreateCFProperty(service,
                                                             (__bridge CFStringRef)key,
                                                             kCFAllocatorDefault, 0);
        if (!property) continue;
        if (CFGetTypeID(property) == CFNumberGetTypeID()) {
            CFNumberGetValue((CFNumberRef)property, kCFNumberLongLongType, slots[i]);
        }
        CFRelease(property);
    }
    IOObjectRelease(service);

    long long maximum = rawMax > 0 ? rawMax : (nominal > 0 ? nominal : maxCap);
    if (design > 0 && maximum > 0) {
        double percent = (double)maximum / (double)design * 100.0;
        if (percent < 1.0) percent = 1.0;
        if (percent > 100.0) percent = 100.0;
        result = (NSInteger)lround(percent);
    }
    return result;
}

// PSSpecifier 的标题不在 property 里，而是 -name 方法。
// 1.0.9 用 propertyForKey:@"name" 取值恒为 nil —— 这就是「最大容量」一直是「—」的直接原因。
static NSString *TBSpecifierName(id specifier) {
    if (!specifier) return nil;
    @try {
        if ([specifier respondsToSelector:@selector(name)]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(specifier, @selector(name));
            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
                return (NSString *)value;
            }
        }
        if ([specifier respondsToSelector:@selector(propertyForKey:)]) {
            id value = ((id (*)(id, SEL, id))objc_msgSend)(specifier,
                                                          @selector(propertyForKey:),
                                                          @"name");
            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
                return (NSString *)value;
            }
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

// 把「最大容量」这一行的值补上；系统原本显示的是「—」。
static void TBPatchMaximumCapacity(NSArray *list) {
    if (![list isKindOfClass:[NSArray class]] || list.count == 0) return;

    NSInteger percent = TBHealthPercent();
    if (percent <= 0) return;

    NSString *text = [NSString stringWithFormat:@"%ld%%", (long)percent];

    for (id specifier in list) {
        if (![specifier respondsToSelector:@selector(propertyForKey:)]) continue;
        if (![specifier respondsToSelector:@selector(setProperty:forKey:)]) continue;

        NSString *name = TBSpecifierName(specifier);
        if (name.length == 0) continue;

        BOOL isCapacity = ([name containsString:@"最大容量"] ||
                           [name.lowercaseString containsString:@"maximum capacity"]);
        if (!isCapacity) continue;

        @try {
            [specifier setProperty:text forKey:@"value"];
        } @catch (__unused NSException *e) {}
    }
}

#pragma mark - 设置：第二层兜底（直接把警告文案置空）

// 第一层是 specifier 过滤（结构层）。万一某个系统的电池页用自定义单元格
// 直接画警告文字、不经过 specifier，这里再兜一层：把那段文案换成空串。
// 只匹配三种明确属于「未知部件 / 电池验证」的文字，不会误伤别的页面。
//
// 注意：这个 hook 会拦下设置里**每一个** UILabel 的 setText，
// 所以开关值必须自己缓存（2 秒），不能每次都去问 cfprefsd，否则滚动会卡。
static BOOL TBHidePartFlagCached(void) {
    static BOOL cached = NO;
    static CFAbsoluteTime stamp = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - stamp > 2.0) {
        cached = TBool(kHideUnknownPart);
        stamp = now;
    }
    return cached;
}

static void (*tb_orig_labelSetText)(id, SEL, NSString *);
static void tb_labelSetText(id self, SEL _cmd, NSString *text) {
    if ([text isKindOfClass:[NSString class]] && text.length >= 4 && TBHidePartFlagCached()) {
        BOOL hit = NO;
        if ([text containsString:@"未知部件"]) {
            hit = YES;
        } else if ([text containsString:@"重要电池信息"]) {
            hit = YES;
        } else if ([text containsString:@"无法确认电池健康"]) {
            // 「此 iPhone 无法确认电池健康状况。」—— 第三方电池的结论句，直接清空
            hit = YES;
        } else if ([text containsString:@"电池"] &&
                   ([text containsString:@"无法验证"] ||
                    [text containsString:@"健康信息不可用"])) {
            hit = YES;
        }
        if (hit) text = @"";
    }
    if (tb_orig_labelSetText) tb_orig_labelSetText(self, _cmd, text);
}

#pragma mark - 设置：电池健康（BatteryUsageUI.bundle）

// 第三方电池被系统判定「非正品」后，iOS 会把整个电池健康页标成不可用：
//   最大容量 → 「—」，峰值性能容量 → 「此 iPhone 无法确认电池健康状况。」
// 判定逻辑全部在 BatteryUsageUI.bundle 的 BatteryUIResourceClass 类方法里：
//   +batteryDataUnavailable / +genuineBatteryStatus / +getBatteryHealthServiceState
//   / +getManagementState / +getBatteryMaximumCapacityPercent(WithError:)
// 参考 PoomSmart/Battery-Health-Enabler（iOS 16 实测可用）：
// 把状态位改回「正常」，系统就会用自己读到的容量重新算百分比。
// 我们只改状态判定，不伪造硬件数据；系统给不出容量（≤0）时才用 IOKit 自己算。

static int (*tb_orig_batteryDataUnavailable)(id, SEL);
static int tb_batteryDataUnavailable(id self, SEL _cmd) {
    if (TBool(kHideUnknownPart)) return 0;
    return tb_orig_batteryDataUnavailable ? tb_orig_batteryDataUnavailable(self, _cmd) : 0;
}

static int (*tb_orig_genuineStatus)(id, SEL);
static int tb_genuineStatus(id self, SEL _cmd) {
    if (TBool(kHideUnknownPart)) return 1;      // 1 = 正常 / 已被认可
    return tb_orig_genuineStatus ? tb_orig_genuineStatus(self, _cmd) : 0;
}

static int (*tb_orig_serviceState)(id, SEL);
static int tb_serviceState(id self, SEL _cmd) {
    if (TBool(kHideUnknownPart)) return 0;      // 0 = 无需服务（-1 / 7 都会让整页不可用）
    return tb_orig_serviceState ? tb_orig_serviceState(self, _cmd) : 0;
}

static int (*tb_orig_managementState)(id, SEL);
static int tb_managementState(id self, SEL _cmd) {
    int value = tb_orig_managementState ? tb_orig_managementState(self, _cmd) : 0;
    // 只在系统给不出有效值（0）时补一个正常值；iPhone 上原本的 CPMS 状态（一般 4）不覆盖。
    if (TBool(kHideUnknownPart) && value == 0) return 2;
    return value;
}

static int (*tb_orig_maxPercent)(id, SEL);
static int tb_maxPercent(id self, SEL _cmd) {
    int value = tb_orig_maxPercent ? tb_orig_maxPercent(self, _cmd) : -1;
    if (!TBool(kHideUnknownPart) || value > 0) return value;
    NSInteger percent = TBHealthPercent();
    return percent > 0 ? (int)percent : value;
}

static int (*tb_orig_maxPercentErr)(id, SEL, NSError **);
static int tb_maxPercentErr(id self, SEL _cmd, NSError **error) {
    int value = tb_orig_maxPercentErr ? tb_orig_maxPercentErr(self, _cmd, error) : -1;
    if (!TBool(kHideUnknownPart) || value > 0) return value;
    NSInteger percent = TBHealthPercent();
    if (percent > 0) {
        if (error) *error = nil;                // 页面见 error 会显示转圈
        return (int)percent;
    }
    return value;
}

// BatteryHealthUIController 自己缓存了一份百分比（property），
// 系统算不出时是 0 / -1，这里补上我们算的值。
static int (*tb_orig_bhMaxPercent)(id, SEL);
static int tb_bhMaxPercent(id self, SEL _cmd) {
    int value = tb_orig_bhMaxPercent ? tb_orig_bhMaxPercent(self, _cmd) : -1;
    if (!TBool(kHideUnknownPart) || value > 0) return value;
    NSInteger percent = TBHealthPercent();
    return percent > 0 ? (int)percent : value;
}

static NSArray *(*tb_orig_bhSpecifiers)(id, SEL);
static NSArray *tb_bhSpecifiers(id self, SEL _cmd) {
    NSArray *list = tb_orig_bhSpecifiers ? tb_orig_bhSpecifiers(self, _cmd) : nil;
    if (![list isKindOfClass:[NSArray class]] || list.count == 0) return list;
    if (!TBool(kHideUnknownPart)) return list;

    @try {
        TBPatchMaximumCapacity(list);
        // 「峰值性能容量」组尾那句负面结论换成正向描述
        for (id specifier in list) TBFixPeakPerformanceFooter(specifier);
    } @catch (__unused NSException *e) {}

    // 刻意不删任何元素：这个数组是控制器自己的数据源，
    // 删元素会让 section/row 计数和它内部缓存对不上（1.0.3 白屏的教训）。
    return list;
}

#pragma mark - 设置：关于本机「部件和服务历史记录」（CoreRepairUI.framework）

// 关于本机的「未知部件」不来自 PSListController 的 specifiers 过滤，
// 而是 CoreRepairUI 里 SystemHealthUI 这个类算好后交给 PSGAboutDataSource 的。
// 参考 34306/replaced 的实现：直接让 -getCurrentSystemHealthInfoSpecifiers 返回空。
// 传空数组而不是 nil —— 调用方是 addObjectsFromArray:，给 nil 会抛异常。
static id (*tb_orig_healthSpecs)(id, SEL);
static id tb_healthSpecs(id self, SEL _cmd) {
    if (TBool(kHideUnknownPart)) return @[];
    return tb_orig_healthSpecs ? tb_orig_healthSpecs(self, _cmd) : @[];
}

static BOOL (*tb_orig_isValidCAA)(id, SEL, id);
static BOOL tb_isValidCAA(id self, SEL _cmd, id arg) {
    if (TBool(kHideUnknownPart)) return YES;
    return tb_orig_isValidCAA ? tb_orig_isValidCAA(self, _cmd, arg) : YES;
}

#pragma mark - 设置：第二层渲染兜底

// 有些页面用 get: 回调取实时值，改 specifier 的 value 没用；
// 所以再兜一层：单元格画完以后，如果「最大容量」显示的是「—」就直接改 valueLabel。
static UILabel *TBCellValueLabel(id cell) {
    Class cls = [cell class];
    while (cls && cls != [NSObject class]) {
        Ivar ivar = class_getInstanceVariable(cls, "_valueLabel");
        if (ivar) {
            id value = object_getIvar(cell, ivar);
            if ([value isKindOfClass:[UILabel class]]) return (UILabel *)value;
        }
        cls = class_getSuperclass(cls);
    }
    return nil;
}

static void (*tb_orig_refreshCell)(id, SEL, id);
static void tb_refreshCell(id self, SEL _cmd, id specifier) {
    if (tb_orig_refreshCell) tb_orig_refreshCell(self, _cmd, specifier);
    if (!TBHidePartFlagCached()) return;

    @try {
        NSString *name = TBSpecifierName(specifier);
        if (name.length == 0) return;
        BOOL isCapacity = ([name containsString:@"最大容量"] ||
                           [name.lowercaseString containsString:@"maximum capacity"]);
        if (!isCapacity) return;

        UILabel *label = TBCellValueLabel(self);
        if (!label) return;

        NSString *text = label.text;
        if (text.length && ![text isEqualToString:@"—"] && ![text isEqualToString:@"-"]) return;

        NSInteger percent = TBHealthPercent();
        if (percent <= 0) return;
        label.text = [NSString stringWithFormat:@"%ld%%", (long)percent];
    } @catch (__unused NSException *e) {}
}

#pragma mark - 设置：延迟安装（类要等对应 bundle 加载后才存在）

// BatteryUsageUI.bundle 与 CoreRepairUI.framework 都不是设置 App 启动时加载的。
// 所以在「任意设置页 viewWillAppear」时再试装一次：
// 用户从 电池 点进「电池健康与充电」、从 通用 点进「关于本机」时，类一定已经在了。
static BOOL gTBBatteryHooksReady = NO;
static BOOL gTBSystemHealthHooksReady = NO;
static int gTBLazyRetry = 0;

static void TBTryInstallBatteryHooks(void) {
    if (gTBBatteryHooksReady) return;

    Class resource = objc_getClass("BatteryUIResourceClass");
    Class health = objc_getClass("BatteryHealthUIController");
    if (!resource && !health) return;

    NSInteger hooked = 0;
    if (resource) {
        if (TBInstallHook(resource, "batteryDataUnavailable", 2,
                          (IMP)tb_batteryDataUnavailable, (IMP *)&tb_orig_batteryDataUnavailable, YES)) hooked++;
        if (TBInstallHook(resource, "genuineBatteryStatus", 2,
                          (IMP)tb_genuineStatus, (IMP *)&tb_orig_genuineStatus, YES)) hooked++;
        if (TBInstallHook(resource, "getBatteryHealthServiceState", 2,
                          (IMP)tb_serviceState, (IMP *)&tb_orig_serviceState, YES)) hooked++;
        if (TBInstallHook(resource, "getManagementState", 2,
                          (IMP)tb_managementState, (IMP *)&tb_orig_managementState, YES)) hooked++;
        if (TBInstallHook(resource, "getBatteryMaximumCapacityPercent", 2,
                          (IMP)tb_maxPercent, (IMP *)&tb_orig_maxPercent, YES)) hooked++;
        if (TBInstallHook(resource, "getBatteryMaximumCapacityPercentWithError:", 3,
                          (IMP)tb_maxPercentErr, (IMP *)&tb_orig_maxPercentErr, YES)) hooked++;
    }
    if (health) {
        if (TBInstallHook(health, "maximumCapacityPercent", 2,
                          (IMP)tb_bhMaxPercent, (IMP *)&tb_orig_bhMaxPercent, NO)) hooked++;
        if (TBInstallHook(health, "specifiers", 2,
                          (IMP)tb_bhSpecifiers, (IMP *)&tb_orig_bhSpecifiers, NO)) hooked++;
    }
    if (hooked > 0) {
        gTBBatteryHooksReady = YES;
        TBWriteHookStatus(@"Battery", hooked, hooked);
    }
}

static void TBTryInstallSystemHealthHooks(void) {
    if (gTBSystemHealthHooksReady) return;

    Class cls = objc_getClass("SystemHealthUI");
    if (!cls) return;

    NSInteger hooked = 0;
    if (TBInstallHook(cls, "getCurrentSystemHealthInfoSpecifiers", 2,
                      (IMP)tb_healthSpecs, (IMP *)&tb_orig_healthSpecs, NO)) hooked++;
    if (TBInstallHook(cls, "isVaildCAA:", 3,
                      (IMP)tb_isValidCAA, (IMP *)&tb_orig_isValidCAA, NO)) hooked++;
    if (hooked > 0) {
        gTBSystemHealthHooksReady = YES;
        TBWriteHookStatus(@"SystemHealth", hooked, hooked);
    }
}

static void TBTryInstallPreferencesLazyHooks(void) {
    if (!TBIsPreferences()) return;
    @try {
        TBTryInstallBatteryHooks();
        TBTryInstallSystemHealthHooks();
    } @catch (__unused NSException *e) {}
}

// 每个设置页出现时都试一次；另外补几次延时重试，
// 覆盖「页面出现时 bundle 还没加载完」的极端情况（最多 6 次，绝不死循环）。
static void TBTryInstallPreferencesLazyHooksWithRetry(void) {
    TBTryInstallPreferencesLazyHooks();
    if ((gTBBatteryHooksReady && gTBSystemHealthHooksReady) || gTBLazyRetry >= 6) return;
    gTBLazyRetry++;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        TBTryInstallPreferencesLazyHooks();
    });
}

static void (*tb_orig_psViewWillAppear)(id, SEL, BOOL);
static void tb_psViewWillAppear(id self, SEL _cmd, BOOL animated) {
    if (tb_orig_psViewWillAppear) tb_orig_psViewWillAppear(self, _cmd, animated);
    TBTryInstallPreferencesLazyHooks();
}

static void (*tb_orig_psViewDidLoad)(id, SEL);
static void tb_psViewDidLoad(id self, SEL _cmd) {
    // 先装 hook，再让页面继续构建 specifiers —— 顺序不能反。
    TBTryInstallPreferencesLazyHooks();
    if (tb_orig_psViewDidLoad) tb_orig_psViewDidLoad(self, _cmd);
}

static NSArray *tb_specifiers(id self, SEL _cmd) {
    NSArray *original = tb_orig_specifiers ? tb_orig_specifiers(self, _cmd) : nil;
    if (![original isKindOfClass:[NSArray class]] || original.count == 0) return original;
    if (!TBool(kHideUnknownPart)) return original;
    if (!TBShouldFilterSpecifiers(self)) return original;

    static NSArray *cachedSource = nil;
    static NSArray *cachedResult = nil;
    if (cachedSource == original && cachedResult) return cachedResult;

    @try {
        NSMutableArray *kept = [NSMutableArray arrayWithCapacity:original.count];
        NSUInteger removed = 0;
        for (id specifier in original) {
            if (TBSpecifierLooksLikePartWarning(specifier)) {
                removed++;
                continue;
            }
            // 顺手把「峰值性能容量」那段负面结论换成正向描述
            TBFixPeakPerformanceFooter(specifier);
            [kept addObject:specifier];
        }
        // 安全阀：正常一页最多删 1~3 行（未知部件一行 + 重要电池信息一块），
        // 删太多说明匹配规则误伤，本次直接放弃。
        if (removed == 0 || removed > 6) {
            cachedSource = original;
            cachedResult = original;
            return original;
        }
        TBPatchMaximumCapacity(kept);
        cachedSource = original;
        cachedResult = kept;
        return kept;
    } @catch (__unused NSException *e) {
        return original;
    }
}

#pragma mark - 开关变更后即时刷新桌面

// 设置页里拨动开关会发出 Darwin 通知（PSSwitchCell 的 PostNotification）。
// 收到后把当前可见的 Dock / 手势横条重新刷一遍，「透明 Dock」「隐藏手势横条」
// 就不用注销了 —— 这是用户最直观感受到「开关生效了」的地方。
// 资源库属于布局级改动，仍然需要注销，设置页里已标注。
//
// ★ 1.4.0：这里加了一道「值真的变了才重画」的门槛。
//   以前任何一个开关（Safari / 电池 / 温控 / 断网…）变化都会把整个
//   SpringBoard 视图树递归走一遍 —— 几千个视图、每个都问一次 isKindOfClass。
//   那些开关跟桌面视图毫无关系，这一遍纯属浪费，现在只在
//   「透明 Dock」「隐藏手势横条」这两个值发生变化时才走。

static void TBCollectViews(UIView *root,
                           Class dockClass,
                           Class grabberClass,
                           NSMutableArray *docks,
                           NSMutableArray *grabbers) {
    if (!root) return;
    if (dockClass && [root isKindOfClass:dockClass]) [docks addObject:root];
    if (grabberClass && [root isKindOfClass:grabberClass]) [grabbers addObject:root];
    for (UIView *sub in root.subviews) {
        TBCollectViews(sub, dockClass, grabberClass, docks, grabbers);
    }
}

// -1 = 还没记录过。第一次收到通知时两个值都算「变了」，正好把当前设置应用一遍。
static int gTBLastTransparent = -1;
static int gTBLastHideBar = -1;

static BOOL TBDockVisualsNeedRefresh(void) {
    BOOL transparentOn = TBool(kTransparentDock);
    BOOL hideBarOn = TBool(kHideHomeBar);

    // 读不到偏好时（通道 0）TBool 一律返回 NO —— 那个 NO 不能当成「用户关掉了」，
    // 否则「设置刚写完、plist 还没落地」的那一瞬间会被判成「没变化」，
    // 开关就白拨了。这种情况照旧全走一遍，宁可多刷一次。
    if (TBPreferencesChannel() == 0) return YES;

    int transparent = transparentOn ? 1 : 0;
    int hideBar = hideBarOn ? 1 : 0;
    BOOL changed = (transparent != gTBLastTransparent) || (hideBar != gTBLastHideBar);
    gTBLastTransparent = transparent;
    gTBLastHideBar = hideBar;
    return changed;
}

static void TBRefreshSpringBoardVisuals(void) {
    @try {
        Class dockClass = objc_getClass("SBDockView");
        Class grabberClass = objc_getClass("SBHomeGrabberView");
        if (!dockClass && !grabberClass) return;

        NSMutableArray *docks = [NSMutableArray array];
        NSMutableArray *grabbers = [NSMutableArray array];

        UIApplication *app = [UIApplication sharedApplication];
        NSMutableArray *roots = [NSMutableArray array];

        // 不用 app.windows（iOS 15 起被弃用，编译会直接报错）。
        // 先走 connectedScenes，拿不到再用 KVC 兜底。
        @try {
            id scenes = [app valueForKey:@"connectedScenes"];
            if ([scenes isKindOfClass:[NSSet class]]) {
                for (id scene in (NSSet *)scenes) {
                    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                        [roots addObject:window];
                    }
                }
            }
        } @catch (__unused NSException *e) {}

        if (roots.count == 0) {
            @try {
                id windows = [app valueForKey:@"windows"];
                if ([windows isKindOfClass:[NSArray class]]) {
                    [roots addObjectsFromArray:(NSArray *)windows];
                }
            } @catch (__unused NSException *e) {}
        }

        for (UIView *root in roots) {
            TBCollectViews(root, dockClass, grabberClass, docks, grabbers);
        }

        for (UIView *dock in docks) TBDockApplyStyle(dock);

        BOOL hide = TBool(kHideHomeBar);
        for (UIView *grabber in grabbers) {
            if (hide) {
                grabber.alpha = 0.0;
                objc_setAssociatedObject(grabber, kTBHomeBarHiddenKey, @YES,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            } else if (objc_getAssociatedObject(grabber, kTBHomeBarHiddenKey)) {
                // 只还原我们自己藏起来的，系统自己在某些状态下收起的不要动
                grabber.alpha = 1.0;
                objc_setAssociatedObject(grabber, kTBHomeBarHiddenKey, nil,
                                         OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        }
    } @catch (__unused NSException *e) {}
}

static void TBSpringBoardPreferencesChanged(CFNotificationCenterRef center,
                                            void *observer,
                                            CFStringRef name,
                                            const void *object,
                                            CFDictionaryRef userInfo) {
    TBPreferencesInvalidate();
    if (!TBDockVisualsNeedRefresh()) return;      // 与桌面视图无关的开关：一次遍历都不做
    dispatch_async(dispatch_get_main_queue(), ^{
        TBRefreshSpringBoardVisuals();
    });
}

static BOOL gTBObservingVisualRefresh = NO;

static void TBStartVisualRefreshObserver(void) {
    if (gTBObservingVisualRefresh) return;
    gTBObservingVisualRefresh = YES;
    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBSpringBoardPreferencesChanged,
                                        (__bridge CFStringRef)TB_CHANGED,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}
}

// ★ 1.4.0：原「浮动 Dock 最近使用图标」整段（约 870 行）已删除。
//
//   删掉的内容：开关与数量的 0.6 秒快照、TBDockSnapshotInvalidate、
//   _maxSuggestions / _recentsEnabled / _numberOfRecents 的读写、
//   ivar 清单打印、几何自检（TBGeo*，会遍历整棵视图树并逐条落盘）、
//   建议模型 / 建议视图的 init hook、maxSuggestions getter、排除 Handoff、
//   TBDockApplyNow 以及开关变更的三次复核定时器。
//
//   它们只服务于「iPad 风格浮动 Dock + 最近使用图标」这一个功能。
//   功能放弃后没有任何调用方，留着只会占用 SpringBoard 启动时间，
//   并在过渡动画里留下「运行时改视图状态」的机会。

#pragma mark - 温控抑制（桌面侧只剩一条）

// 「发热降亮度 / CPU 过热降频」真正的执行者是温控服务 thermalmonitord，
// 不是桌面。所以从 1.7.0 起这件事交给独立的 iOS16ToolboxThermal.dylib
// （只注入 thermalmonitord，见 thermal/ThermalDaemon.m），
// 桌面这边只保留一条：本进程读 NSProcessInfo.thermalState 永远报 normal，
// 免得桌面自己按热状态降动效。桌面侧的读数并不会影响系统降不降频。
//
// ★ 为什么要删掉原来的 SBThermalController 探测（12 个目标）：
//   1.6.6 的真机诊断（2026-11-30 17:13，iOS 16.6.1）里 Thermal 只有 1 项 ——
//   也就是只有 NSProcessInfo 这一条命中，SBThermalController 的
//   thermalLevel / _thermalLevel / thermalPressureLevel / thermalLevelRank /
//   isThermalLevelCritical / isThermalWarningVisible / isThermalLevelWarning
//   一个都不存在。这段代码从 1.0.8 起就从来没真正接管过温控，
//   却让诊断页显示「温控 1 项」，很容易被当成「已经生效」。
//   删掉它不影响任何现有功能（那几条 hook 本来就是空的）。
void TBIInstallThermalHooks(void) {
    NSInteger attached = 0;
    Class processInfo = objc_getClass("NSProcessInfo");
    if (processInfo &&
        TBHookIntegerGetterForced(processInfo, "thermalState", NO, 0, kAntiThermal)) {
        attached++;
    }
    TBWriteHookStatus(@"Thermal", attached, 1);
}

#pragma mark - 安装入口

#define TB_TRY_HOOK(clsVar, clsName, selName, args, repl, origPtr, isClass) \
    do { \
        clsVar = objc_getClass(clsName); \
        if (clsVar) { \
            total++; \
            if (TBInstallHook(clsVar, selName, args, (IMP)(repl), (IMP *)(origPtr), isClass)) attached++; \
        } \
    } while (0)

void TBIInstallSpringBoardHooks(void) {
    NSInteger attached = 0, total = 0;
    Class cls = Nil;

    TBLog(@"sb", @"桌面进程开始安装 hook");

    TB_TRY_HOOK(cls, "SBIconController", "isAppLibraryAllowed", 2, tb_isAppLibraryAllowed, &tb_orig_isAppLibraryAllowed, NO);
    TB_TRY_HOOK(cls, "SBIconController", "isAppLibrarySupported", 2, tb_isAppLibrarySupported, &tb_orig_isAppLibrarySupported, NO);
    TB_TRY_HOOK(cls, "SBRootFolderController", "trailingCustomViewController", 2, tb_trailingCustomViewController, &tb_orig_trailingCustomViewController, NO);
    TB_TRY_HOOK(cls, "SBRootFolderView", "trailingCustomView", 2, tb_trailingCustomView, &tb_orig_trailingCustomView, NO);

    // 资源库在「桌面设置 / 搜索页」里还有一个单独的开关（AppLibraryDisabler 也会关掉它）。
    // 这个是布尔 getter，用统一的安装器：方法不存在就跳过。
    {
        Class defaultsCls = objc_getClass("SBFloatingDockDefaults");
        if (defaultsCls) {
            // 这个方法在不同系统版本上可能是实例方法、也可能是类方法，两个位置都试。
            // 但同一个 selector 只会被装上其中一个，所以计数按 1 算 ——
            // 以前按 2 算，诊断里就永远显示 9/10，看着像漏了一项。
            total += 1;
            BOOL onInstance = TBHookBOOLGetterEx(defaultsCls, "appLibraryEnabled", NO, kDisableAppLibrary);
            BOOL onClass = TBHookBOOLGetterEx(defaultsCls, "appLibraryEnabled", YES, kDisableAppLibrary);
            if (onInstance || onClass) attached++;
        }
    }

    TB_TRY_HOOK(cls, "SBHomeGrabberView", "setAlpha:", 3, tb_homeGrabberSetAlpha, &tb_orig_homeGrabberSetAlpha, NO);
    TB_TRY_HOOK(cls, "SBHomeGrabberView", "layoutSubviews", 2, tb_homeGrabberLayout, &tb_orig_homeGrabberLayout, NO);

    // 透明 Dock：只在普通 Dock（SBDockView）挂载到窗口时应用一次。
    // 不在任何排版回调里写视图状态 —— 这是 1.2.x 十一轮排查换来的一条硬约束。
    TB_TRY_HOOK(cls, "SBDockView", "didMoveToWindow", 2, tb_dockDidMoveToWindow, &tb_orig_dockDidMoveToWindow, NO);

    TB_TRY_HOOK(cls, "CCUILabeledRoundButton", "buttonTapped:", 3, tb_buttonTapped, &tb_orig_buttonTapped, NO);
    TB_TRY_HOOK(cls, "CCUIConnectivityButtonViewController", "buttonTapped:", 3, tb_ccButtonTapped, &tb_orig_ccButtonTapped, NO);

    // ★ 1.4.0：「iPad 风格浮动 Dock」与「最近使用图标」功能已移除。
    //   原来这里会按开关装上 6~7 条针对 SBFloatingDock* / SBFloatingDockSuggestions* 的
    //   hook（isFloatingDockSupported / setBackgroundView: / recentsEnabled /
    //   setRecentsEnabled: / 建议模型 init / maxSuggestions / 视图 init /
    //   shouldAddItem / dockViewDidBecomeVisible），现在一条都不装。
    //   桌面保持系统原生 Dock，不会再有任何东西去改它的布局或容量。

    // 温控抑制：hook 一直装着，是否生效由开关决定（和其它功能保持一致）。
    TBIInstallThermalHooks();

    // ★ 1.9.0：悬浮 Dock 协调器。只做预检与注册，不创建任何 UI；
    //   开关关着时它只写一行「保持系统原生 Dock」就退出。
    @try {
        TBFloatingDockStart();
    } @catch (__unused NSException *e) {}

    // 监听开关变更：透明 Dock / 手势横条改动后立即重画，不需要注销。
    TBStartVisualRefreshObserver();

    // ★ 1.9.6：系统自带 iPad 浮动 Dock（实验）。1.9.14 起这里共 6 个 hook：
    //   2 个能力位 getter、2 个最近使用开关、2 个数量 getter。
    //   1.9.13 那两条 setter hook（`setFrame:` / `setHidden:`）已删除：两份真机日志证明
    //   它们一次都没被调用过（画面形态与 1.9.12 完全一致）。侧边形态的修法改为在已有的
    //   手势 getter 里对 Dock 窗口做一次短暂隐藏，不新增任何 hook。
    //   全部只作用于 16.6.1 上确认存在的类，开关关着时一律原样转调系统实现。
    //   装在这里（而不是开关打开时再装）是为了让「拨开关 → 下一次注销即生效」，
    //   不需要在运行时动态装 hook —— 那是 1.2.x 反复出事的做法。
    TBInstallSystemFloatingDockHooks(&attached, &total);

    TBWriteHookStatus(@"SpringBoard", attached, total);
    TBLog(@"sb", @"桌面 hook 安装完成：%ld 项", (long)attached);
}

void TBIInstallPreferencesHooks(void) {
    NSInteger attached = 0, total = 0;
    Class cls = Nil;

    TB_TRY_HOOK(cls, "PSListController", "specifiers", 2, tb_specifiers, &tb_orig_specifiers, NO);

    // 第二层兜底：自定义单元格直接画文字时，从 UILabel 这一层拦。
    TB_TRY_HOOK(cls, "UILabel", "setText:", 3, tb_labelSetText, &tb_orig_labelSetText, NO);

    // 第三层兜底：有些行用 get: 回调取实时值，改 specifier 没用，只能在渲染后改 label。
    TB_TRY_HOOK(cls, "PSTableCell", "refreshCellContentsWithSpecifier:", 3,
                tb_refreshCell, &tb_orig_refreshCell, NO);

    // 延迟安装的触发点：任意设置页出现时再试装一次
    // （BatteryUsageUI.bundle / CoreRepairUI.framework 是懒加载的）。
    TB_TRY_HOOK(cls, "PSListController", "viewWillAppear:", 3,
                tb_psViewWillAppear, &tb_orig_psViewWillAppear, NO);

    // viewDidLoad 也要挂：关于本机的「部件和服务历史记录」是在 viewDidLoad 里
    // 由 PSGAboutDataSource 调 SystemHealthUI 取的，只挂 viewWillAppear 会晚一步。
    TB_TRY_HOOK(cls, "PSListController", "viewDidLoad", 2,
                tb_psViewDidLoad, &tb_orig_psViewDidLoad, NO);

    TBTryInstallPreferencesLazyHooksWithRetry();

    TBWriteHookStatus(@"Preferences", attached, total);
}

static BOOL gTBSafariInstalled = NO;

// ★ 必须保留的自动填充：账号 / 密码 / 通行密钥 / 信用卡。
//   只要 selector 名字里出现这些词，一律不接管 —— 这是明确要求：
//   「禁止网址自动填充，但账户和密码允许自动填充」。
static BOOL TBSafariIsCredentialSelector(NSString *name) {
    static NSArray<NSString *> *keep = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keep = @[@"password", @"passwd", @"credential", @"passkey", @"keychain",
                 @"credit", @"card", @"account", @"username", @"login", @"otp",
                 @"verification", @"save", @"prompt"];
    });
    for (NSString *word in keep) {
        if ([name containsString:word]) return YES;
    }
    return NO;
}

// 属于「网址 / 网页表单」自动填充的关键词。
static BOOL TBSafariIsURLSelector(NSString *name) {
    static NSArray<NSString *> *keys = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[@"url", @"website", @"webaddress", @"addressbar", @"domain",
                 @"contact", @"form", @"autocomplete", @"suggest", @"field"];
    });
    for (NSString *word in keys) {
        if ([name containsString:word]) return YES;
    }
    return NO;
}

// 挂一个具体 selector（实例方法或类方法都试一遍），成功才记进 done。
static BOOL TBSafariHookOne(Class cls, NSString *name, NSMutableSet *done) {
    if (!cls || name.length == 0) return NO;
    if ([done containsObject:name]) return NO;
    if (TBSafariIsCredentialSelector(name)) return NO;
    if (!TBSafariIsURLSelector(name)) return NO;

    BOOL ok = TBHookBOOLGetterEx(cls, name.UTF8String, NO, kDisableAutoFill);
    if (!ok) ok = TBHookBOOLGetterEx(cls, name.UTF8String, YES, kDisableAutoFill);
    if (ok) [done addObject:name];
    return ok;
}

// 兜底扫描：遍历类里所有「无参 + 返回布尔」的 getter，按名字归类。
// 这样即使某个 iOS 小版本把 selector 改了名，只要还带 url/website/contact 这类词就能接管；
// 反之带 password/credential/card 的一律跳过，绝不会误伤密码自动填充。
static NSInteger TBSafariScanClass(Class cls, BOOL asClassMethod, NSMutableSet *done) {
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return 0;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(target, &count);
    if (!methods) return 0;

    NSInteger attached = 0;
    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(methods[i]);
        if (!sel) continue;

        NSString *name = NSStringFromSelector(sel);
        if (name.length == 0 || [done containsObject:name]) continue;
        if (method_getNumberOfArguments(methods[i]) != 2) continue;

        const char *types = method_getTypeEncoding(methods[i]);
        if (!types) continue;
        char ret = types[0];
        if (ret != 'c' && ret != 'B' && ret != 'b') continue;

        if (TBSafariIsCredentialSelector(name)) continue;
        if (!TBSafariIsURLSelector(name)) continue;

        if (TBHookBOOLGetterEx(cls, name.UTF8String, asClassMethod, kDisableAutoFill)) {
            attached++;
            [done addObject:name];
        }
    }
    free(methods);
    return attached;
}

static BOOL gTBSafariCompletionReady = NO;
static int gTBSafariCompletionRetry = 0;

// ===========================================================================
// ★ 1.1.1 关键修正：地址栏补全必须钩「客户端入口」，不能钩数据库
//
// 为什么 1.0.9 / 1.1.0 完全没效果（结论来自 iOS 16 真实运行时头文件）：
//
//   Safari 地址栏的补全链路是**跨进程**的：
//
//     [Safari 进程]                                   [history 服务进程]
//     WBSURLCompletionSessionProxy  --XPC-->  WBSHistoryURLCompletionSession
//                                                    └─ WBSURLCompletionDatabase
//
//   真正做匹配的 WBSURLCompletionDatabase 实例只活在 com.apple.Safari.History
//   那个进程里。1.0.9 只钩了它的
//     -getBestMatchesForTypedString:topHits:matches:limit:forQueryID:...
//   —— 这方法在 Safari 进程里根本没人调用，于是表现为
//   「插件装上了、状态里 Safari 有数字、地址栏照旧联想」。
//
// iOS 16 客户端这一层的真实签名（SafariShared.framework，7 个参数）：
//
//   -[WBSURLCompletionSessionProxy
//        getBestMatchesForTypedString:(NSString *)typed
//                              limit:(unsigned long long)limit
//                         forQueryID:(long long)qid
//                withSearchParameters:(WBSSearchParameters *)params
//                  completionHandler:(void (^)(NSArray *, NSArray *, NSError *))handler]
//
//   -[WBSURLCompletionHistorySnapshot getBestMatchesForTypedString:...completionHandler:]
//   （同签名；SafariServices 的 _SSURLCompletionSession 是 proxy 的子类，一起覆盖）
//
// 做法：扫一遍进程里所有名字含 "URLCompletion" 的类，把它们所有
// 「以 getBestMatchesForTypedString 开头 + 返回 void + 最后一个参数是 block」
// 的方法全部接管；开关打开时直接回调「空结果」，地址栏就再也拿不到补全项。
// 参数个数用运行时读（4~9 都支持），不硬编码 —— 这样 iOS 16.0~16.7 之间的
// 签名微调也能兜住。
//
// 密码 / 通行密钥 / 信用卡的表单填充走 SFAutoFillFeatureManager 与 WebKit
// 的凭据提供者，**完全不经过这条链路**，所以「账户和密码仍可自动填充」
// 这条要求天然不受影响。
// ===========================================================================

typedef struct {
    Class cls;      // 方法定义所在的类
    SEL   sel;      // selector（全局唯一，可用 == 比较）
    IMP   orig;     // 原始实现，开关关闭时原样回落
} TBSafariCompRec;

static TBSafariCompRec gTBSafariCompRecs[32];
static int gTBSafariCompCount = 0;

// 诊断用：到底接管了哪些「类 + 方法(参数个数)」，写进状态文件。
// 有了这行，出问题时不用猜「钩上了没有、钩到哪一层」。
static NSMutableArray<NSString *> *gTBSafariHooked = nil;

static void TBSafariRecordDetail(Class cls, SEL sel, unsigned int nargs) {
    if (!gTBSafariHooked) gTBSafariHooked = [NSMutableArray array];
    if (gTBSafariHooked.count >= 16) return;
    const char *clsName = cls ? class_getName(cls) : "?";
    const char *selName = sel ? sel_getName(sel) : "?";
    [gTBSafariHooked addObject:[NSString stringWithFormat:@"%s -%s (%u)", clsName, selName, nargs]];
}

static void TBSafariWriteDetail(void) {
    if (!gTBSafariHooked.count) return;
    @try {
        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        all[@"SafariHooked"] = [gTBSafariHooked copy];
        [all writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

static IMP TBSafariCompOriginal(void *self, SEL _cmd) {
    Class cls = object_getClass((__bridge id)self);
    for (int i = 0; i < gTBSafariCompCount; i++) {
        if (gTBSafariCompRecs[i].sel == _cmd && gTBSafariCompRecs[i].cls == cls) {
            return gTBSafariCompRecs[i].orig;
        }
    }
    for (int i = 0; i < gTBSafariCompCount; i++) {   // 子类继承的情况
        if (gTBSafariCompRecs[i].sel == _cmd) return gTBSafariCompRecs[i].orig;
    }
    return NULL;
}

// 回调 block 的形状校验（1.2.3 新增，非常重要）。
//
// 为什么必须校验：1.2.2 之前，Safari 进程里根本读不到开关（channel = 0），
// 所以「拦下补全、回调一个空结果」这条路**从未被真正执行过**。
// 现在开关能读到了，它第一次会被走到，而我们对那个 block 的签名一无所知：
// 如果是 (NSArray *, NSError *) 那没事；如果带 C++ 结构体/基本类型参数，
// 按对象去调用就会把 Safari 直接打崩。所以先读 block 的 signature，
// 只接受「返回 void + 参数全是对象」的形状。
// 校验不过就不回调 —— 没有回调 = 没有补全结果，功能上仍然是禁用，但不会崩。
typedef struct {
    void *isa;
    int32_t flags;
    int32_t reserved;
    void *invoke;
    void *descriptor;
} TBBlockLayout;

// block 描述符是变长的，不能写死结构体（这一点做过本机实测）：
//   desc[0]=reserved desc[1]=size
//   有 copy/dispose（flags 的 1<<25）→ desc[2]=copy desc[3]=dispose，签名在 desc[4]
//   没有                        → 签名就在 desc[2]
// 一开始我按「永远有 copy/dispose」去读，读出来的签名是垃圾指针，
// 结果所有回调都被判成不安全 —— 但那只是解析错了，不是真的不安全。
static const char *TBSafariBlockSignature(void *block) {
    TBBlockLayout *layout = (TBBlockLayout *)block;
    if (!layout || !layout->descriptor) return NULL;
    if ((layout->flags & (1 << 30)) == 0) return NULL;      // 没有签名信息
    uintptr_t *desc = (uintptr_t *)layout->descriptor;
    int index = 2;
    if (layout->flags & (1 << 25)) index += 2;              // BLOCK_HAS_COPY_DISPOSE
    return (const char *)desc[index];
}

static BOOL TBSafariSignatureIsObjectOnly(const char *sig) {
    if (!sig || sig[0] != 'v') return NO;          // 回调必须是 void
    const char *p = sig + 1;
    while (*p >= '0' && *p <= '9') p++;             // 跳过返回值偏移
    if (p[0] != '@' || p[1] != '?') return NO;      // 第一个参数是 block 自身
    p += 2;
    while (*p >= '0' && *p <= '9') p++;
    while (*p) {
        if (*p >= '0' && *p <= '9') { p++; continue; }
        if (*p == '@') {                            // 对象参数（可能带类名）
            p++;
            if (*p == '"') {
                p++;
                while (*p && *p != '"') p++;
                if (*p == '"') p++;
            }
            continue;
        }
        return NO;                                  // { [ ( ^ d f Q … 一律不接受
    }
    return YES;
}

static BOOL TBSafariBlockSafeForEmpty(void *block) {
    if (!block) return NO;
    @try {
        const char *sig = TBSafariBlockSignature(block);
        if (!sig) return YES;                  // 读不到签名：按「可以调用」处理
        return TBSafariSignatureIsObjectOnly(sig) ? YES : NO;
    } @catch (__unused NSException *e) {}
    return YES;
}

// 给调用方一个「没有补全结果」的回调。
//   · 两个数组都给 @[]（而不是 nil）：调用方可能直接取 firstObject / count，
//     空数组比 nil 更安全，也不会被当成错误去弹提示。
//   · 必须异步回调：原始实现是 XPC 回来时才回调，调用方普遍假设
//     「这个 block 不会在方法返回前执行」（例如先置 _isLoading = YES、
//     调用完再 showSpinner）。同步回调会让它们的状态机错乱。
//   · block 先拷到堆上再异步执行，避免 stack block 提前失效
//     （__bridge 之后赋给 __strong 的 block 变量，ARC 会自动 _Block_copy）。
static void TBSafariDeliverEmpty(void *handler) {
    if (!handler) return;
    if (!TBSafariBlockSafeForEmpty(handler)) {
        // ★ 1.4.0：这条以前是裸 TBLog —— 地址栏每敲一个键都会走到这里，
        //   等于每输入一个字符就往磁盘写一行。改成 60 秒一次，行为不变。
        TBLogThrottled(@"safari", @"skip-unsafe-block", 60.0,
                       @"跳过回调：block 签名含非对象参数，按对象调用会崩");
        return;
    }
    void (^callback)(id, id, id) = (__bridge void (^)(id, id, id))handler;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        @try {
            callback(@[], @[], nil);
        } @catch (__unused NSException *e) {}
    });
}

// 参数个数 = 4 / 5 / 6 / 7 / 8 / 9 的转发器。
//
// 两条硬约束（都是在真机上会直接崩溃的坑，别改）：
//   1. 函数声明的参数个数必须和方法的「总参数个数」完全一致
//      （self + _cmd + 中间参数 + 末尾 block），少一个就会把中间那个参数
//      当成 block 去调用；
//   2. 中间参数一律声明成 void *，**不能声明成 id**。
//      这些参数里混着 unsigned long long / long long（limit、queryID），
//      声明成 id 时 ARC 会把它当成对象发 objc_retain，
//      objc_retain(10) 立刻 EXC_BAD_ACCESS 崩溃。
//      void * 不参与 ARC，寄存器原样透传，任何类型都安全。
//      （这一条做过本机 ABI 实跑验证：id 版必崩，void * 版全过。）

// 拦截 + 记日志（带上真正的方法名，日志里就能看出是谁被调用了）。
static void TBSafariBlockComp(SEL c, void *handler) {
    if (c) TBNoteSafariBlockedNamed(NSStringFromSelector(c));
    TBSafariDeliverEmpty(handler);
}

static void tb_comp_n4(void *s, SEL c, void *a1, void *h) {
    if (TBool(kDisableAutoFill)) { TBSafariBlockComp(c, h); return; }
    IMP o = TBSafariCompOriginal(s, c);
    if (o) ((void (*)(void *, SEL, void *, void *))o)(s, c, a1, h);
}

static void tb_comp_n5(void *s, SEL c, void *a1, void *a2, void *h) {
    if (TBool(kDisableAutoFill)) { TBSafariBlockComp(c, h); return; }
    IMP o = TBSafariCompOriginal(s, c);
    if (o) ((void (*)(void *, SEL, void *, void *, void *))o)(s, c, a1, a2, h);
}

static void tb_comp_n6(void *s, SEL c, void *a1, void *a2, void *a3, void *h) {
    if (TBool(kDisableAutoFill)) { TBSafariBlockComp(c, h); return; }
    IMP o = TBSafariCompOriginal(s, c);
    if (o) ((void (*)(void *, SEL, void *, void *, void *, void *))o)(s, c, a1, a2, a3, h);
}

// iOS 16 的 WBSURLCompletionSessionProxy / WBSURLCompletionHistorySnapshot 走这条：
// (self, _cmd, typed, limit, queryID, searchParameters, block)
static void tb_comp_n7(void *s, SEL c, void *a1, void *a2, void *a3, void *a4, void *h) {
    if (TBool(kDisableAutoFill)) { TBSafariBlockComp(c, h); return; }
    IMP o = TBSafariCompOriginal(s, c);
    if (o) ((void (*)(void *, SEL, void *, void *, void *, void *, void *))o)(s, c, a1, a2, a3, a4, h);
}

static void tb_comp_n8(void *s, SEL c, void *a1, void *a2, void *a3, void *a4, void *a5, void *h) {
    if (TBool(kDisableAutoFill)) { TBSafariBlockComp(c, h); return; }
    IMP o = TBSafariCompOriginal(s, c);
    if (o) ((void (*)(void *, SEL, void *, void *, void *, void *, void *, void *))o)(s, c, a1, a2, a3, a4, a5, h);
}

static void tb_comp_n9(void *s, SEL c, void *a1, void *a2, void *a3, void *a4, void *a5, void *a6, void *h) {
    if (TBool(kDisableAutoFill)) { TBSafariBlockComp(c, h); return; }
    IMP o = TBSafariCompOriginal(s, c);
    if (o) ((void (*)(void *, SEL, void *, void *, void *, void *, void *, void *, void *))o)(s, c, a1, a2, a3, a4, a5, a6, h);
}

// 挂一个具体的补全方法。只有「返回 void + 最后一个参数是 block」才接管，
// 其它一律放弃 —— 宁可不生效，也绝不把别的方法改坏。
//
// 为什么必须校验「最后一个」而不是「含有 block」：
// 转发器是按「block 在末尾」写的，如果某个变体把 block 放在中间、
// 后面还有参数，按末尾去读就会把一个普通对象当成 block 调用 → 崩溃。
static BOOL TBSafariLastArgIsBlock(const char *types) {
    if (!types) return NO;
    const char *last = NULL;
    for (const char *p = types; (p = strstr(p, "@?")) != NULL; p += 2) last = p;
    if (!last) return NO;
    const char *q = last + 2;                 // 后面只允许跟参数偏移数字
    while (*q >= '0' && *q <= '9') q++;
    return (*q == '\0');
}

static BOOL TBSafariInstallCompletionMethod(Class cls, SEL sel) {
    if (!cls || !sel) return NO;
    if (gTBSafariCompCount >= (int)(sizeof(gTBSafariCompRecs) / sizeof(gTBSafariCompRecs[0]))) return NO;

    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;

    unsigned int nargs = method_getNumberOfArguments(method);
    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] != 'v') return NO;      // 必须返回 void
    if (!TBSafariLastArgIsBlock(types)) return NO; // 最后一个参数必须是 block

    IMP replacement = NULL;
    switch (nargs) {
        case 4: replacement = (IMP)tb_comp_n4; break;
        case 5: replacement = (IMP)tb_comp_n5; break;
        case 6: replacement = (IMP)tb_comp_n6; break;
        case 7: replacement = (IMP)tb_comp_n7; break;
        case 8: replacement = (IMP)tb_comp_n8; break;
        case 9: replacement = (IMP)tb_comp_n9; break;
        default: return NO;
    }

    IMP original = NULL;
    if (!TBInstallHook(cls, sel_getName(sel), nargs, replacement, &original, NO)) return NO;

    gTBSafariCompRecs[gTBSafariCompCount].cls = cls;
    gTBSafariCompRecs[gTBSafariCompCount].sel = sel;
    gTBSafariCompRecs[gTBSafariCompCount].orig = original;
    gTBSafariCompCount++;
    TBSafariRecordDetail(cls, sel, nargs);
    return YES;
}

// 扫描进程里所有 *URLCompletion* 类，接管它们的补全入口。
// 返回成功挂载的方法个数；0 表示这轮还没拿到（类可能还没加载）。
static NSInteger TBSafariHookCompletionClasses(void) {
    NSInteger hooked = 0;

    unsigned int total = 0;
    Class *classes = objc_copyClassList(&total);
    if (!classes) return 0;

    for (unsigned int i = 0; i < total; i++) {
        Class cls = classes[i];
        const char *name = cls ? class_getName(cls) : NULL;
        if (!name || !strstr(name, "URLCompletion")) continue;

        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        if (!methods) continue;

        for (unsigned int j = 0; j < count; j++) {
            SEL sel = method_getName(methods[j]);
            const char *selName = sel ? sel_getName(sel) : NULL;
            if (!selName) continue;
            // 只认公开入口；服务端私有的 -_getBestMatchesForTypedString: 不在其列
            // （用 sizeof 算长度，避免手数错一个字符就整段失效）
            if (strncmp(selName,
                        "getBestMatchesForTypedString",
                        sizeof("getBestMatchesForTypedString") - 1) != 0) continue;
            if (TBSafariInstallCompletionMethod(cls, sel)) hooked++;
        }
        free(methods);
    }
    free(classes);
    return hooked;
}

// ===========================================================================
// ★ 1.1.2：MobileSafariUI 进程内的 provider 层 + 地址栏 UI 层
//
// iOS 16 的地址栏补全在 MobileSafari 里是这样接的（运行时头文件实证）：
//
//   CompletionList
//     └─ URLCompletionProvider          ← 客户端入口，就在 MobileSafariUI 里
//          └─ URLCompletionDatabase      ← : WBSURLCompletionDatabase（进程内）
//
// 1.1.1 钩的 WBSURLCompletionSessionProxy 只有**别的**客户端才用，
// 在 MobileSafari 里装它等于白装 —— 所以「装了、也报挂载成功，却一点效果没有」。
//
// 这一层接管 URLCompletionProvider 的四个出口，开关打开时一律返回空数组：
//   -completionsForQuery:isCFSearch:          ← CompletionList 真正取数据的地方
//   -completionsForQuery:
//   -findCompletionsForKey:isCFSearch:
//   -_doUpdateForPrefix:withSearchParameters:
//
// 再往上（UI 层）掐住「自动把网址填满」那一步：地址栏里被补全成完整网址，
// 靠的是 top hit 反射 —— UnifiedField 的 -_allowsReflectedTopHit /
// -_setTopHit: / -_topHitForCurrentText。这一层跟 provider 互不依赖，
// 即便某个小版本把 provider 的方法名改了，输入框也不会再自动补全。
//
// 密码 / 通行密钥 / 信用卡走 WebKit 的凭据提供者，完全不经过这两层。
// ===========================================================================

typedef struct {
    Class cls;
    SEL   sel;
    IMP   orig;
    BOOL  nilResult;      // 拦截时返回 nil（对象）还是 @[]（数组）
} TBSafariObjRec;

static TBSafariObjRec gTBSafariObjRecs[64];
static int gTBSafariObjCount = 0;

static TBSafariObjRec *TBSafariObjFind(void *self, SEL _cmd) {
    Class cls = object_getClass((__bridge id)self);
    for (int i = 0; i < gTBSafariObjCount; i++) {
        if (gTBSafariObjRecs[i].sel == _cmd && gTBSafariObjRecs[i].cls == cls) return &gTBSafariObjRecs[i];
    }
    for (int i = 0; i < gTBSafariObjCount; i++) {   // 继承来的实现
        if (gTBSafariObjRecs[i].sel == _cmd) return &gTBSafariObjRecs[i];
    }
    return NULL;
}

// 中间参数一律 void *：这些参数里混着 BOOL / unsigned long long，
// 声明成 id 会被 ARC 插 retain（见上面 tb_comp_nX 的教训）。
static id TBSafariObjForward(void *s, SEL c, unsigned int nargs,
                             void *a1, void *a2, void *a3) {
    TBSafariObjRec *rec = TBSafariObjFind(s, c);

    if (TBool(kDisableAutoFill)) {
        TBNoteSafariBlockedNamed(NSStringFromSelector(c));
        return (rec && rec->nilResult) ? nil : @[];
    }
    if (!rec || !rec->orig) return nil;

    switch (nargs) {
        case 0: return ((id (*)(void *, SEL))rec->orig)(s, c);
        case 1: return ((id (*)(void *, SEL, void *))rec->orig)(s, c, a1);
        case 2: return ((id (*)(void *, SEL, void *, void *))rec->orig)(s, c, a1, a2);
        case 3: return ((id (*)(void *, SEL, void *, void *, void *))rec->orig)(s, c, a1, a2, a3);
        default: return nil;
    }
}

static id tb_safari_obj0(void *s, SEL c) {
    return TBSafariObjForward(s, c, 0, NULL, NULL, NULL);
}
static id tb_safari_obj1(void *s, SEL c, void *a1) {
    return TBSafariObjForward(s, c, 1, a1, NULL, NULL);
}
static id tb_safari_obj2(void *s, SEL c, void *a1, void *a2) {
    return TBSafariObjForward(s, c, 2, a1, a2, NULL);
}
static id tb_safari_obj3(void *s, SEL c, void *a1, void *a2, void *a3) {
    return TBSafariObjForward(s, c, 3, a1, a2, a3);
}

// 只接管「返回对象」的方法；参数个数 0~3，超出就放弃。
static BOOL TBSafariInstallObjHook(Class cls, const char *selName, BOOL nilResult) {
    if (!cls || !selName) return NO;
    if (gTBSafariObjCount >= (int)(sizeof(gTBSafariObjRecs) / sizeof(gTBSafariObjRecs[0]))) return NO;

    SEL sel = sel_registerName(selName);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;

    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] != '@') return NO;

    unsigned int nargs = method_getNumberOfArguments(method) - 2;
    if (nargs > 3) return NO;

    IMP replacement = NULL;
    switch (nargs) {
        case 0: replacement = (IMP)tb_safari_obj0; break;
        case 1: replacement = (IMP)tb_safari_obj1; break;
        case 2: replacement = (IMP)tb_safari_obj2; break;
        case 3: replacement = (IMP)tb_safari_obj3; break;
        default: return NO;
    }

    IMP original = NULL;
    if (!TBInstallHook(cls, selName, nargs + 2, replacement, &original, NO)) return NO;

    gTBSafariObjRecs[gTBSafariObjCount].cls = cls;
    gTBSafariObjRecs[gTBSafariObjCount].sel = sel;
    gTBSafariObjRecs[gTBSafariObjCount].orig = original;
    gTBSafariObjRecs[gTBSafariObjCount].nilResult = nilResult;
    gTBSafariObjCount++;
    TBSafariRecordDetail(cls, sel, nargs + 2);
    return YES;
}

// ---- 吞掉「设置补全文本」这类 void setter（1.2.2）----
// 上面那些 hook 都要求「返回对象」；而「把补全内容写进输入框」很可能是
// 一个返回 void 的 setter（setCompletionText: / _setReflectedTopHit: …）。
// 名字不知道，但形状好认：一个参数、返回 void、名字里带 Completion / Reflected / TopHit。
// 开关打开时直接不转交 = 系统算出了补全也落不到输入框上。
typedef struct {
    Class cls;
    SEL   sel;
    IMP   orig;
} TBSafariVoidRec;

static TBSafariVoidRec gTBSafariVoidRecs[32];
static int gTBSafariVoidCount = 0;

static void tb_safari_void1(void *s, SEL c, void *a1) {
    Class cls = object_getClass((__bridge id)s);
    IMP orig = NULL;
    for (int i = 0; i < gTBSafariVoidCount; i++) {
        if (gTBSafariVoidRecs[i].sel == c && gTBSafariVoidRecs[i].cls == cls) {
            orig = gTBSafariVoidRecs[i].orig;
            break;
        }
    }
    if (!orig) {
        for (int i = 0; i < gTBSafariVoidCount; i++) {
            if (gTBSafariVoidRecs[i].sel == c) { orig = gTBSafariVoidRecs[i].orig; break; }
        }
    }
    if (TBool(kDisableAutoFill)) {
        TBNoteSafariBlockedNamed(NSStringFromSelector(c));
        return;                       // 不设置 = 不补全
    }
    if (orig) ((void (*)(void *, SEL, void *))orig)(s, c, a1);
}

static BOOL TBSafariInstallVoidSetterHook(Class cls, const char *selName) {
    if (!cls || !selName) return NO;
    if (gTBSafariVoidCount >= (int)(sizeof(gTBSafariVoidRecs) / sizeof(gTBSafariVoidRecs[0]))) return NO;

    SEL sel = sel_registerName(selName);
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) return NO;
    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] != 'v') return NO;              // 只接 void
    if (method_getNumberOfArguments(method) != 3) return NO; // self + _cmd + 1 个参数

    IMP original = NULL;
    if (!TBInstallHook(cls, selName, 3, (IMP)tb_safari_void1, &original, NO)) return NO;

    gTBSafariVoidRecs[gTBSafariVoidCount].cls = cls;
    gTBSafariVoidRecs[gTBSafariVoidCount].sel = sel;
    gTBSafariVoidRecs[gTBSafariVoidCount].orig = original;
    gTBSafariVoidCount++;
    TBSafariRecordDetail(cls, sel, 3);
    return YES;
}

static NSInteger TBSafariHookProviderLayer(void) {
    Class provider = objc_getClass("URLCompletionProvider");
    if (!provider) return 0;

    NSInteger hooked = 0;
    if (TBSafariInstallObjHook(provider, "completionsForQuery:isCFSearch:", NO)) hooked++;
    if (TBSafariInstallObjHook(provider, "completionsForQuery:", NO)) hooked++;
    if (TBSafariInstallObjHook(provider, "findCompletionsForKey:isCFSearch:", NO)) hooked++;
    // 返回类型不确定（头文件只写 id），给 nil 比给空数组更安全：
    // 谁调 -count / -firstObject 都不会出事，也不会被当成「有结果」。
    if (TBSafariInstallObjHook(provider, "_doUpdateForPrefix:withSearchParameters:", YES)) hooked++;

    // CompletionList 里「top hit 是哪一条」也是单独一个出口。
    if (TBSafariInstallObjHook(objc_getClass("CompletionList"), "topHitForString:", YES)) hooked++;
    return hooked;
}

// ---- 地址栏：不让 top hit 被「反射」进输入框 ----
static void (*tb_orig_setTopHit)(id, SEL, id);
static void tb_setTopHit(id self, SEL _cmd, id item) {
    if (TBool(kDisableAutoFill)) { TBNoteSafariBlockedNamed(@"_setTopHit:"); return; }   // 不设置 = 不补全
    if (tb_orig_setTopHit) tb_orig_setTopHit(self, _cmd, item);
}

static void (*tb_orig_setReflectedItem)(id, SEL, id);
static void tb_setReflectedItem(id self, SEL _cmd, id item) {
    if (TBool(kDisableAutoFill)) { TBNoteSafariBlockedNamed(@"setReflectedItem:"); return; }
    if (tb_orig_setReflectedItem) tb_orig_setReflectedItem(self, _cmd, item);
}

static NSInteger TBSafariHookFieldLayer(void) {
    Class field = objc_getClass("UnifiedField");
    if (!field) return 0;

    // TBHookBoolGetterForced 内部不判重：重试时再跑一遍会把我们自己的 block
    // 再包一层（越包越深），所以这一层只装一次。
    static BOOL gTBSafariFieldDone = NO;
    if (gTBSafariFieldDone) return 0;

    NSInteger hooked = 0;
    if (TBHookBoolGetterForced(field, "_allowsReflectedTopHit", NO, NO, kDisableAutoFill)) hooked++;
    if (TBInstallHook(field, "setReflectedItem:", 3, (IMP)tb_setReflectedItem,
                      (IMP *)&tb_orig_setReflectedItem, NO)) hooked++;
    if (TBInstallHook(field, "_setTopHit:", 3, (IMP)tb_setTopHit,
                      (IMP *)&tb_orig_setTopHit, NO)) hooked++;
    if (TBSafariInstallObjHook(field, "_topHitForCurrentText", YES)) hooked++;

    if (hooked > 0) gTBSafariFieldDone = YES;
    return hooked;
}

// ===========================================================================
// ---- 1.2.2：按关键字扫全进程，不再点名 ----
//
// 前几版全是「点名」：objc_getClass("URLCompletionProvider")、
// objc_getClass("UnifiedField")。iOS 16.6.1 上只要真实类名差一个前缀
// （_SFURLCompletionProvider / WBSURLCompletionProvider / SFUnifiedField…），
// 就会 objc_getClass 返回 nil，然后**静默地一项都不装**，日志里只留下
// 「接管 0 个」——看起来和「Safari 没注入」一模一样。
//
// 这里改成扫一遍运行时，按类名关键字 + 方法名关键字命中，全都接管。
// 仍然只做两件事：开关打开时返回空 / 返回 NO；开关关掉时原样转发。
// ===========================================================================
static NSInteger TBSafariHookFamilies(void) {
    static BOOL done = NO;
    if (done) return 0;
    done = YES;

    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return 0;

    static const char *providerKeys[]  = { "CompletionProvider", "URLCompletion", "CompletionList" };
    static const char *providerSels[]  = { "completionsForQuery", "findCompletionsFor",
                                           "topHitForString", "bestMatchForString" };
    static const char *fieldKeys[]     = { "UnifiedField", "URLField", "AddressField" };
    static const char *fieldBoolSels[] = { "_allowsReflectedTopHit", "allowsReflectedTopHit",
                                           "isReflectedTopHitAllowed" };
    static const char *fieldObjSels[]  = { "_topHitForCurrentText", "reflectedItem",
                                           "_completionText", "inlineCompletionText",
                                           "currentCompletionText" };

    // 已经由「点名」那几层处理过的类，别再包一次 —— 重复安装会把我们自己的
    // 实现当成 original 抓走，一调用就无限递归。
    static const char *skipClasses[] = { "URLCompletionProvider", "CompletionList", "UnifiedField" };

    NSInteger hooked = 0;
    for (unsigned int i = 0; i < classCount; i++) {
        Class klass = classes[i];
        const char *cname = klass ? class_getName(klass) : NULL;
        if (!cname || cname[0] == '\0') continue;

        BOOL skip = NO;
        for (size_t k = 0; k < sizeof(skipClasses) / sizeof(skipClasses[0]); k++) {
            if (strcmp(cname, skipClasses[k]) == 0) { skip = YES; break; }
        }
        if (skip) continue;

        BOOL isProvider = NO, isField = NO;
        for (size_t k = 0; k < sizeof(providerKeys) / sizeof(providerKeys[0]); k++) {
            if (strstr(cname, providerKeys[k])) { isProvider = YES; break; }
        }
        if (!isProvider) {
            for (size_t k = 0; k < sizeof(fieldKeys) / sizeof(fieldKeys[0]); k++) {
                if (strstr(cname, fieldKeys[k])) { isField = YES; break; }
            }
        }
        if (!isProvider && !isField) continue;

        // 只扫类自己声明的方法：父类的方法由父类那一轮负责。
        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(klass, &methodCount);
        if (methods) {
            for (unsigned int j = 0; j < methodCount; j++) {
                SEL sel = method_getName(methods[j]);
                const char *sname = sel ? sel_getName(sel) : NULL;
                if (!sname) continue;
                NSString *readable = [NSString stringWithUTF8String:sname];
                if (readable && TBSafariIsCredentialSelector(readable)) continue;   // 密码相关一律不碰

                if (isProvider) {
                    BOOL hit = NO;
                    for (size_t k = 0; k < sizeof(providerSels) / sizeof(providerSels[0]); k++) {
                        if (strstr(sname, providerSels[k])) { hit = YES; break; }
                    }
                    if (!hit) continue;
                    // 1.2.3：返回类型要分开对待 ——
                    //   completions… / findCompletions… 返回的是数组 → 给 @[] 最自然；
                    //   topHit… / bestMatch… 返回的是「单条匹配对象」，塞一个 NSArray
                    //   进去，调用方一旦对它发 -urlString 之类就是 unrecognized selector。
                    //   这两类一律返回 nil。
                    BOOL single = (strstr(sname, "topHit") != NULL) || (strstr(sname, "bestMatch") != NULL);
                    if (TBSafariInstallObjHook(klass, sname, single)) hooked++;
                    continue;
                }

                BOOL hitBool = NO, hitObj = NO;
                for (size_t k = 0; k < sizeof(fieldBoolSels) / sizeof(fieldBoolSels[0]); k++) {
                    if (strcmp(sname, fieldBoolSels[k]) == 0) { hitBool = YES; break; }
                }
                if (!hitBool) {
                    for (size_t k = 0; k < sizeof(fieldObjSels) / sizeof(fieldObjSels[0]); k++) {
                        if (strstr(sname, fieldObjSels[k])) { hitObj = YES; break; }
                    }
                }
                if (hitBool) {
                    if (TBHookBoolGetterForced(klass, sname, NO, NO, kDisableAutoFill)) hooked++;
                } else if (hitObj) {
                    if (TBSafariInstallObjHook(klass, sname, YES)) hooked++;
                } else if (strncmp(sname, "set", 3) == 0 &&
                           (strstr(sname, "Completion") || strstr(sname, "Reflected") ||
                            strstr(sname, "TopHit") || strstr(sname, "Suggest"))) {
                    // 「把补全写进输入框」的 setter：开关打开时整条吞掉。
                    if (TBSafariInstallVoidSetterHook(klass, sname)) hooked++;
                }
            }
            free(methods);
        }
    }
    free(classes);
    return hooked;
}

// ---- 第 2 层：进程内数据库 ----
// iOS 16 的 MobileSafariUI 里有一个 `URLCompletionDatabase : WBSURLCompletionDatabase`，
// URLCompletionProvider 就是拿它做匹配的，所以这一层在 Safari 进程里**真的会被调用**
// （1.1.0 说它「只活在 history 服务进程」是错的，那个是 SafariShared 里的同名基类实例）。
// 它在 provider 下面，属于第三道保险：provider 那层被改名掉了也能兜住。
// 开关打开时把两个出参向量清空；关闭时原样交还系统（可逆）。
// ★ 出参 topHits / matches 到底是不是对象，这里**不动它**：
//   头文件把同族的私有方法写成 void*、把这两个写成 id*，两种可能都说得通：
//   · 如果真是 id*（NSArray **）→ 写 nil 是对的；
//   · 如果是 WTF::Vector<RefPtr<...>>* → 写 nil 会把 m_buffer 清掉而 m_size
//     还是 3，调用方按 size 遍历直接崩；按偏移改 size 又可能把指针写坏。
//   所以开关打开时**直接返回、一个字节都不写**：
//   调用方自己传进来的出参本来就是 nil / 空向量，不填就是「没有结果」，
//   这在两种布局下都安全。这一层只是 provider 下面的保险，不需要它承担主逻辑。

static void (*tb_orig_bestMatches)(id, SEL, id, id *, id *, unsigned long long, long long, id);
static void tb_bestMatches(id self, SEL _cmd, id typed, id *topHits, id *matches,
                           unsigned long long limit, long long queryID, id parameters) {
    if (TBool(kDisableAutoFill)) {
        TBNoteSafariBlockedNamed(@"URLCompletionDatabase.getBestMatches");
        return;                       // 不填任何结果 = 没有补全项
    }
    if (tb_orig_bestMatches) {
        tb_orig_bestMatches(self, _cmd, typed, topHits, matches, limit, queryID, parameters);
    }
}

// iOS 17+ 多了一个 filterResultsUsingProfileIdentifier: 参数
static void (*tb_orig_bestMatchesProfile)(id, SEL, id, id, id *, id *, unsigned long long, long long, id);
static void tb_bestMatchesProfile(id self, SEL _cmd, id typed, id profile, id *topHits, id *matches,
                                  unsigned long long limit, long long queryID, id parameters) {
    if (TBool(kDisableAutoFill)) {
        TBNoteSafariBlockedNamed(@"URLCompletionDatabase.getBestMatches(profile)");
        return;
    }
    if (tb_orig_bestMatchesProfile) {
        tb_orig_bestMatchesProfile(self, _cmd, typed, profile, topHits, matches, limit, queryID, parameters);
    }
}

static BOOL TBInstallSafariCompletionHooks(void) {
    if (gTBSafariCompletionReady) return YES;

    Class db = objc_getClass("WBSURLCompletionDatabase");
    if (!db) return NO;

    NSInteger hooked = 0;
    if (TBInstallHook(db,
                      "getBestMatchesForTypedString:topHits:matches:limit:forQueryID:withSearchParameters:",
                      8, (IMP)tb_bestMatches, (IMP *)&tb_orig_bestMatches, NO)) hooked++;
    if (TBInstallHook(db,
                      "getBestMatchesForTypedString:filterResultsUsingProfileIdentifier:topHits:matches:limit:forQueryID:withSearchParameters:",
                      9, (IMP)tb_bestMatchesProfile, (IMP *)&tb_orig_bestMatchesProfile, NO)) hooked++;

    if (hooked > 0) gTBSafariCompletionReady = YES;
    return hooked > 0;
}

// ★ 1.4.0：删除了 TBSafariDumpCandidates（全进程类清单转储）。
//
//   它会 objc_copyClassList 扫一遍所有类、再逐个 class_copyMethodList，
//   然后把最多 60 行写进日志。这是纯诊断用途 —— 当时是为了在「靠头文件猜
//   方法名」的阶段让设备自己报出真实方法名。现在关键类都已经显式接管，
//   它的信息价值抵不上启动时那一次全表扫描，直接去掉。

// 每一层「累计」接管了多少项。
//
// ★ 1.2.4 修正：原来上报的是「本轮新增」。第一轮 5/4/3/5 报得很好，
//   第二轮所有类都已经挂过了，TBInstallHook 一律返回 NO → 本轮新增 0 →
//   四条 0 把前面的数字整个覆盖掉，诊断页于是显示「分层接管 0 · 0 · 0 · 0」，
//   和「已拦截 5 次」自相矛盾。累计值只增不减，才是「这一层到底有没有钩到」。
static NSInteger gTBSafariLayerTotal[4] = { 0, 0, 0, 0 };

static void TBSafariNoteLayer(int layer, NSInteger added) {
    if (layer < 0 || layer > 3) return;
    if (added > 0) gTBSafariLayerTotal[layer] += added;
    if (gTBSafariLayerTotal[layer] < 0) gTBSafariLayerTotal[layer] = 0;
    @try { TBNoteSafariLayerCount(layer, gTBSafariLayerTotal[layer]); }
    @catch (__unused NSException *e) {}
}

void TBIInstallSafariHooks(void) {
    if (gTBSafariInstalled) return;

    static int gTBSafariRound = 0;
    gTBSafariRound++;

    NSInteger attached = 0;

    if (gTBSafariRound == 1) {
        TBLog(@"safari", @"==== Safari 进程开始安装（%@ · iOS %@）====",
              TBProcessName(), [[UIDevice currentDevice] systemVersion]);
        BOOL on = TBool(kDisableAutoFill);
        int channel = TBPreferencesChannel();
        TBLog(@"safari", @"开关=%@ · 偏好读取通道=%d（0=读不到 1=CFPreferences 2=任意用户 3=直读 plist 4=通知通道 5=沙盒兜底）",
              on ? @"开" : @"关", channel);
        if (channel == 0) {
            TBLog(@"safari", @"★ 读不到开关值：在这个进程里做什么都不会生效，先解决读取问题");
        }
        if (TBStateChannelValid()) {
            TBLog(@"safari", @"跨沙盒状态通道已就绪（1.2.3）");
        }
    }

    // ① 客户端层：MobileSafariUI 的 URLCompletionProvider（真正取数据的地方）。
    //    这一层才是 iOS 16 的地址栏补全入口，见上面的长注释。
    NSInteger providerHooks = TBSafariHookProviderLayer();
    attached += providerHooks;
    TBSafariNoteLayer(0, providerHooks);

    // ①-b 地址栏 UI 层：不让 top hit 被「反射」成完整网址。
    NSInteger fieldHooks = TBSafariHookFieldLayer();
    attached += fieldHooks;
    TBSafariNoteLayer(1, fieldHooks);

    // ①-c 兼容层：别的客户端（SafariServices 等）走 proxy / snapshot 的情况。
    //     对 MobileSafari 无效，但留着不冲突、也不改坏任何东西。
    NSInteger clientHooks = TBSafariHookCompletionClasses();
    attached += clientHooks;
    TBSafariNoteLayer(2, clientHooks);

    // ①-c2 按关键字扫全进程（1.2.2）：类名只要带 CompletionProvider / URLCompletion /
    //      CompletionList / UnifiedField / URLField / AddressField 就接管。
    //      这一层才是「不管苹果怎么改前缀都能撞上」的那一层。
    NSInteger familyHooks = TBSafariHookFamilies();
    attached += familyHooks;
    TBSafariNoteLayer(3, familyHooks);

    // ①-d 最底层：进程内 WBSURLCompletionDatabase（provider 下面那道保险）。
    if (TBInstallSafariCompletionHooks()) attached += 1;

    // ② 表单 / 联系信息自动填充。注意：密码、通行密钥、信用卡相关的 selector
    //    一律跳过（TBSafariIsCredentialSelector），这是明确要求保留的能力。
    //
    // ★ 这一段只做一次：TBHookBOOLGetterEx 内部不判重复，重试时再跑一遍
    //   会把我们自己的 block 再包一层（越包越深），所以必须用标志位挡住。
    static BOOL gTBSafariFormHooksDone = NO;
    Class cls = gTBSafariFormHooksDone ? Nil : objc_getClass("SFAutoFillFeatureManager");
    if (cls) {
        NSMutableSet *done = [NSMutableSet set];

        const char *candidates[] = {
            "isContactAutoFillEnabled",
            "isContactInfoAutoFillEnabled",
            "isAutoFillContactEnabled",
            "isAutoFillURLEnabled",
            "isURLAutoFillEnabled",
            "isWebsiteAutoFillEnabled",
            "isAddressBarAutoFillEnabled",
            "shouldAutoFillURL",
            "isURLCompletionEnabled",
            "isURLSuggestionsEnabled",
            "isFormAutoFillEnabled"
        };
        for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
            NSString *candidate = [NSString stringWithUTF8String:candidates[i]];
            if (TBSafariHookOne(cls, candidate, done)) attached++;
        }

        attached += TBSafariScanClass(cls, NO, done);
        attached += TBSafariScanClass(cls, YES, done);
        gTBSafariFormHooksDone = YES;
    }

    // 补全入口所在的框架可能是懒加载的（SafariShared / SafariServices 不一定在
    // 启动瞬间就全部 dlopen 进来）：
    //   · 一个都没挂上 → 继续重试（最多 20 轮，约 2 分钟）；
    //   · 已经有战果   → 再补两轮，防止另一个类稍后才加载（例如 snapshot）。
    // 状态里报的是「累计挂载数」，避免后几轮 0 项把前面的成果覆盖成 0。
    static NSInteger gTBSafariAttachedTotal = 0;
    static int gTBSafariExtraRetry = 0;
    static int gTBSafariSlowRetry = 0;
    gTBSafariAttachedTotal += attached;

    // 诊断：Safari 是沙盒进程，先确认它到底能不能读到开关值，
    // 以及退让到了哪条通道（1=CFPreferences 2=任意用户 3=直读 plist 0=读不到）。
    // 这个结果会让桌面写进状态文件，设置页据此提示 —— channel 0 意味着
    // 在 Safari 里做什么都不会生效，不要再靠猜。
    @try {
        // ★ 分成两句，不要写成 TBNoteSafariPrefState(TBPreferencesChannel(), TBool(...))：
        //   C 语言里函数实参的求值顺序是未定义的，右结合时 TBool() 先跑（它才会
        //   更新通道号），左结合时 TBPreferencesChannel() 先跑，拿到的是上一次的
        //   旧通道号 —— 诊断里就会出现「关 · 通道 0」这种自相矛盾的记录。
        BOOL prefOn = TBool(kDisableAutoFill);
        int prefChannel = TBPreferencesChannel();
        TBNoteSafariPrefState(prefChannel, prefOn);
    } @catch (__unused NSException *e) {}

    BOOL shouldRetry = NO;
    int64_t delay = 0;
    BOOL coreReady = (providerHooks > 0) || (clientHooks > 0) || (familyHooks > 0) || (fieldHooks > 0);
    if (coreReady) {
        if (gTBSafariExtraRetry < 2) {
            gTBSafariExtraRetry++;
            shouldRetry = YES;
            delay = 3 * gTBSafariExtraRetry;
        }
    } else if (gTBSafariCompletionRetry < 20) {
        gTBSafariCompletionRetry++;
        shouldRetry = YES;
        delay = (int64_t)lround(1.5 * gTBSafariCompletionRetry);
        if (delay > 8) delay = 8;            // 上限 8 秒
    } else if (gTBSafariSlowRetry < 30) {
        // 20 轮（约 2 分钟）还没找到类，说明框架是真懒加载。
        // 这里不放弃，改成每 20 秒轻量重试一次（objc_getClass 而已，几乎不耗电），
        // 直到用户关掉 Safari。1.1.2 之前是直接放弃 → 之后再也不装，等于白装。
        gTBSafariSlowRetry++;
        shouldRetry = YES;
        delay = 20;
    }

    if (shouldRetry) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
            TBIInstallSafariHooks();
        });
        TBWriteHookStatus(@"Safari", gTBSafariAttachedTotal, gTBSafariAttachedTotal);
        TBSafariWriteDetail();
        // 把「这一轮装了几项」用 Darwin 通知报给桌面：即使 Safari 写不了盘、
        // tbnetd 也没转发成功，桌面日志里也一定会出现这一行。
        TBNoteSafariHookCount(gTBSafariAttachedTotal);
        return;                              // 不标记完成，等下一轮
    }

    gTBSafariInstalled = YES;
    TBWriteHookStatus(@"Safari", gTBSafariAttachedTotal, gTBSafariAttachedTotal);
    TBSafariWriteDetail();
    TBNoteSafariHookCount(gTBSafariAttachedTotal);
    TBLog(@"safari", @"安装结束：累计接管 %ld 项（开关=%@）",
          (long)gTBSafariAttachedTotal, TBool(kDisableAutoFill) ? @"开" : @"关");
}
