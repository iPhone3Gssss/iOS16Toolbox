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
// 1.9.19：锁屏状态（notify_get_state）、私有框架兜底（dlopen）、后台队列里的短等待（usleep）。
#include <notify.h>
#include <dlfcn.h>
#include <unistd.h>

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

#pragma mark - 锁屏底部手势横条（CoverSheet）

// ★ 1.9.24：锁屏那条横条不是 SBHomeGrabberView。
//
//   桌面和应用内用的是 SpringBoard 的 SBHomeGrabberView（应用场景外层还包一层
//   SBHomeGrabberRotationView）；锁屏用的是 CoverSheet.framework 自己的
//   CSHomeAffordanceView，由 CSHomeAffordanceViewController 承载
//   （该类的 -_canShowWhileLocked 返回 YES，就是锁屏专用）。
//
//   两个类是不同框架里的独立实现、互不继承，所以上面那两条 hook 永远碰不到锁屏。
//   依据（可复核）：
//     · iOS 16.4 SDK 的 CoverSheet.tbd 导出 CSHomeAffordanceView /
//       CSHomeAffordanceViewController / CSHomeAffordanceComponent；
//       SpringBoard.tbd 导出 SBHomeGrabberView 与 SBDashBoardHomeAffordanceController。
//     · 运行时头里 CSHomeAffordanceView : UIView，内部用 MTStaticColorPillView /
//       MTLumaDodgePillView 自己画横条，走的不是 grabber 那条路。
//
//   这里按和桌面完全相同的规则再装一份，只做一件事：开关打开时把 alpha 压成 0。
//     · 不写 ivar、不改 frame、不调任何排版方法；
//     · 不碰手势：上滑解锁是 SBDashBoardHomeAffordanceController 的
//       screenEdgePanGesture，不在这个视图上，视图只是视觉；
//     · 视图留在层级里，只改透明度（与桌面横条同一做法，手势不受影响）。
static const void *kTBLockBarHiddenKey = &kTBLockBarHiddenKey;

static void (*tb_orig_lockBarSetAlpha)(id, SEL, CGFloat);
static void (*tb_orig_lockBarDidMoveToWindow)(id, SEL);

static NSHashTable *gTBLockBarViews = nil;   // 弱引用表，只用于「关开关时还原」

static void TBRegisterLockBarView(UIView *view) {
    if (!view) return;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gTBLockBarViews = [NSHashTable weakObjectsHashTable];
    });
    @synchronized (gTBLockBarViews) {
        [gTBLockBarViews addObject:view];
    }
}

static void TBApplyLockBar(UIView *view, BOOL hide) {
    if (!view) return;
    @try {
        if (hide) {
            view.alpha = 0.0;
            objc_setAssociatedObject(view, kTBLockBarHiddenKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            TBRegisterLockBarView(view);
        } else if (objc_getAssociatedObject(view, kTBLockBarHiddenKey)) {
            // 只还原「我们自己藏起来的」，系统自己在某些状态下收起的不要动。
            view.alpha = 1.0;
            objc_setAssociatedObject(view, kTBLockBarHiddenKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (__unused NSException *e) {}
}

static void tb_lockBarSetAlpha(id self, SEL _cmd, CGFloat alpha) {
    BOOL hide = NO;
    @try { hide = TBool(kHideHomeBar); } @catch (__unused NSException *e) { hide = NO; }

    CGFloat finalAlpha = hide ? 0.0 : alpha;
    if (tb_orig_lockBarSetAlpha) tb_orig_lockBarSetAlpha(self, _cmd, finalAlpha);

    @try {
        if (hide) {
            objc_setAssociatedObject(self, kTBLockBarHiddenKey, @YES,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            TBRegisterLockBarView((UIView *)self);
        } else if (objc_getAssociatedObject(self, kTBLockBarHiddenKey)) {
            objc_setAssociatedObject(self, kTBLockBarHiddenKey, nil,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    } @catch (__unused NSException *e) {}
}

static void tb_lockBarDidMoveToWindow(id self, SEL _cmd) {
    if (tb_orig_lockBarDidMoveToWindow) tb_orig_lockBarDidMoveToWindow(self, _cmd);
    @try {
        // 挂到窗口时先压一次，避免第一帧闪出来；之后的淡入淡出由 setAlpha: 拦。
        if (TBool(kHideHomeBar)) TBApplyLockBar((UIView *)self, YES);
    } @catch (__unused NSException *e) {}
}

#pragma mark - Dock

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
}

// ★ 1.4.0：**「iPad 风格浮动 Dock」与「最近使用图标」整个功能已移除。**
//
//   1.2.0 ~ 1.3.0 一共十一版都在修「横屏回桌面时最近使用图标错位一下」，
//   把系统排版链、模型容量、视图槽位、集合、动画、间距、几何全部试过一遍，
//   结论是这条路在 iOS 16.6.1 上没有可控的收敛点。用户决定放弃该功能。
//
//   所以这里不再有：SBFloatingDockController / SBFloatingDockPlatterView /
//   SBFloatingDockDefaults(recentsEnabled) / SBFloatingDockSuggestionsModel /
//   SBFloatingDockSuggestionsViewController 的任何 hook，也没有数量快照、
//   ivar 写入、几何采样。浮动 Dock 关掉后桌面恢复到系统原生布局。
//
//   仍然保留的是「透明 Dock」——它只作用于普通 Dock（SBDockView），
//   见下面一段与 TBDockApplyStyle。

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
    if (hooked > 0) gTBBatteryHooksReady = YES;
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
    if (hooked > 0) gTBSystemHealthHooksReady = YES;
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
// 收到后把当前可见的 Dock / 手势横条 / 图标文字重新刷一遍，
// 「透明 Dock」「隐藏手势横条」「隐藏图标文字」就不用注销了。
// 资源库属于布局级改动，仍然需要注销，设置页里已标注。
//
// ★ 1.4.0：这里加了一道「值真的变了才重画」的门槛。
//   以前任何一个开关（Safari / 电池 / 温控 / 断网…）变化都会把整个
//   SpringBoard 视图树递归走一遍 —— 几千个视图、每个都问一次 isKindOfClass。
//   那些开关跟桌面视图毫无关系，这一遍纯属浪费，现在只在
//   「透明 Dock」「隐藏手势横条」「隐藏图标文字」这三个值变化时才走。

static void TBCollectViews(UIView *root,
                           Class dockClass,
                           Class grabberClass,
                           Class iconClass,
                           NSMutableArray *docks,
                           NSMutableArray *grabbers,
                           NSMutableArray *icons) {
    if (!root) return;
    if (dockClass && [root isKindOfClass:dockClass]) [docks addObject:root];
    if (grabberClass && [root isKindOfClass:grabberClass]) [grabbers addObject:root];
    if (iconClass && [root isKindOfClass:iconClass]) [icons addObject:root];
    for (UIView *sub in root.subviews) {
        TBCollectViews(sub, dockClass, grabberClass, iconClass, docks, grabbers, icons);
    }
}

// -1 = 还没记录过。第一次收到通知时三个值都算「变了」，正好把当前设置应用一遍。
static int gTBLastTransparent = -1;
static int gTBLastHideBar = -1;
static int gTBLastHideLabels = -1;

static BOOL TBDockVisualsNeedRefresh(BOOL *labelsChanged) {
    if (labelsChanged) *labelsChanged = NO;

    BOOL transparentOn = TBool(kTransparentDock);
    BOOL hideBarOn = TBool(kHideHomeBar);

    // 读不到偏好时（通道 0）TBool 一律返回 NO —— 那个 NO 不能当成「用户关掉了」，
    // 否则「设置刚写完、plist 还没落地」的那一瞬间会被判成「没变化」，
    // 开关就白拨了。这种情况照旧全走一遍，宁可多刷一次。
    // 图标文字不一样：读不到值时不能拿 NO 去「显示」它，那一瞬间会闪一下，
    // 所以这种情况只刷 Dock / 横条，不动文字（等下一次通知再判断）。
    if (TBPreferencesChannel() == 0) return YES;

    int transparent = transparentOn ? 1 : 0;
    int hideBar = hideBarOn ? 1 : 0;
    int hideLabels = TBool(kHideIconLabels) ? 1 : 0;

    BOOL changed = (transparent != gTBLastTransparent) || (hideBar != gTBLastHideBar);
    BOOL labelChanged = (hideLabels != gTBLastHideLabels);

    gTBLastTransparent = transparent;
    gTBLastHideBar = hideBar;
    gTBLastHideLabels = hideLabels;

    if (labelsChanged) *labelsChanged = labelChanged;
    return changed || labelChanged;
}

// 1.9.24：锁屏横条的「立即生效」。两个来源都走一遍：
//   ① 挂载时登记过的弱引用表（正常路径）；
//   ② 当前窗口树里现场找 —— 覆盖「dylib 在锁屏视图已经建好之后才注入」的情况。
// 只在开关变化时跑一次，不轮询、不常驻。
static void TBCollectLockBars(UIView *root, Class cls, NSMutableArray *out) {
    if (!root || !cls || !out) return;
    if ([root isKindOfClass:cls]) [out addObject:root];
    for (UIView *sub in root.subviews) TBCollectLockBars(sub, cls, out);
}

static void TBRefreshLockScreenBar(void) {
    Class cls = objc_getClass("CSHomeAffordanceView");
    if (!cls) return;

    // 读不到偏好（通道 0）时不动：那个 NO 不能当成「用户关掉了」，
    // 否则「设置刚写完、plist 还没落地」的一瞬间会把已经藏好的横条放出来。
    if (TBPreferencesChannel() == 0) return;

    BOOL hide = TBool(kHideHomeBar);

    NSMutableArray *targets = [NSMutableArray array];
    @try {
        if (gTBLockBarViews) {
            @synchronized (gTBLockBarViews) {
                [targets addObjectsFromArray:gTBLockBarViews.allObjects];
            }
        }
    } @catch (__unused NSException *e) {}

    @try {
        UIApplication *app = [UIApplication sharedApplication];
        NSMutableArray *roots = [NSMutableArray array];

        // 不用 app.windows（iOS 15 起弃用，编译直接报错）。
        id scenes = [app valueForKey:@"connectedScenes"];
        if ([scenes isKindOfClass:[NSSet class]]) {
            for (id scene in (NSSet *)scenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                    [roots addObject:window];
                }
            }
        }
        // KVC 这条路始终再走一遍并去重：锁屏窗口不一定挂在 connectedScenes 下，
        // 两条都取才能保证覆盖到。
        id windows = [app valueForKey:@"windows"];
        if ([windows isKindOfClass:[NSArray class]]) {
            for (UIWindow *window in (NSArray *)windows) {
                if (![roots containsObject:window]) [roots addObject:window];
            }
        }
        for (UIView *root in roots) TBCollectLockBars(root, cls, targets);
    } @catch (__unused NSException *e) {}

    for (UIView *view in targets) TBApplyLockBar(view, hide);
}

static void TBRefreshSpringBoardVisuals(BOOL refreshLabels) {
    @try {
        Class dockClass = objc_getClass("SBDockView");
        Class grabberClass = objc_getClass("SBHomeGrabberView");
        Class iconClass = refreshLabels ? objc_getClass("SBIconView") : Nil;
        if (!dockClass && !grabberClass && !iconClass) return;

        NSMutableArray *docks = [NSMutableArray array];
        NSMutableArray *grabbers = [NSMutableArray array];
        NSMutableArray *icons = [NSMutableArray array];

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
            TBCollectViews(root, dockClass, grabberClass, iconClass, docks, grabbers, icons);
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

        // 1.9.24：锁屏那条横条是 CoverSheet 的 CSHomeAffordanceView（另一个类）。
        TBRefreshLockScreenBar();

        // 图标文字：只调系统自己的 setLabelHidden:（=把当前偏好值传进去），
        // 不直接改 ivar、不碰布局。开关打开时 _shouldShowLabel 也会返回 NO，
        // 所以即使系统稍后自己调 setLabelHidden:NO，文字也不会重新出现。
        if (icons.count) {
            BOOL hideLabels = TBool(kHideIconLabels);
            SEL sel = NSSelectorFromString(@"setLabelHidden:");
            for (UIView *icon in icons) {
                if (![icon respondsToSelector:sel]) continue;
                @try {
                    ((void (*)(id, SEL, BOOL))objc_msgSend)(icon, sel, hideLabels);
                } @catch (__unused NSException *e) {}
            }
        }
    } @catch (__unused NSException *e) {}
}

// 1.9.19：低电量模式的开关变更也要立刻生效（实现见下面「低电量模式」那一节）。
static void TBLowPowerHandleLockEvent(NSString *why);

static void TBSpringBoardPreferencesChanged(CFNotificationCenterRef center,
                                            void *observer,
                                            CFStringRef name,
                                            const void *object,
                                            CFDictionaryRef userInfo) {
    TBPreferencesInvalidate();
    // ★ 1.9.19：开关关掉时立刻把「我们自动打开的低电量模式」关回去。
    //   开关没开时这里只是一次 TBool 读取，随即返回，不做任何别的事。
    TBLowPowerHandleLockEvent(@"开关变更");
    BOOL labelsChanged = NO;
    if (!TBDockVisualsNeedRefresh(&labelsChanged)) return;   // 与桌面视图无关的开关：一次遍历都不做
    dispatch_async(dispatch_get_main_queue(), ^{
        TBRefreshSpringBoardVisuals(labelsChanged);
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
    Class processInfo = objc_getClass("NSProcessInfo");
    if (processInfo) {
        TBHookIntegerGetterForced(processInfo, "thermalState", NO, 0, kAntiThermal);
    }
}

#pragma mark - 低电量模式（锁屏自动开 / 解锁关）与低电量提醒

// ★ 1.9.19 新增。两件事，两个独立开关：
//   ① kAutoLowPowerMode    锁屏后打开低电量模式，解锁后关掉它；
//   ② kSilenceLowPowerAlert 关掉 20% / 10% 的「低电量」弹窗。
//
// ---- 锁屏状态怎么读（只读，不改任何东西）----
//   ① 桌面进程内的 SBLockScreenManager：+sharedInstance 取单例，-isUILocked 读布尔。
//      这是同一进程里的对象，最直接（这个类与方法组合在公开的 runtime header 里可查）。
//   ② Darwin 通知 com.apple.springboard.lockstate 的 state：notify_get_state 拿到
//      64 位值，1 = 已锁、0 = 未锁。这是系统自己发布的锁屏状态位。
//   两条都读不到时返回 -1（「不知道」），调用方什么都不做 —— 宁可不动，也不猜。
//
// ---- 低电量模式怎么写（每一层都必须「调用后回读状态确认」）----
//   ① _PMLowPowerMode：iOS 16 起系统自己用的接口（+sharedInstance /
//      -setPowerMode:fromSource:）。iOS 16 上 _CDBatterySaver 已经不存在了。
//   ② NSProcessInfo 的私有 setter（_setLowPowerModeEnabled: / setLowPowerModeEnabled:）。
//   ③ _CDBatterySaver（iOS 15 及以前的老接口，16 上不存在，留着只为兼容）。
//   三条都试过还没变成目标状态，就如实写一行「开启失败」，绝不假装成功。
//
// ---- 为什么写入放在后台队列 ----
//   _PMLowPowerMode 走的是同步 XPC（Apple 自己的实现里超时 15 秒）。
//   万一 powerd 不响应，放在主线程就会把桌面卡住。所以「写」永远在
//   com.zengyong.ios16toolbox.lpm 这条串行队列上做，主线程只读状态、记账。
//
// ---- 只关它自己打开的那一次 ----
//   gTBLPMAutoEngaged 记录「当前的低电量模式是不是我们开的」：
//   · 锁屏时用户已经自己开着低电量模式 → 不接管，解锁时也不关；
//   · 我们开的 → 解锁时关掉；
//   · 同一个锁屏周期内只处理一次（gTBLockCycleHandled），
//     所以锁屏期间用户手动关掉，不会被我们反复打开。

static BOOL gTBObservingLowPower = NO;
static BOOL gTBLockCycleHandled = NO;      // 本次锁屏是否已处理过（解锁时复位）
static BOOL gTBLPMAutoEngaged = NO;        // 低电量模式是「我们打开的」
static int  gTBLockToken = 0;              // com.apple.springboard.lockstate 的 notify token
static BOOL gTBLockTokenReady = NO;
static dispatch_queue_t gTBLPMQueue = NULL;

static dispatch_queue_t TBLPMQueue(void) {
    if (!gTBLPMQueue) {
        gTBLPMQueue = dispatch_queue_create("com.zengyong.ios16toolbox.lpm",
                                            DISPATCH_QUEUE_SERIAL);
    }
    return gTBLPMQueue;
}

// com.apple.springboard.lockstate 的 notify token。注册一次，之后反复读。
static int TBLockTokenGet(void) {
    if (!gTBLockTokenReady) {
        gTBLockTokenReady = YES;
        if (notify_register_check("com.apple.springboard.lockstate", &gTBLockToken) != NOTIFY_STATUS_OK) {
            gTBLockToken = 0;
        }
    }
    return gTBLockToken;
}

// 1 = 已锁 · 0 = 未锁 · -1 = 读不到（调用方应当什么都不做）
static int TBLockStateNow(void) {
    @try {
        Class cls = objc_getClass("SBLockScreenManager");
        // 优先用 sharedInstanceIfExists：不主动创建对象。
        // 万一这个版本没有它，再退回 sharedInstance（桌面进程里本来就有这个单例）。
        SEL shared = NSSelectorFromString(@"sharedInstanceIfExists");
        if (!(cls && [cls respondsToSelector:shared])) {
            shared = NSSelectorFromString(@"sharedInstance");
        }
        SEL lockedSel = NSSelectorFromString(@"isUILocked");
        if (cls && [cls respondsToSelector:shared]) {
            id manager = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
            if (manager && [manager respondsToSelector:lockedSel]) {
                return ((BOOL (*)(id, SEL))objc_msgSend)(manager, lockedSel) ? 1 : 0;
            }
        }
    } @catch (__unused NSException *e) {}

    int token = TBLockTokenGet();
    if (token > 0) {
        uint64_t state = UINT64_MAX;
        if (notify_get_state(token, &state) == NOTIFY_STATUS_OK && state != UINT64_MAX) {
            return state ? 1 : 0;
        }
    }
    return -1;
}

// 当前低电量模式状态。isLowPowerModeEnabled 是公开 API，任何进程都能读。
static BOOL TBLowPowerModeIsOn(void) {
    @try {
        return [NSProcessInfo processInfo].isLowPowerModeEnabled;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

// _PMLowPowerMode 所在的类。桌面进程一般已经加载了它（系统的低电量弹窗就靠它），
// 万一是干净的进程，按系统约定路径 dlopen 一次；路径不对只会返回 NULL，无副作用。
static Class TBPMLowPowerModeClass(void) {
    static Class cached = Nil;
    static BOOL tried = NO;
    if (tried) return cached;
    tried = YES;

    cached = objc_getClass("_PMLowPowerMode");
    if (cached) return cached;

    static const char *paths[] = {
        "/System/Library/PrivateFrameworks/PowerManagement.framework/PowerManagement",
        "/usr/lib/libPowerManagement.dylib",
    };
    for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
        if (!dlopen(paths[i], RTLD_NOW)) continue;
        cached = objc_getClass("_PMLowPowerMode");
        if (cached) break;
    }
    return cached;
}

// 把低电量模式设成 on。**只能在 TBLPMQueue() 上调用**（同步 XPC，可能慢）。
// usedOut 回传「最后调用成功的那个接口名」，仅用于日志。
static BOOL TBLowPowerModeApply(BOOL on, NSString **usedOut) {
    if (TBLowPowerModeIsOn() == on) return YES;

    NSString *used = nil;

    // ① iOS 16 起的正路：_PMLowPowerMode
    @try {
        Class cls = TBPMLowPowerModeClass();
        SEL shared = NSSelectorFromString(@"sharedInstance");
        SEL setter = NSSelectorFromString(@"setPowerMode:fromSource:");
        if (cls && [cls respondsToSelector:shared]) {
            id client = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
            if (client && [client respondsToSelector:setter]) {
                ((void (*)(id, SEL, NSInteger, id))objc_msgSend)(client, setter,
                                                                on ? 1 : 0,
                                                                @"iOS16Toolbox");
                used = @"_PMLowPowerMode";
            }
        }
    } @catch (__unused NSException *e) {}

    // ② NSProcessInfo 的私有 setter
    if (TBLowPowerModeIsOn() != on) {
        NSProcessInfo *info = [NSProcessInfo processInfo];
        for (NSString *name in @[@"_setLowPowerModeEnabled:", @"setLowPowerModeEnabled:"]) {
            SEL sel = NSSelectorFromString(name);
            if (![info respondsToSelector:sel]) continue;
            @try {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(info, sel, on);
                used = name;
            } @catch (__unused NSException *e) {}
            if (TBLowPowerModeIsOn() == on) break;
        }
    }

    // ③ 老接口（iOS 15 及以前；16 上不存在，走到这里一般直接跳过）
    if (TBLowPowerModeIsOn() != on) {
        @try {
            Class saver = objc_getClass("_CDBatterySaver");
            SEL factory = NSSelectorFromString(@"batterySaver");
            SEL setMode = NSSelectorFromString(@"setMode:");
            if (saver && [saver respondsToSelector:factory]) {
                id client = ((id (*)(id, SEL))objc_msgSend)(saver, factory);
                if (client && [client respondsToSelector:setMode]) {
                    ((BOOL (*)(id, SEL, int))objc_msgSend)(client, setMode, on ? 1 : 0);
                    used = @"_CDBatterySaver";
                }
            }
        } @catch (__unused NSException *e) {}
    }

    // 状态是异步传播的（powerd → notify → NSProcessInfo 的缓存），
    // 给它最多 0.3 秒。这里睡的是后台队列，不是桌面主线程。
    for (int i = 0; i < 10; i++) {
        if (TBLowPowerModeIsOn() == on) break;
        usleep(30 * 1000);
    }

    if (usedOut) *usedOut = used;
    return (TBLowPowerModeIsOn() == on);
}

// 收到锁屏状态变化 / 启动自检时调用。主线程上判断，写入丢给后台队列。
static void TBLowPowerHandleLockEvent(NSString *why) {
    (void)why;
    if (![NSThread isMainThread]) {
        NSString *note = [why copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            TBLowPowerHandleLockEvent(note);
        });
        return;
    }

    // 开关关着：如果当前这个低电量模式是我们开的，顺手还回去（关了开关就立刻生效）。
    if (!TBool(kAutoLowPowerMode)) {
        BOOL needRestore = gTBLPMAutoEngaged;
        gTBLPMAutoEngaged = NO;
        gTBLockCycleHandled = NO;
        if (needRestore && TBLowPowerModeIsOn()) {
            dispatch_async(TBLPMQueue(), ^{
                NSString *used = nil;
                TBLowPowerModeApply(NO, &used);
            });
        }
        return;
    }

    int state = TBLockStateNow();
    if (state < 0) return;                    // 读不到锁屏状态：不知道就不动

    if (state == 1) {
        // ---- 锁屏 ----
        if (gTBLockCycleHandled) return;      // 本次锁屏已经处理过，不重复
        gTBLockCycleHandled = YES;

        // 用户自己在锁屏前就开着：那不是我们开的，解锁时不能关。
        if (TBLowPowerModeIsOn()) {
            gTBLPMAutoEngaged = NO;
            return;
        }

        // 先记上「这个模式归我们管」，万一 0.3 秒内就解锁了，也能还回去。
        gTBLPMAutoEngaged = YES;
        dispatch_async(TBLPMQueue(), ^{
            NSString *used = nil;
            BOOL ok = TBLowPowerModeApply(YES, &used);
            if (!ok) {
                // 三种接口都没能改变状态：把记账还回去，解锁时不会再尝试关一次。
                dispatch_async(dispatch_get_main_queue(), ^{
                    gTBLPMAutoEngaged = NO;
                });
            }
        });
        return;
    }

    // ---- 解锁 ----
    gTBLockCycleHandled = NO;
    if (!gTBLPMAutoEngaged) return;           // 不是我们开的，不动
    if (!TBLowPowerModeIsOn()) {
        gTBLPMAutoEngaged = NO;               // 已经不在了（用户手动关了），无需动作
        return;
    }
    gTBLPMAutoEngaged = NO;
    dispatch_async(TBLPMQueue(), ^{
        NSString *used = nil;
        TBLowPowerModeApply(NO, &used);
    });
}

static void TBLockStateChangedCallback(CFNotificationCenterRef center,
                                       void *observer,
                                       CFStringRef name,
                                       const void *object,
                                       CFDictionaryRef userInfo) {
    NSString *why = name ? (__bridge NSString *)name : @"锁屏状态变化";
    NSString *note = [why copy];
    // Darwin 通知的投递线程不保证是主线程；统一回主线程再判断。
    dispatch_async(dispatch_get_main_queue(), ^{
        TBLowPowerHandleLockEvent(note);
    });
}

// 两个锁屏通知都听（lockstate 是状态位，lockcomplete 是「已锁完」），
// 同一个事件被处理两次也不会重复动作（gTBLockCycleHandled 挡着）。
static void TBStartLowPowerObservers(void) {
    if (gTBObservingLowPower) return;
    gTBObservingLowPower = YES;
    @try {
        CFNotificationCenterRef center = CFNotificationCenterGetDarwinNotifyCenter();
        CFNotificationCenterAddObserver(center, NULL, TBLockStateChangedCallback,
                                        CFSTR("com.apple.springboard.lockstate"),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(center, NULL, TBLockStateChangedCallback,
                                        CFSTR("com.apple.springboard.lockcomplete"),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}
}

// 低电量弹窗：只在「激活弹窗」这一步拦，只拦类名里带 LowPower / LowBatt 的那几个，
// 其余弹窗原样放行。
//
// ★ 拦截点是有据可查的：iOS 16 上真正被调用的是
//   -[SBAlertItemsController activateAlertItem:animated:]（两个参数），
//   而不是单参数的 activateAlertItem:。开源插件 LPMNotification（声明支持
//   iOS 16 / Dopamine rootless，源码里就是这么写的）正是 hook 这个方法、
//   判断 [item class] 的类名是不是 SBLowPowerAlertItem，然后直接 return 不放行。
//   这里两个签名都装（哪个存在装哪个），过滤条件一致，稳一点。
//
// 类名不写死，按特征匹配（LowPower / LowBatt）—— 系统换名字也还能拦住；
// 拦下来时把真实类名写进日志，万一这一版没拦住，日志里也能看到它到底叫什么。
static BOOL (*tb_orig_activateAlertItem)(id, SEL, id);
static void (*tb_orig_activateAlertItemAnimated)(id, SEL, id, BOOL);

static BOOL TBLowPowerAlertItemShouldBlock(id item) {
    if (!item) return NO;
    if (!TBool(kSilenceLowPowerAlert)) return NO;
    NSString *name = NSStringFromClass(object_getClass(item));
    NSString *lower = name.lowercaseString ?: @"";
    if (!([lower containsString:@"lowpower"] || [lower containsString:@"lowbatt"])) return NO;
    return YES;
}

static void tb_activateAlertItem(id self, SEL _cmd, id item) {
    BOOL block = NO;
    @try { block = TBLowPowerAlertItemShouldBlock(item); } @catch (__unused NSException *e) {}
    if (block) return;                     // 不放行 → 弹窗不出现
    if (tb_orig_activateAlertItem) tb_orig_activateAlertItem(self, _cmd, item);
}

static void tb_activateAlertItemAnimated(id self, SEL _cmd, id item, BOOL animated) {
    BOOL block = NO;
    @try { block = TBLowPowerAlertItemShouldBlock(item); } @catch (__unused NSException *e) {}
    if (block) return;
    if (tb_orig_activateAlertItemAnimated) tb_orig_activateAlertItemAnimated(self, _cmd, item, animated);
}

#pragma mark - 安装入口

// 1.9.24：锁屏横条（CoverSheet 的 CSHomeAffordanceView）。
//
// 这个类属于 CoverSheet.framework。SpringBoard 自己就用它的控制器
// （SpringBoard.tbd 里的 SBDashBoardHomeAffordanceController 实现
// CSHomeAffordanceControlling 协议），所以正常时机下 objc_getClass 立刻能拿到。
// 万一注入发生得更早，做有限次退避重试（最多 5 次、每次 1 秒），
// 不是常驻定时器，也不会无限重试。
static BOOL gTBLockBarAlphaHooked = NO;
static BOOL gTBLockBarWindowHooked = NO;
static int  gTBLockBarRetry = 0;

static void TBTryInstallLockScreenBarHooks(void);

static void TBScheduleLockScreenBarRetry(void) {
    if ((gTBLockBarAlphaHooked && gTBLockBarWindowHooked) || gTBLockBarRetry >= 5) return;
    gTBLockBarRetry++;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        TBTryInstallLockScreenBarHooks();
    });
}

static void TBTryInstallLockScreenBarHooks(void) {
    if (gTBLockBarAlphaHooked && gTBLockBarWindowHooked) return;

    Class cls = objc_getClass("CSHomeAffordanceView");
    if (!cls) { TBScheduleLockScreenBarRetry(); return; }

    if (!gTBLockBarAlphaHooked) {
        // setAlpha: 来自 UIView（继承），在这里装等于给这个类加一个覆写，
        // 只影响这一个类，不改 UIView 本身。
        if (TBInstallHook(cls, "setAlpha:", 3, (IMP)tb_lockBarSetAlpha,
                          (IMP *)&tb_orig_lockBarSetAlpha, NO)) {
            gTBLockBarAlphaHooked = YES;
        }
    }
    if (!gTBLockBarWindowHooked) {
        if (TBInstallHook(cls, "didMoveToWindow", 2, (IMP)tb_lockBarDidMoveToWindow,
                          (IMP *)&tb_orig_lockBarDidMoveToWindow, NO)) {
            gTBLockBarWindowHooked = YES;
        }
    }

    if (!(gTBLockBarAlphaHooked && gTBLockBarWindowHooked)) TBScheduleLockScreenBarRetry();
}

#define TB_TRY_HOOK(clsVar, clsName, selName, args, repl, origPtr, isClass) \
    do { \
        clsVar = objc_getClass(clsName); \
        if (clsVar) { \
            TBInstallHook(clsVar, selName, args, (IMP)(repl), (IMP *)(origPtr), isClass); \
        } \
    } while (0)

void TBIInstallSpringBoardHooks(void) {
    Class cls = Nil;

    TB_TRY_HOOK(cls, "SBIconController", "isAppLibraryAllowed", 2, tb_isAppLibraryAllowed, &tb_orig_isAppLibraryAllowed, NO);
    TB_TRY_HOOK(cls, "SBIconController", "isAppLibrarySupported", 2, tb_isAppLibrarySupported, &tb_orig_isAppLibrarySupported, NO);
    TB_TRY_HOOK(cls, "SBRootFolderController", "trailingCustomViewController", 2, tb_trailingCustomViewController, &tb_orig_trailingCustomViewController, NO);
    TB_TRY_HOOK(cls, "SBRootFolderView", "trailingCustomView", 2, tb_trailingCustomView, &tb_orig_trailingCustomView, NO);

    // 资源库在「桌面设置 / 搜索页」里还有一个单独的开关（AppLibraryDisabler 也会关掉它）。
    // 这个是布尔 getter，用统一的安装器：方法不存在就跳过。
    {
        Class defaultsCls = objc_getClass("SBFloatingDockDefaults");
        if (defaultsCls) {
            // 这个方法在不同系统版本上可能是实例方法、也可能是类方法，两个位置都试；
            // 同一个 selector 只会被装上其中一个。
            TBHookBOOLGetterEx(defaultsCls, "appLibraryEnabled", NO, kDisableAppLibrary);
            TBHookBOOLGetterEx(defaultsCls, "appLibraryEnabled", YES, kDisableAppLibrary);
        }
    }

    TB_TRY_HOOK(cls, "SBHomeGrabberView", "setAlpha:", 3, tb_homeGrabberSetAlpha, &tb_orig_homeGrabberSetAlpha, NO);
    TB_TRY_HOOK(cls, "SBHomeGrabberView", "layoutSubviews", 2, tb_homeGrabberLayout, &tb_orig_homeGrabberLayout, NO);

    // 1.9.24：锁屏那条横条是 CoverSheet 的 CSHomeAffordanceView，与上面不是同一个类，
    // 必须单独装（依据见「锁屏底部手势横条」一节的注释）。
    TBTryInstallLockScreenBarHooks();

    // ★ 1.9.20：隐藏桌面图标文字。
    //   只接管「这个图标要不要显示名字」这一个返回值，不改排版、不写 ivar：
    //     · 首选 -[SBIconView _shouldShowLabel]（返回 BOOL）。SpringBoardHome 的
    //       运行时头文件里从 iOS 15.5 起就有这个方法，16.6.1 同属该框架；
    //       新建的图标视图和翻页时才加载的页面都会在构建时问它，所以不用轮询。
    //     · 万一某个版本没有它，再退到 -[SBIconView isLabelHidden]（返回 BOOL，
    //       YES = 已隐藏），这一层用「强制返回 YES」的安装器。
    //   hook 一直装着，是否生效由开关实时决定 —— 关着时就是原样返回。
    {
        Class iconCls = objc_getClass("SBIconView");
        if (iconCls) {
            BOOL ok = TBHookBOOLGetterEx(iconCls, "_shouldShowLabel", NO, kHideIconLabels);
            if (!ok) {
                TBHookBoolGetterForced(iconCls, "isLabelHidden", NO, YES, kHideIconLabels);
            }
        }
    }

    // 透明 Dock：只在普通 Dock（SBDockView）挂载到窗口时应用一次。
    // 不在任何排版回调里写视图状态 —— 这是 1.2.x 十一轮排查换来的一条硬约束。
    TB_TRY_HOOK(cls, "SBDockView", "didMoveToWindow", 2, tb_dockDidMoveToWindow, &tb_orig_dockDidMoveToWindow, NO);

    TB_TRY_HOOK(cls, "CCUILabeledRoundButton", "buttonTapped:", 3, tb_buttonTapped, &tb_orig_buttonTapped, NO);
    TB_TRY_HOOK(cls, "CCUIConnectivityButtonViewController", "buttonTapped:", 3, tb_ccButtonTapped, &tb_orig_ccButtonTapped, NO);

    // ★ 1.9.19：低电量弹窗（20% / 10%）。
    //   hook 一直装着，是否真的拦下来由开关实时决定 —— 关着时就是一次原样放行。
    //   iOS 16 上系统走的是 activateAlertItem:animated:（两个参数），
    //   单参数的那个老签名在部分版本上也有，两个都装、过滤条件一致。
    TB_TRY_HOOK(cls, "SBAlertItemsController", "activateAlertItem:animated:", 4,
                tb_activateAlertItemAnimated, &tb_orig_activateAlertItemAnimated, NO);
    TB_TRY_HOOK(cls, "SBAlertItemsController", "activateAlertItem:", 3,
                tb_activateAlertItem, &tb_orig_activateAlertItem, NO);

    // ★ 1.4.0：「iPad 风格浮动 Dock」与「最近使用图标」功能已移除。
    //   原来这里会按开关装上 6~7 条针对 SBFloatingDock* / SBFloatingDockSuggestions* 的
    //   hook（isFloatingDockSupported / setBackgroundView: / recentsEnabled /
    //   setRecentsEnabled: / 建议模型 init / maxSuggestions / 视图 init /
    //   shouldAddItem / dockViewDidBecomeVisible），现在一条都不装。
    //   桌面保持系统原生 Dock，不会再有任何东西去改它的布局或容量。

    // 温控抑制：hook 一直装着，是否生效由开关决定（和其它功能保持一致）。
    TBIInstallThermalHooks();

    // 监听开关变更：透明 Dock / 手势横条改动后立即重画，不需要注销。
    TBStartVisualRefreshObserver();

    // ★ 1.9.19：锁屏 / 解锁事件（普通 Darwin 通知观察，不新增 hook）。
    //   开关关着也要注册 —— 否则「启动之后才打开开关」要等注销才生效。
    //   回调里实时读开关，关着就什么都不做。
    TBStartLowPowerObservers();

    // 注销（SpringBoard 重启）时如果本来就是锁屏状态，5 秒后补一次判断。
    // 一次性 dispatch_after，不是常驻定时器。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        TBLowPowerHandleLockEvent(@"启动自检");
    });
}

void TBIInstallPreferencesHooks(void) {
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
    if (!TBSafariBlockSafeForEmpty(handler)) return;   // 回调形状不安全：不回调 = 没有补全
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

// 拦截：直接给调用方一个空结果。
static void TBSafariBlockComp(SEL c, void *handler) {
    (void)c;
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
    if (TBool(kDisableAutoFill)) return;   // 不设置 = 不补全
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
    if (TBool(kDisableAutoFill)) return;   // 不设置 = 不补全
    if (tb_orig_setTopHit) tb_orig_setTopHit(self, _cmd, item);
}

static void (*tb_orig_setReflectedItem)(id, SEL, id);
static void tb_setReflectedItem(id self, SEL _cmd, id item) {
    if (TBool(kDisableAutoFill)) return;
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
    if (TBool(kDisableAutoFill)) return;   // 不填任何结果 = 没有补全项
    if (tb_orig_bestMatches) {
        tb_orig_bestMatches(self, _cmd, typed, topHits, matches, limit, queryID, parameters);
    }
}

// iOS 17+ 多了一个 filterResultsUsingProfileIdentifier: 参数
static void (*tb_orig_bestMatchesProfile)(id, SEL, id, id, id *, id *, unsigned long long, long long, id);
static void tb_bestMatchesProfile(id self, SEL _cmd, id typed, id profile, id *topHits, id *matches,
                                  unsigned long long limit, long long queryID, id parameters) {
    if (TBool(kDisableAutoFill)) return;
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

void TBIInstallSafariHooks(void) {
    if (gTBSafariInstalled) return;

    // ① 客户端层：MobileSafariUI 的 URLCompletionProvider（真正取数据的地方）。
    //    这一层才是 iOS 16 的地址栏补全入口，见上面的长注释。
    NSInteger providerHooks = TBSafariHookProviderLayer();

    // ①-b 地址栏 UI 层：不让 top hit 被「反射」成完整网址。
    NSInteger fieldHooks = TBSafariHookFieldLayer();

    // ①-c 兼容层：别的客户端（SafariServices 等）走 proxy / snapshot 的情况。
    //     对 MobileSafari 无效，但留着不冲突、也不改坏任何东西。
    NSInteger clientHooks = TBSafariHookCompletionClasses();

    // ①-c2 按关键字扫全进程（1.2.2）：类名只要带 CompletionProvider / URLCompletion /
    //      CompletionList / UnifiedField / URLField / AddressField 就接管。
    //      这一层才是「不管苹果怎么改前缀都能撞上」的那一层。
    NSInteger familyHooks = TBSafariHookFamilies();

    // ①-d 最底层：进程内 WBSURLCompletionDatabase（provider 下面那道保险）。
    TBInstallSafariCompletionHooks();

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
            TBSafariHookOne(cls, candidate, done);
        }

        TBSafariScanClass(cls, NO, done);
        TBSafariScanClass(cls, YES, done);
        gTBSafariFormHooksDone = YES;
    }

    // 补全入口所在的框架可能是懒加载的（SafariShared / SafariServices 不一定在
    // 启动瞬间就全部 dlopen 进来）：
    //   · 一个都没挂上 → 继续重试（最多 20 轮，约 2 分钟）；
    //   · 已经有战果   → 再补两轮，防止另一个类稍后才加载（例如 snapshot）。
    static int gTBSafariExtraRetry = 0;
    static int gTBSafariSlowRetry = 0;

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
        return;                              // 不标记完成，等下一轮
    }

    gTBSafariInstalled = YES;
}
