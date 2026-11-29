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
static BOOL TBInstallHook(Class cls,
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

// ---- 布局回调：只负责「透明 Dock」的外观，绝不插入额外布局 ----
//
// 1.2.6 删除了 1.2.5 的「旋转后补一次无动画布局」。
// 那段代码把「Dock 的 bounds 尺寸变化」当成旋转信号，在下一个 runloop 里对
// Dock 和内部 *IconListView 做一次 performWithoutAnimation + layoutIfNeeded。
// 真机日志证明这个判断是错的：浮动 Dock 出现/消失本身就是尺寸渐变，
// 30 秒内触发了 6 次（17:12:12 / :14 / :19 / :23 / :38 / :41），
// 每一次都插在系统自己的过渡动画中间 —— 用户看到的「闪一下」就是这么来的。
// 结论：Dock 的布局只能由系统自己决定，我们一行都不碰。
// 定义在文件后面「1.2.13：只读几何自检」一节。
// 这里只做一次尺寸比较 + 延迟调度，遍历和落盘都推到下一轮 runloop ——
// 布局回调里不能做任何可能阻塞的事（1.2.5 的教训）。
static void TBDockGeoOnLayout(CGRect frame);

// 1.2.15：把「透明 Dock」的样式应用移出 layoutSubviews 的同步路径。
//
// TBDockApplyStyle 会改 backgroundView 的 hidden / alpha。在 layoutSubviews
// **正在执行**的时候改子视图的 hidden，会立刻让这次布局失效 —— 系统于是在
// 同一次过渡里再跑一遍布局，Dock 就按两套宽度各摆一次图标（主列表先独占
// 全宽、再按 4:3 收回），用户看到的就是「整排图标先偏左/偏右，再滑到正确」。
//
// 这里只把「应用时机」推到下一轮 runloop：hidden 的最终结果完全一样，但不再
// 有「布局中途改视图状态」这一步。用 pending 标志合并，一次过渡里最多排一个。
static BOOL gTBStylePending = NO;
static void TBScheduleDockStyle(UIView *dockView) {
    if (!dockView || gTBStylePending) return;
    gTBStylePending = YES;
    __weak UIView *weakDock = dockView;
    dispatch_async(dispatch_get_main_queue(), ^{
        gTBStylePending = NO;
        UIView *dock = weakDock;
        if (!dock) return;
        @try {
            TBDockApplyStyle(dock);
        } @catch (__unused NSException *e) {}
    });
}

static void (*tb_orig_dockLayoutSubviews)(id, SEL);
static void tb_dockLayoutSubviews(id self, SEL _cmd) {
    if (tb_orig_dockLayoutSubviews) tb_orig_dockLayoutSubviews(self, _cmd);
    // 1.2.15：不再在布局回调里同步改视图状态（见 TBScheduleDockStyle）。
    @try {
        TBScheduleDockStyle((UIView *)self);
    } @catch (__unused NSException *e) {}
    // 1.2.14：只观测。Dock 的尺寸**或位置**变了就补一张快照。
    @try {
        TBDockGeoOnLayout(((UIView *)self).frame);
    } @catch (__unused NSException *e) {}
}

static void (*tb_orig_dockDidMoveToWindow)(id, SEL);
static void tb_dockDidMoveToWindow(id self, SEL _cmd) {
    if (tb_orig_dockDidMoveToWindow) tb_orig_dockDidMoveToWindow(self, _cmd);
    @try {
        TBDockApplyStyle((UIView *)self);
    } @catch (__unused NSException *e) {}
}

#pragma mark - iPad 风格浮动 Dock

static BOOL (*tb_orig_floatingDockSupported)(id, SEL);
static BOOL tb_floatingDockSupported(id self, SEL _cmd) {
    return YES;
}

static BOOL (*tb_orig_rootFolderSupportsDock)(id, SEL);
static BOOL tb_rootFolderSupportsDock(id self, SEL _cmd) {
    return YES;
}

static BOOL (*tb_orig_rootFolderWithDockSupportsDock)(id, SEL);
static BOOL tb_rootFolderWithDockSupportsDock(id self, SEL _cmd) {
    return YES;
}

static unsigned long long (*tb_orig_floatingDockMaxIcons)(id, SEL);
static unsigned long long tb_floatingDockMaxIcons(id self, SEL _cmd) {
    return 8;
}

// ★ 1.2.12：原样返回系统的值，不再硬编码 12.0。
//
// 这是整个工程里最后一个「凭空造出来的几何常量」。它直接决定浮动 Dock 的
// 内容宽度、图标落点与整体缩放比例 —— 也就是说，只要它和系统自己的算法
// 有一点不一致，横竖屏各自重算一次时就会先按一个宽度铺、再按另一个宽度收。
//
// 为什么现在才动它：真机证据已经把「数量」那条路彻底排除掉了 ——
//   · 选 1 个错位，选 3 个（= 系统默认值，我们一个数字都没改）照样错位；
//   · 日志里 maxSuggestions / _maxSuggestions / _numberOfRecents 全程一致；
//   · 对照的 FloatingDockXVI 从不动间距，也从不接管本方法。
// 剩下的差异里，只有这一条是「我们自己造的常量」。
static double (*tb_orig_floatingDockSpacing)(id, SEL);
static double tb_floatingDockSpacing(id self, SEL _cmd) {
    double orig = tb_orig_floatingDockSpacing ? tb_orig_floatingDockSpacing(self, _cmd) : 12.0;
    static BOOL logged = NO;
    if (!logged) {
        logged = YES;
        TBLog(@"dock", @"Dock 图标间距：系统原值 %.2f（1.2.12 起不再改写）", orig);
    }
    return orig;
}

// 1.2.6：这里原来挂着 SBFloatingDockView 的 layoutSubviews（1.2.5 加的
// 「尺寸变化 = 旋转」跟踪），已整段删除，原因见上面 tb_dockLayoutSubviews。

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
// 资源库和浮动 Dock 属于布局级改动，仍然需要注销，Root.plist 里已标注。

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

// 定义在下面「浮动 Dock：最近使用图标」一节。这里要清掉 0.6 秒值快照，
// 保证用户一改设置，下一次读就是新值。
static void TBDockSnapshotInvalidate(void);

static void TBSpringBoardPreferencesChanged(CFNotificationCenterRef center,
                                            void *observer,
                                            CFStringRef name,
                                            const void *object,
                                            CFDictionaryRef userInfo) {
    TBPreferencesInvalidate();
    TBDockSnapshotInvalidate();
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

#pragma mark - 浮动 Dock：最近使用图标

// iPad 的 Dock 右侧会显示「最近使用」，iPhone 上系统把这项关掉了。
// 打开它需要三件事，缺一件就会出现「看着像生效、其实只是默认值」的情况：
//
//   ① SBFloatingDockDefaults.recentsEnabled = YES
//      —— 系统根本不建这个列表时，后面的数量都没意义；
//   ② SBFloatingDockSuggestionsModel.maxSuggestions = 2 或 3
//      ★ 这才是「显示几个」的真正开关。
//        1.1.1 之前只钩了「名字里带 recent 的 getter」，而这个名字里
//        没有 recent —— 于是「选 2 永远不生效，选 3 看着生效」，
//        其实 3 只是 iPad 的默认值，不是我们改出来的；
//   ③ 容量要和数量一致 —— 1.2.8 起改成「创建时就注入」（见文件后面那段），
//      不再靠运行时裁剪集合。以前那套裁剪在真机日志里一次都没生效过，
//      却会在横竖屏切换时给布局塞不同身份的集合对象。
//
// ①②仍然每次实时读偏好，所以 2 / 3 之间切换不需要重装。

// ---- 1.2.6：一次算出「总开关 + 数量」，0.6 秒内复用同一份快照 ----
//
// 这两个值总是一起用（开关决定要不要接管、数量决定接管成几个），但各自
// 都要读一次偏好；而 Dock 在「旋转 / 回桌面」那一下会把它们连续调用几十次
// （真机日志里 100ms 内出现 11 行 Dock 出现）。
//
// 只要其中一次读到的值和相邻两次不一致（读失败、落盘窗口、cfprefsd 忙），
// 系统就会在动画中间看到「先关掉、再打开」或者「1 个 → 3 个 → 1 个」，
// 于是按新数量重铺一遍图标 —— 这就是错位和闪烁的来源。
//
// 所以：0.6 秒内的连续调用复用同一份快照，保证一次过渡动画期间值恒定。
// 用户真的改设置时，通知回调会调用 TBDockSnapshotInvalidate() 立刻作废，
// 不会出现「改了不生效」。
static BOOL      gTBDockSnapValid = NO;
static BOOL      gTBDockSnapGate = NO;
static NSInteger gTBDockSnapCount = 3;
static CFAbsoluteTime gTBDockSnapAt = 0;
static int       gTBDockSnapLoggedGate = -1;
static NSInteger gTBDockSnapLoggedCount = -1;
static const double kTBDockSnapTTL = 0.6;

// ★ 1.2.8：初始化时定下的「容量」。
//   系统的建议模型和它的视图控制器都是「创建时把容量当参数传进去」的，
//   之后布局就按这个数字排槽位。只要我们在这个时刻注入用户选的数量，
//   并且之后所有 getter 都返回同一个数字，容量在整个生命周期里就是常量。
//   -1 表示「还没定」，此时回落到实时读取。
static NSInteger gTBDockPinnedCount = -1;

static void TBDockSnapshotInvalidate(void) {
    gTBDockSnapValid = NO;
    gTBDockSnapAt = 0;
    gTBDockPinnedCount = -1;   // 用户改了设置：下一次重建重新定容量
}

// 读一次偏好算出 gate + count。读失败的那一半沿用上一次成功的值
// （读不到 ≠ 用户关掉了）。
static void TBDockSnapshotRefresh(void) {
    static BOOL gateLast = NO, gateSeen = NO;
    static NSInteger countLast = -1;

    BOOL gate = NO;
    if (TBool(kFloatingDock)) {
        gate = YES;
        gateSeen = YES;
    } else if (TBPreferencesChannel() != 0) {
        gate = NO;                 // 读到了，就是「关」
        gateSeen = YES;
    } else {
        gate = gateSeen ? gateLast : NO;   // 读不到：沿用上次
    }
    gateLast = gate;
    int gateChannel = TBPreferencesChannel();

    NSInteger n = TBInteger(kRecentCount, -1);
    NSInteger count;
    if (n < 0) {
        count = (countLast >= 0) ? countLast : 3;
    } else {
        if (n > 3) n = 3;
        countLast = n;
        count = n;
    }

    gTBDockSnapGate = gate;
    gTBDockSnapCount = count;
    gTBDockSnapAt = CFAbsoluteTimeGetCurrent();
    gTBDockSnapValid = YES;

    // ★ 1.2.8：只有「确实读到了新值、而且和钉住的容量不同」才跟着改。
    //   读失败（n < 0）时 count 是上次的值，不能拿来覆盖容量 ——
    //   否则一次读失败就会把 1 个变成 3 个，正是要防的那种跳变。
    //   用户真的在设置里改数字时，这里会自动跟上（即使通知没送到）。
    if (n >= 0 && gTBDockPinnedCount >= 0 && count != gTBDockPinnedCount) {
        gTBDockPinnedCount = count;
    }

    // 只有「值真的变了」才写一行：这一行就是判断「旋转时值有没有跳」的证据。
    int loggedGate = gate ? 1 : 0;
    if (gTBDockSnapLoggedGate != loggedGate || gTBDockSnapLoggedCount != count) {
        gTBDockSnapLoggedGate = loggedGate;
        gTBDockSnapLoggedCount = count;
        TBLog(@"dock", @"值：浮动 Dock=%@ · 最近使用=%ld 个（通道 %d）",
              gate ? @"开" : @"关", (long)count, gateChannel);
    }
}

// 读「要显示几个」。
//   0 = 关闭（不显示最近使用，recentsEnabled 也跟着返回 NO）
//   1 / 2 / 3 = 显示几个
static NSInteger TBRecentCountNow(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!gTBDockSnapValid || now - gTBDockSnapAt >= kTBDockSnapTTL) {
        TBDockSnapshotRefresh();
    }
    return gTBDockSnapCount;
}

static NSInteger TBRecentCountProvider(void) {
    // 容量一旦在初始化时定下来，就一直返回它：布局看到的是一个常量，
    // 不会在过渡动画中途因为一次读偏好失败而变脸。
    if (gTBDockPinnedCount >= 0) return gTBDockPinnedCount;
    return TBRecentCountNow();
}

// 浮动 Dock 总开关。同样走快照，读不到就沿用上一次。
static BOOL TBFloatingDockGateOn(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (!gTBDockSnapValid || now - gTBDockSnapAt >= kTBDockSnapTTL) {
        TBDockSnapshotRefresh();
    }
    return gTBDockSnapGate;
}

// recentsEnabled 用：数量为 0 时必须真的说不。
// 1.2.8：跟 getter 用同一个来源（pinned 优先），避免「开关说开、数量说 0」。
static BOOL TBRecentEnabledProvider(void) {
    return TBRecentCountProvider() > 0;
}

// ---- 1.2.12：recentsEnabled 的 setter 也接管 ----
//
// 老问题：我们只改了 getter，对象里**真正存下来的** `_recentsEnabled` 还是
// 系统写进去的那个值。于是「读 getter 的代码」看到 YES，「直接读 ivar 的代码」
// 看到 NO —— 同一个开关两个答案，排版自然对不上。
// 对照实现 FloatingDockXVI 是 getter + setter 一起接管，把存下来的值也钉住。
//
// 这个 hook 只做一件事：把「要写进去的布尔」换成当前设置对应的值。
// 签名最简单（id, SEL, BOOL），不碰布局、不碰控件。
static void (*tb_orig_setRecentsEnabled)(id, SEL, BOOL);
static void tb_setRecentsEnabled(id self, SEL _cmd, BOOL value) {
    if (TBFloatingDockGateOn()) {
        value = (TBRecentCountProvider() > 0);
    }
    if (tb_orig_setRecentsEnabled) tb_orig_setRecentsEnabled(self, _cmd, value);
}

// 交给 Toolbox.m 里的实时 getter 用：让它们的开关判定也走同一份快照。
// 不接管这个的话，getter 内部还是直接 TBool()，快照就白做了。
static BOOL TBDockGateResolver(NSString *key) {
    if (key.length && [key isEqualToString:kFloatingDock]) return TBFloatingDockGateOn();
    return TBool(key);
}


// 「名字里带 recent」只是一道粗筛，还必须再确认它**就是决定显示几个**的那一个。
// 1.2.10：见下面 TBHookRecentGetters 的说明 —— 这是安全模式与错位的共同教训。
static BOOL TBRecentNameIsCapacity(NSString *lower) {
    static NSSet<NSString *> *allow = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        allow = [NSSet setWithArray:@[ @"maxsuggestions", @"_maxsuggestions",
                                       @"maxrecents", @"_maxrecents",
                                       @"numberofrecents", @"_numberofrecents",
                                       @"maxrecentcount", @"_maxrecentcount" ]];
    });
    return [allow containsObject:lower];
}

static BOOL TBRecentNameIsEnabledFlag(NSString *lower) {
    return [lower isEqualToString:@"recentsenabled"] ||
           [lower isEqualToString:@"_recentsenabled"] ||
           [lower isEqualToString:@"isrecentsenabled"];
}

// 名字里带 recent 的无参 getter：
//   · 白名单中的「容量 / 开关」→ 用户选的数量 / YES；
//   · 其余一律**原样返回**，只在日志里记一笔名字，方便下一轮定位。
//
// ★ 1.2.10 —— 这里以前是「凡名字带 recent 的整数 getter 全改成用户选的数量」。
//   这是两个 bug 的共同来源：
//     · 错位：这些类上有 recent 字样、含义却完全不同的 getter（列偏移、
//       间距、可见条数、索引…），被强行改成 1 之后，Dock 排版就按错的
//       数字去摆。FloatingDockXVI 只改 maxSuggestions 一个名字，从来不错位，
//       差别就在这里。
//     · 安全模式：作用面越宽，越容易碰到某个返回值类型/语义不兼容的方法。
//   现在只改真正决定「显示几个」的那几个名字，作用面和 FloatingDockXVI 对齐。
//
// 1.2.8：返回对象（@）的那一类（currentDisplayItems /
//   currentRecentDisplayItems）不接管 —— 日志证明它们从来不需要裁剪。
static NSInteger TBHookRecentGetters(Class cls, BOOL asClassMethod) {
    if (!cls) return 0;
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return 0;

    unsigned int total = 0;
    Method *methods = class_copyMethodList(target, &total);
    if (!methods) return 0;

    NSInteger hooked = 0;
    for (unsigned int i = 0; i < total; i++) {
        SEL sel = method_getName(methods[i]);
        if (!sel) continue;
        if (method_getNumberOfArguments(methods[i]) != 2) continue;

        NSString *name = [NSStringFromSelector(sel) lowercaseString];
        if (![name containsString:@"recent"]) continue;

        const char *types = method_getTypeEncoding(methods[i]);
        if (!types) continue;
        char ret = types[0];

        if (ret == 'c' || ret == 'B' || ret == 'b') {
            if (!TBRecentNameIsEnabledFlag(name)) continue;
            // 实时值：选「关闭」时要真的返回 NO，所以不能用 Forced 版本
            if (TBHookBoolGetterLive(cls, sel_getName(sel), asClassMethod,
                                     TBRecentEnabledProvider, kFloatingDock)) hooked++;
        } else if (ret == 'q' || ret == 'Q' || ret == 'i' || ret == 'I' ||
                   ret == 'l' || ret == 'L' || ret == 's' || ret == 'S') {
            if (!TBRecentNameIsCapacity(name)) {
                // 只记一行，不动它的返回值。
                TBLog(@"dock", @"  recent getter 原样返回：%s -%s",
                      class_getName(cls), sel_getName(sel));
                continue;
            }
            if (TBHookIntegerGetterLive(cls, sel_getName(sel), asClassMethod,
                                        TBRecentCountProvider, kFloatingDock)) hooked++;
        } else if (ret == '@') {
            // 1.2.8：集合 getter 不再接管（见上面的说明）。
            continue;
        }
    }
    free(methods);
    return hooked;
}

// 扫描一个「Dock 最近使用相关」的类：
//   · maxSuggestions（无参整数）→ 用户选的数量（1.2.8 起返回「初始化时定下的常量」）。
//   · 名字带 recent 的布尔 getter（recentsEnabled）→ YES。
//   · 集合 getter 不再接管（1.2.8 删除，原因见上）。
//
// 下面这个「写 ivar」的动作只留给一条路径：**用户主动改设置**的那一刻
// （TBDockApplyNow）。那时 Dock 已经在屏上、模型早就建好了，只有把内存里的
// 容量改掉再重建列表，才不用注销桌面。正常旋转 / 回桌面的路径上我们一行
// 都不写 —— 容量在 init 时就已经是常量了。
static void TBWriteIntegerIvar(id obj, const char *name, unsigned long long value) {
    if (!obj || !name) return;
    @try {
        Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
        if (!iv) return;
        const char *type = ivar_getTypeEncoding(iv);
        if (!type || type[0] == '\0') return;

        uint8_t *base = (uint8_t *)(__bridge void *)obj + ivar_getOffset(iv);
        if (type[0] == 'Q' || type[0] == 'q' || type[0] == 'L' || type[0] == 'l') {
            *(unsigned long long *)base = value;       // 8 字节整数
        } else if (type[0] == 'I' || type[0] == 'i' || type[0] == 'S' || type[0] == 's') {
            *(uint32_t *)base = (uint32_t)value;       // 4 字节整数
        } else if (type[0] == 'B' || type[0] == 'c' || type[0] == 'C') {
            *(uint8_t *)base = (uint8_t)(value ? 1 : 0);   // 1 字节布尔
        }
    } @catch (__unused NSException *e) {}
}

static void TBDockApplyMaxSuggestionsIvar(id model) {
    TBWriteIntegerIvar(model, "_maxSuggestions", (unsigned long long)TBRecentCountProvider());
}

// ---- 1.2.12：让「最近使用开关」的 ivar 与 getter 说同一句话 ----
//
// 以前我们只接管了 `recentsEnabled` 这个 **getter**（返回 YES/NO），
// 对象里的 `_recentsEnabled` 布尔 ivar 一直是系统写进去的原值。
// SpringBoard 里读这个开关的地方不止一处：有的走 getter（拿到 YES），
// 有的直接读 ivar（拿到 NO）。两拨代码对「有没有最近使用」的判断不一致时，
// 排版就会先按 4 个图标铺、再按 5 个图标铺 —— 用户看到的就是错位一下再归位。
//
// `SBFloatingDockSuggestionsModel` 的 ivar 清单里确实有 `_recentsEnabled(B)`。
// 对照实现 FloatingDockXVI 是同时接管 getter 和 setter、把「存下来的值」
// 也钉成 YES，所以它没有这个问题。这里补齐同一件事。
//
// 只在「第一次 Dock 出现」和「用户改设置」两个时机写，不在过渡动画里反复写。
static long long TBReadIntegerIvar(id obj, const char *name);   // 定义在下面

// 1.2.14：改成返回「是否真的写了」。调用方用它判断要不要重建列表 ——
// 没变就一个字节都不写、也不重建，把 0.0/0.5/2.0 秒那三次复核的成本降到 0。
static BOOL TBDockSyncRecentsFlag(id model) {
    if (!model) return NO;
    long long cur = TBReadIntegerIvar(model, "_recentsEnabled");
    if (cur < 0) return NO;                               // 没有这个 ivar，跳过
    unsigned long long want = (TBRecentCountProvider() > 0) ? 1 : 0;
    if ((unsigned long long)cur == want) return NO;       // 已经一致，一个字节都不写
    TBWriteIntegerIvar(model, "_recentsEnabled", want);
    TBLog(@"dock", @"  最近使用开关 ivar 已对齐：%lld → %llu", cur, want);
    return YES;
}

// 读当前 ivar 值（既用于日志，也用于「值没变就不写」的判断）。
static long long TBReadIntegerIvar(id obj, const char *name) {
    if (!obj || !name) return -1;
    @try {
        Ivar iv = class_getInstanceVariable(object_getClass(obj), name);
        if (!iv) return -1;
        const char *type = ivar_getTypeEncoding(iv);
        if (!type || type[0] == '\0') return -1;
        uint8_t *base = (uint8_t *)(__bridge void *)obj + ivar_getOffset(iv);
        if (type[0] == 'Q' || type[0] == 'q' || type[0] == 'L' || type[0] == 'l') {
            return (long long)(*(unsigned long long *)base);
        }
        if (type[0] == 'I' || type[0] == 'i' || type[0] == 'S' || type[0] == 's') {
            return (long long)(*(uint32_t *)base);
        }
        // 1.2.12：BOOLean / char 也要能读 —— 建议模型里的 _recentsEnabled 是 (B)，
        // 以前这里返回 -1，日志里就看不到它到底是 0 还是 1（那正是本轮要看的）。
        if (type[0] == 'B' || type[0] == 'c' || type[0] == 'C') {
            return (long long)(*(uint8_t *)base);
        }
    } @catch (__unused NSException *e) {}
    return -1;
}

static long long TBReadMaxSuggestionsIvar(id model) {
    return TBReadIntegerIvar(model, "_maxSuggestions");
}

// ---- 1.2.11：只读自检 ----
//
// 「槽位 3 却只显示 1 个」这个猜测已经连着几版没被证实，因为没人知道系统
// 到底把「按几个槽位排版」存在哪个字段里。与其继续猜，不如把对象的 ivar
// 原样打印一次 —— 名字、类型、当前值全在日志里，下一轮直接对着改。
//
// 这段**只读**：不改任何值、不装在布局热路径上（只在 Dock 出现 / 视图加载
// 这种一次性时机调用），每个类最多打一次。
static void TBDockDumpIvarsOnce(id obj, NSString *tag) {
    if (!obj) return;
    static NSMutableSet *seen = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ seen = [NSMutableSet set]; });

    NSString *cls = NSStringFromClass([obj class]);
    @synchronized (seen) {
        if (cls.length == 0 || [seen containsObject:cls] || seen.count >= 6) return;
        [seen addObject:cls];
    }

    @try {
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList(object_getClass(obj), &n);
        if (!ivars) return;
        NSMutableString *out = [NSMutableString string];
        for (unsigned int i = 0; i < n && i < 20; i++) {
            const char *nm = ivar_getName(ivars[i]);
            const char *tp = ivar_getTypeEncoding(ivars[i]);
            if (!nm) continue;
            long long v = TBReadIntegerIvar(obj, nm);   // 非整数类型会返回 -1
            [out appendFormat:@"%s(%s)=%lld ", nm, tp ? tp : "?", v];
        }
        free(ivars);
        TBLog(@"dock", @"%@ %@ 的 ivar：%@", tag, cls, out);
    } @catch (__unused NSException *e) {}
}

// 最近一次见到的建议模型。开关变更时要靠它立刻重建，否则
// 「系统在启动时把 2 写进 ivar，之后只读 ivar」这种情况会一直显示 2 个 ——
// 这正是「选 3 还是 2 个」的成因。
static __weak id gTBDockModel = nil;

// 诊断用：把「模型现在真的有几个显示项、几个最近使用项」写进日志。
// 这一行是判断「到底卡在哪一层」的关键：
//   · 目标 3、maxSuggestions 3、最近使用项 3 → 已经生效；
//   · 目标 3、maxSuggestions 3、最近使用项 2 → 还有别的上限（不是数量 getter 的问题）。
static void TBLogDockCounts(id model, NSString *tag) {
    if (!model) return;

    // ★ 1.2.5：先判节流，再取集合。
    //   以前是先调 currentDisplayItems / currentRecentDisplayItems，再交给
    //   TBLogThrottled 决定要不要写 —— 于是「回桌面」那种 Dock 出现十几次的
    //   时刻，每一下都会真的去问一次集合。这些 getter 在过渡动画中间被反复
    //   调用，日志不要就不要问。
    //（1.2.8 起这两个 getter 已经完全不被我们接管，这里只是只读查询。）
    static CFAbsoluteTime lastLog = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastLog < 1.5) return;
    lastLog = now;

    @try {
        // ★ 1.2.12：不再调用 currentDisplayItems / currentRecentDisplayItems。
        //   这两个是建议模型的「惰性计算入口」，在过渡动画中间问一次，就可能
        //   让它顺手把显示项重算一遍 —— 我们只是想写日志，不该有这种副作用。
        //   改成直接读 ivar（纯内存读，不触发任何计算）。
        long long maxSug = TBReadIntegerIvar(model, "_maxSuggestions");
        long long enabled = TBReadIntegerIvar(model, "_recentsEnabled");
        TBLog(@"dock", @"%@：容量 %lld · recentsEnabled=%lld · 目标 %ld",
              tag, maxSug, enabled, (long)TBRecentCountProvider());
    } @catch (__unused NSException *e) {}
}

// ---- 1.2.8：容量在「创建时」就是常量（借鉴 FloatingDockXVI） ----
//
// 现象：横屏 App → 转竖屏 → 上滑回桌面，最近使用那个图标先以错误的尺寸 /
// 位置画一下，随后才归位。
//
// 1.2.6 / 1.2.7 已经排除了「值在跳」和「集合被换掉」：真机日志里旋转全程都是
// `maxSuggestions 1 → 1`、`显示项 1 · 最近使用项 1`，`集合 …` 一行都没有；
// 1.2.7 把图层动画摘掉也照样错位。剩下唯一说得通的一层是**布局容量**：
//
//   系统里有两个数字是在对象「创建时」当参数传进去的 ——
//     · SBFloatingDockSuggestionsModel
//         -initWithMaximumNumberOfSuggestions:iconController:…
//     · SBFloatingDockSuggestionsViewController
//         -initWithNumberOfRecents:iconController:…
//   它们决定「最近使用」这一块按几个槽位排版。我们以前只把 maxSuggestions
//   这个 getter 改成 N，而初始化时传进去的仍是系统默认值（iPad 上是 4）。
//   于是「槽位 4 个」和「实际图标 1 个」长期不一致：平时看不出来，一旦横竖屏
//   切换要重算布局，系统先按 4 个槽位铺一遍、再按 1 个收一遍 —— 用户看到的
//   就是错位一下再归位。
//
// 参照 FloatingDockXVI（开源，iOS 16 实测无此问题）的做法：在 init 里把第一个
// 参数直接换成目标数量，容量从出生那一刻就是常量。这样既不需要运行时改 ivar，
// 也不需要摘动画。
//
// 参数个数：iOS 16 的 model init 是 8 个参数（self + _cmd + 8 = 10），
// iOS 15 是 9 个（= 11）。这里只认 8 参数版；装不上就跳过 —— getter 那条路
// 仍然兜底，不会因此崩溃。
static id (*tb_orig_suggModelInit)(id, SEL, unsigned long long,
                                   id, id, id, id, id, id, id);
static id tb_suggModelInit(id self, SEL _cmd, unsigned long long count,
                           id a1, id a2, id a3, id a4, id a5, id a6, id a7) {
    if (TBFloatingDockGateOn()) {
        unsigned long long was = count;
        NSInteger want = TBRecentCountNow();
        gTBDockPinnedCount = want;          // 之后所有 getter 都返回它
        gTBDockModel = self;
        count = (unsigned long long)want;
        TBLog(@"dock", @"建议模型创建：容量 %llu → %llu", was, count);
    }
    if (!tb_orig_suggModelInit) return self;
    return tb_orig_suggModelInit(self, _cmd, count, a1, a2, a3, a4, a5, a6, a7);
}

// 上次见到的建议视图控制器。用户改设置时要同步它的槽位数。
static __weak id gTBDockVC = nil;

static id (*tb_orig_suggVCInit)(id, SEL, unsigned long long, id, id, id, id, id);
static id tb_suggVCInit(id self, SEL _cmd, unsigned long long recents,
                        id a1, id a2, id a3, id a4, id a5) {
    if (TBFloatingDockGateOn()) {
        if (gTBDockPinnedCount < 0) gTBDockPinnedCount = TBRecentCountNow();
        unsigned long long was = recents;
        recents = (unsigned long long)gTBDockPinnedCount;
        gTBDockVC = self;
        if (was != recents) {
            TBLog(@"dock", @"建议视图创建：槽位 %llu → %llu", was, recents);
        }
    }
    if (!tb_orig_suggVCInit) return self;
    return tb_orig_suggVCInit(self, _cmd, recents, a1, a2, a3, a4, a5);
}

// 把视图控制器的「槽位数」按白名单纠正一遍。返回纠正了几个。
// 只写「存在且类型是整数」的 ivar；每处改动都记一行日志（带前后值）。
static int TBDockFixVCSlots(id self, NSString *tag) {
    if (!self) return 0;
    // 1.2.14：用 pinned 值而不是「实时读」。
    //   模型的所有 getter 返回的都是 pinned，槽位必须和它同一个来源；
    //   否则一次读偏好失败就会写出「模型 3、槽位 1」这种分叉。
    NSInteger want = TBRecentCountProvider();
    if (want < 0) want = 0;
    if (want > 3) want = 3;
    static const char *names[] = { "_numberOfRecents", "_maxRecents", "_recentCount" };
    int fixed = 0;
    for (size_t i = 0; i < sizeof(names) / sizeof(names[0]); i++) {
        long long now = TBReadIntegerIvar(self, names[i]);
        if (now < 0) continue;                       // 没有这个 ivar
        if (now == (long long)want) continue;        // 已经是目标值
        TBWriteIntegerIvar(self, names[i], (unsigned long long)want);
        TBLog(@"dock", @"  视图槽位（%@）：%s %lld → %ld", tag, names[i], now, (long)want);
        fixed++;
    }
    return fixed;
}

// ---- 1.2.11：recents 视图加载前后的观测点 ----
//
// ★ 1.2.14：**只保留「原实现之前」那一次，删掉「原实现之后」那一次。**
//
//   两次的作用完全不同，1.2.13 把它们一视同仁才是问题：
//     · 之前那次：此时 VC 的子视图还没建，原实现会按我们写的槽位数去建
//       图标列表 —— 和 init 注入是一个意思，只是多一层兜底（万一
//       initWithNumberOfRecents: 的签名在某个小版本上对不上，init hook
//       装不上，这一次就是唯一的保险）。
//     · 之后那次：子视图已经按系统值建好了，再改 ivar 就是「视图树按 A、
//       ivar 说 B」。下一次重算布局先按 A 铺、再按 B 收 —— 用户看到的
//       「错位一下才正确」。1.2.11 日志里那行 `_numberOfRecents 3 → 1`
//       就是这一次干的。已删除。
//
//   对照实现 FloatingDockXVI 连这一步都没有（它只在 init 改入参）；我们保留
//   「之前那次」纯粹是给 init hook 兜底，写在最前面，不产生任何中间状态。
//
//   另外三个注释里提到的真机证据：
//     · `20:32:23.799` 关闭最近使用后，SBDockSuggestionsIconListView 宽度已经
//       是 0，里面却还挂着 3 个 SBIconView，坐标 (-2,-2)/(44,-2)/(90,-2)
//       —— 没被清掉的孤儿图标视图，正是「错位一下」的载体；
//     · 紧邻的前一毫秒 `20:32:22.665 视图槽位：_numberOfRecents 3 → 0`：
//       列表里还有 3 个图标视图、槽位被写成 0、同一轮又去重建列表，
//       这就是那次注销进安全模式的特征。现在这两件事已经分到两轮 runloop
//       （见 TBDockApplyNow）。
static void (*tb_orig_suggVCViewDidLoad)(id, SEL);
static void tb_suggVCViewDidLoad(id self, SEL _cmd) {
    BOOL on = TBFloatingDockGateOn();

    if (on) {
        @try {
            gTBDockVC = self;
            TBDockDumpIvarsOnce(self, @"建议视图控制器");
            // 原实现之前：子视图还没建，改了之后原实现就按新值建。
            TBDockFixVCSlots(self, @"加载视图前");
        } @catch (__unused NSException *e) {}
    }

    if (tb_orig_suggVCViewDidLoad) tb_orig_suggVCViewDidLoad(self, _cmd);

    // 原实现之后：一个字都不写（原因见上）。
}

// ---- 1.2.13：只读几何自检 ----
//
// 1.2.8 ~ 1.2.12 把「数量 / 槽位 / 集合 / 动画 / 图标间距」五条路全部排除了：
//   · 选 1 个错位，选 3 个（= 系统默认值，一个数字都没改）照样错位；
//   · 日志里 maxSuggestions / _maxSuggestions / _numberOfRecents 全程一致；
//   · 间距已回归系统原值 17.00，仍旧错位；
//   · 1.2.7 摘掉图层动画，无效。
// 那就只剩「某个视图在过渡里先按旧方向算了一遍 frame」这一种可能。猜没有意义，
// 直接把那一刻的视图几何打出来：
//   · 只读 class / 窗口坐标 frame / 缩放 / hidden / 容量 / 方向适配标志；
//   · 不写任何属性、不调 layout、不请求任何会重算的东西；
//   · 两个触发点：Dock 出现（前 4 次回调 + 0.10s / 0.35s 各一张）、
//     Dock 的 bounds **或位置**变化（1.2.15 起 ≥0.06s 一张，覆盖「桌面自己在转、
//     Dock 已在屏上」以及「整排图标横向滑一下」这两种不会触发
//     dockViewDidBecomeVisible 的情况）；
//   · 每条最多 22 行，内容完全相同就跳过，全程最多 240 条。
// 这批日志只用于定位，不带任何行为改变。
static NSInteger gTBGeoBurst = 0;
static CFAbsoluteTime gTBGeoBurstAt = 0;
static NSInteger gTBGeoTotal = 0;
static NSString *gTBGeoLastText = nil;

static BOOL TBGeoInteresting(const char *name) {
    if (!name) return NO;
    return (strstr(name, "Dock") != NULL || strstr(name, "Platter") != NULL ||
            strstr(name, "Suggest") != NULL || strstr(name, "IconList") != NULL ||
            strstr(name, "IconView") != NULL);
}

static long long TBGeoReadInt(id obj, const char *selName) {
    SEL sel = sel_registerName(selName);
    if (!obj || ![(id)obj respondsToSelector:sel]) return -1;
    @try {
        return (long long)((unsigned long long (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (__unused NSException *e) {}
    return -1;
}

// bool 返回值必须按 BOOL 读：arm64 上小整数返回只保证低位有效，
// 当成 unsigned long long 读会把高位垃圾当成 true。
static BOOL TBGeoReadBool(id obj, const char *selName) {
    SEL sel = sel_registerName(selName);
    if (!obj || ![(id)obj respondsToSelector:sel]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (__unused NSException *e) {}
    return NO;
}

static id TBGeoReadObj(id obj, const char *selName) {
    SEL sel = sel_registerName(selName);
    if (!obj || ![(id)obj respondsToSelector:sel]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (__unused NSException *e) {}
    return nil;
}

// 在视图树里找第一个类名包含 needle 的视图（先父后子，所以拿到的是最外层那个）。
static UIView *TBGeoFindView(UIView *root, const char *needle, int depth, NSInteger *visited) {
    if (!root || depth < 0 || *visited >= 6000) return nil;
    (*visited)++;
    const char *cn = class_getName([root class]);
    if (cn && strstr(cn, needle)) return root;
    for (UIView *sub in root.subviews) {
        UIView *hit = TBGeoFindView(sub, needle, depth - 1, visited);
        if (hit) return hit;
    }
    return nil;
}

static void TBGeoWalk(UIView *view, int depth, NSMutableString *out,
                      NSInteger *lines, NSInteger *visited) {
    if (!view || depth < 0 || *lines >= 22 || *visited >= 6000) return;
    (*visited)++;

    const char *cn = class_getName([view class]);

    // 图标视图是叶子，记一行就够了，不再往下翻。
    BOOL isIconView = (cn && strstr(cn, "IconView") != NULL);

    if (TBGeoInteresting(cn)) {
        CGRect win = [view convertRect:view.bounds toView:nil];
        CGAffineTransform t = view.transform;
        double sx = sqrt(t.a * t.a + t.c * t.c);
        double sy = sqrt(t.b * t.b + t.d * t.d);

        NSMutableString *extra = [NSMutableString string];
        if (cn && strstr(cn, "IconList") != NULL) {
            // maximumIconCount 是个可能触发惰性布局度量的 getter，
            // 每个类只问一次，避免在过渡动画里反复惊动它。
            static NSMutableSet *probed = nil;
            NSString *clsKey = [NSString stringWithUTF8String:cn];
            long long cap = -2;
            if (!probed) probed = [NSMutableSet set];
            if (clsKey && ![probed containsObject:clsKey]) {
                [probed addObject:clsKey];
                cap = TBGeoReadInt(view, "maximumIconCount");
            }
            // 这两个只读 ivar / 标志位，问多少次都不会有副作用
            int adap = TBGeoReadBool(view, "adaptsOrientationToTraitCollection") ? 1 : 0;
            int vert = TBGeoReadBool(view, "isVertical") ? 1 : 0;
            if (cap >= 0) [extra appendFormat:@" cap=%lld", cap];
            [extra appendFormat:@" 适配方向=%d 竖排=%d", adap, vert];
        }
        if (cn && (strstr(cn, "IconList") != NULL || strstr(cn, "IconView") != NULL)) {
            id loc = TBGeoReadObj(view, "iconLocation");
            if ([loc isKindOfClass:[NSString class]]) [extra appendFormat:@" %@", loc];
        }

        // 「布局算出来的目标值」和「屏幕上此刻实际画在哪」经常不一样（动画途中）。
        // 两个都记，才能分清是布局算错了，还是动画还没走到位。
        NSString *dyn = @"";
        CALayer *pl = view.layer.presentationLayer;
        if (pl) {
            CGRect f = view.layer.frame;
            CGRect p = pl.frame;
            if (fabs(p.origin.x - f.origin.x) > 0.5 || fabs(p.origin.y - f.origin.y) > 0.5 ||
                fabs(p.size.width - f.size.width) > 0.5 || fabs(p.size.height - f.size.height) > 0.5) {
                dyn = [NSString stringWithFormat:@" 屏幕中(%.0f,%.0f %.0fx%.0f)",
                       p.origin.x, p.origin.y, p.size.width, p.size.height];
            }
        }

        [out appendFormat:@"%@ (%.0f,%.0f %.0fx%.0f) s%.2f/%.2f%@%@%@",
             [NSString stringWithUTF8String:cn ? cn : "?"],
             win.origin.x, win.origin.y, win.size.width, win.size.height, sx, sy,
             view.hidden ? @" 隐藏" : @"", extra, dyn];
        (*lines)++;
        [out appendString:@"\n"];
    }

    if (isIconView) return;
    for (UIView *sub in view.subviews) {
        if (*lines >= 22) break;
        TBGeoWalk(sub, depth - 1, out, lines, visited);
    }
}

static void TBDockGeoCapture(NSString *tag) {
    // 1.2.15：位置变化也采样之后，一次旋转会多出 4~5 张，上限提到 240。
    //   内容完全相同的快照仍然会被丢掉（见下面的 gTBGeoLastText 去重），
    //   所以实际日记增量只有十几张。
    if (gTBGeoTotal >= 240) return;

    @try {
        UIApplication *app = [UIApplication sharedApplication];
        NSMutableArray *roots = [NSMutableArray array];
        long long orient = -1;
        @try {
            id scenes = [app valueForKey:@"connectedScenes"];
            if ([scenes isKindOfClass:[NSSet class]]) {
                for (id scene in (NSSet *)scenes) {
                    if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                    for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                        if (window.hidden || window.alpha < 0.05) continue;
                        [roots addObject:window];
                        if (orient < 0) orient = (long long)((UIWindowScene *)scene).interfaceOrientation;
                    }
                }
            }
        } @catch (__unused NSException *e) {}
        if (roots.count == 0) {
            @try {
                id windows = [app valueForKey:@"windows"];
                if ([windows isKindOfClass:[NSArray class]]) [roots addObjectsFromArray:(NSArray *)windows];
            } @catch (__unused NSException *e) {}
        }
        if (roots.count == 0) return;

        NSMutableString *out = [NSMutableString string];
        NSInteger lines = 0, visited = 0;
        for (UIView *root in roots) {
            if (lines >= 22) break;
            if (root.hidden || root.alpha < 0.05) continue;

            // 先定位 Dock 容器，再从它往下翻。不能从窗口直接遍历 ——
            // 首页那一堆 SBIconView 会先占满行数配额，根本走不到 Dock。
            UIView *dock = TBGeoFindView(root, "FloatingDock", 10, &visited);
            if (!dock) dock = TBGeoFindView(root, "Dock", 10, &visited);
            if (!dock) continue;

            [out appendFormat:@"窗口 %@ %.0fx%.0f → 容器 %@\n",
                 NSStringFromClass([root class]), root.bounds.size.width, root.bounds.size.height,
                 NSStringFromClass([dock class])];
            TBGeoWalk(dock, 6, out, &lines, &visited);
        }
        if (lines == 0) return;
        if (gTBGeoLastText && [gTBGeoLastText isEqualToString:out]) return;   // 一模一样就不重复写
        gTBGeoLastText = [out copy];
        gTBGeoTotal++;

        // 一次写完（一次落盘），不要 22 行各写一次 ——
        // 这个 hook 跑在 Dock 出现的那几十毫秒里，日志本身不能变成干扰源。
        NSString *text = [NSString stringWithFormat:@"%@ 方向=%lld\n%@", tag, orient, out];
        TBLog(@"geo", @"%@", text);
    } @catch (__unused NSException *e) {}
}

// Dock 的 bounds 或位置变了（出现 / 旋转 / 缩放 / 上下滑动）时补一张快照。
// 只在布局回调里做「比较 + 调度」，遍历与落盘全部推迟到下一轮 runloop。
static CGSize gTBGeoLastDockSize = {0, 0};
static CGFloat gTBGeoLastDockY = -100000;
static CFAbsoluteTime gTBGeoLayoutAt = 0;

// ★ 1.2.15：以前只盯「尺寸变化」。但旋转回桌面时 Dock 的尺寸一直是 390×77，
//   变的只有 y（856 → 767 那一下），所以「整排图标横向滑一下」的那一帧
//   从来没被采到过 —— 六轮日志里 x 永远是最终的 22/68/114/160。
//   现在位置变化也算一次触发，节流从 0.12s 收紧到 0.06s：
//   一次 0.3s 的过渡大致能采到 4~5 帧，足以看清 x 到底变没变。
static void TBDockGeoOnLayout(CGRect frame) {
    CGSize size = frame.size;
    if (size.width < 1 || size.height < 1) return;

    BOOL sizeChanged = (fabs(size.width - gTBGeoLastDockSize.width) > 0.5 ||
                        fabs(size.height - gTBGeoLastDockSize.height) > 0.5);
    BOOL posChanged = (fabs(frame.origin.y - gTBGeoLastDockY) > 1.0);
    if (!sizeChanged && !posChanged) return;
    gTBGeoLastDockSize = size;
    gTBGeoLastDockY = frame.origin.y;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gTBGeoLayoutAt < 0.06) return;
    gTBGeoLayoutAt = now;
    NSString *tag = sizeChanged ? @"Dock 尺寸变化" : @"Dock 位置变化";
    dispatch_async(dispatch_get_main_queue(), ^{
        TBDockGeoCapture(tag);
    });
}

// 一次「Dock 出现」里被调用 4~6 次，这里取前 4 次；
// 另外在 +0.10s / +0.35s 各补一张，覆盖「动画走完之后」的状态。
static void TBDockGeoDump(NSString *tag) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gTBGeoBurstAt > 0.9) gTBGeoBurst = 0;   // 上一轮出现已经过去 → 计数重来
    gTBGeoBurstAt = now;
    if (gTBGeoBurst >= 4) return;
    gTBGeoBurst++;

    if (gTBGeoBurst == 1 && tag.length) {
        NSString *t1 = [tag stringByAppendingString:@" +0.10s"];
        NSString *t2 = [tag stringByAppendingString:@" +0.35s"];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ TBDockGeoCapture(t1); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ TBDockGeoCapture(t2); });
    }
    TBDockGeoCapture(tag);
}

// Dock 出现：只观测，一行都不改。
// 1.2.8 起容量在 init 时就定死了，这里不需要再写 ivar、也不需要摘动画。
static void (*tb_orig_dockDidBecomeVisible)(id, SEL);
static void tb_dockDidBecomeVisible(id self, SEL _cmd) {
    BOOL on = TBFloatingDockGateOn();
    if (on) {
        gTBDockModel = self;
        // init hook 没装上（机型 / 小版本参数不同）时的兜底：
        // 在这里把容量钉住，保证 getter 和布局看到的是同一个数字。
        if (gTBDockPinnedCount < 0) gTBDockPinnedCount = TBRecentCountNow();

        // ★ 1.2.12：让模型里的 _recentsEnabled 与 getter 一致。
        //   写在原实现之前 —— 后面那次重建读到的就是一致的值。
        //   每个进程只做一次，绝不在过渡动画里反复写这个字节。
        static BOOL syncedOnce = NO;
        if (!syncedOnce) {
            syncedOnce = YES;
            TBDockSyncRecentsFlag(self);
        }
    }

    if (tb_orig_dockDidBecomeVisible) tb_orig_dockDidBecomeVisible(self, _cmd);

    if (!on) return;
    TBDockDumpIvarsOnce(self, @"建议模型");
    // 1.2.14：这一行补上「视图槽位」。之前只有模型侧的数字，看不到
    // 「模型说 3、视图还按 1 个槽位排」这种分叉 —— 而那正是错位最可能的形态。
    // 纯内存读，不发消息、不触发布局。
    TBLog(@"dock", @"Dock 出现：容量 %ld（模型 maxSuggestions %lld · 视图槽位 %lld）",
          (long)TBRecentCountProvider(), TBReadMaxSuggestionsIvar(self),
          TBReadIntegerIvar(gTBDockVC, "_numberOfRecents"));
    TBLogDockCounts(self, @"Dock 出现");
    TBDockGeoDump(@"Dock 出现");
}

// 直接调原始实现重建列表（不装 hook，避免和我们自己互相递归）。
static void TBDockReloadModel(id model) {
    if (!model) return;
    SEL sel = sel_registerName("_reloadRecentsAndSuggestions");
    if (![model respondsToSelector:sel]) return;
    IMP imp = class_getMethodImplementation(object_getClass(model), sel);
    if (!imp) return;
    ((void (*)(id, SEL))imp)(model, sel);
}

// 把「当前偏好值」套到已经在内存里的模型 / 视图上，并让它重建一次列表。
// 不这么做的话，改完设置回桌面时 Dock 早就在屏上了，
// dockViewDidBecomeVisible 不会再触发 → 数量永远是上一次的值。
//
// ★ 1.2.14：写入顺序整段重排，这是那次安全模式的直接修复。
//
//   1.2.13 的顺序是：
//       模型 _maxSuggestions = 0
//       模型 _recentsEnabled  = 0
//       视图 _numberOfRecents = 0      ← 列表里还有 3 个图标视图
//       _reloadRecentsAndSuggestions    ← 同一轮 runloop
//   日志 `20:32:22.665 视图槽位：3 → 0` 后面紧跟着 3 个孤儿 SBIconView
//   停在 (-2,-2)/(44,-2)/(90,-2)，以及那一次注销进安全模式 —— 都是因为
//   「容量先说 0、视图里还挂着 3 个」这个中间状态被重建流程撞上了。
//
//   现在的顺序：
//       ① 只改模型的两个 ivar（纯数据，不涉及视图树）
//       ② 值真的变了才 _reloadRecentsAndSuggestions（由系统自己增删图标视图，
//          它会走正常的 data source 路径，不会留下孤儿）
//       ③ 视图槽位推迟到下一轮 runloop 再写 —— 那时图标视图已经按新容量
//          收敛完，写一个数字只是让 ivar 和视图树对齐，不产生中间状态
//
//   另外加了防重入：开关通知可能连发、0.5s / 2.0s 两次复核也会叠上来，
//   同一时刻只允许一条应用流程在跑。
static BOOL gTBDockApplying = NO;

static void TBDockApplyNow(NSString *reason) {
    if (gTBDockApplying) return;
    gTBDockApplying = YES;
    @try {
        // ★ 1.2.6：用户刚改了设置，先把 0.6 秒快照作废，否则会拿旧值套一遍。
        TBDockSnapshotInvalidate();
        if (!TBFloatingDockGateOn()) return;
        NSInteger want = TBRecentCountNow();
        gTBDockPinnedCount = want;          // 改完之后以新值为准

        id model = gTBDockModel;
        id vc = gTBDockVC;
        if (!model && !vc) {
            TBLog(@"dock", @"%@：目标 %ld 个，但还没拿到建议模型（等 Dock 出现时套用）", reason, (long)want);
            return;
        }

        // ① 模型：只动数据。maxSuggestions 决定「给几个」，recentsEnabled
        //    决定「这块要不要存在」，两个都要和用户选项一致。
        long long before = TBReadMaxSuggestionsIvar(model);
        BOOL changed = NO;
        if (model) {
            changed = (before != (long long)want);
            TBDockApplyMaxSuggestionsIvar(model);
            if (TBDockSyncRecentsFlag(model)) changed = YES;
        }
        TBLog(@"dock", @"%@：目标 %ld 个（读到 %ld · 通道 %d），maxSuggestions %lld → %lld",
              reason, (long)want, (long)TBInteger(kRecentCount, -1), TBPreferencesChannel(),
              before, TBReadMaxSuggestionsIvar(model));

        // ② 只有真变了才重建：三次复核里另外两次什么都不做。
        if (changed) {
            TBDockReloadModel(model);
        } else if (model) {
            TBLog(@"dock", @"%@：模型已是目标值，跳过重建", reason);
        } else {
            TBLog(@"dock", @"%@：只有视图、没有模型，等 Dock 出现时套用", reason);
        }

        // ③ 视图槽位：推迟一轮，等列表自己收敛完再对齐。
        //    用 weak 持有 —— 万一 VC 在这一轮里被换掉，块里拿到 nil 就跳过，
        //    不会去写一个已经释放的对象。
        if (vc && changed) {
            __weak id weakVC = vc;
            dispatch_async(dispatch_get_main_queue(), ^{
                id strongVC = weakVC;
                if (!strongVC) return;
                @try {
                    TBDockFixVCSlots(strongVC, @"列表重建后");
                } @catch (__unused NSException *e) {}
            });
        }

        TBLogDockCounts(model, reason);
    } @catch (__unused NSException *e) {
    } @finally {
        gTBDockApplying = NO;
    }
}

// 开关变更：立刻套一次，0.5 秒、2 秒各再套一次（都是幂等的）。
// 为什么要多次：设置进程写完，到 cfprefsd / plist 真正落盘之间有一小段窗口，
// 立刻读有可能还是旧值 —— 1.2.0 里「选 3 还是 2 个」就是撞在这个窗口上。
// 多补两次的成本只是两次整数比较，换来的是「点了就一定生效」。
static void TBOnDockPrefChanged(CFNotificationCenterRef center,
                                void *observer,
                                CFStringRef name,
                                const void *object,
                                CFDictionaryRef userInfo) {
    static const double delays[] = { 0.0, 0.5, 2.0 };
    for (size_t i = 0; i < sizeof(delays) / sizeof(delays[0]); i++) {
        NSString *reason = (i == 0) ? @"开关变更"
                                    : [NSString stringWithFormat:@"开关变更（复核 %zu）", i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delays[i] * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            TBDockApplyNow(reason);
        });
    }
}

// 是否已经接管到「数量」那一个 getter：没接管到就要靠类名扫描去补。
static BOOL gTBDockGotMax = NO;

static NSInteger TBDockRecentAttach(Class cls) {
    if (!cls) return 0;
    NSInteger hooked = 0;

    if (TBHookIntegerGetterLive(cls, "maxSuggestions", NO, TBRecentCountProvider, kFloatingDock)) {
        hooked++;
        gTBDockGotMax = YES;
        TBLog(@"dock", @"  %s 提供了 maxSuggestions（数量由它决定）", class_getName(cls));
    }
    if (TBHookIntegerGetterLive(cls, "_maxSuggestions", NO, TBRecentCountProvider, kFloatingDock)) {
        hooked++;
        gTBDockGotMax = YES;
    }

    const char *clsName = class_getName(cls);

    // ① 建议模型的创建入口：把「最多给几个」直接换成目标数量。
    //    只认 iOS 16 的 8 参数版本（+self+_cmd = 10）；类上没有这个方法就跳过。
    SEL modelInitSel = sel_registerName(
        "initWithMaximumNumberOfSuggestions:iconController:recentsController:"
        "recentsDataStore:recentsDefaults:floatingDockDefaults:"
        "appSuggestionManager:applicationController:");
    if (class_getInstanceMethod(cls, modelInitSel)) {
        static BOOL installedModelInit = NO;
        if (!installedModelInit &&
            TBInstallHook(cls, sel_getName(modelInitSel), 10, (IMP)tb_suggModelInit,
                          (IMP *)&tb_orig_suggModelInit, NO)) {
            installedModelInit = YES;
            hooked++;
            TBLog(@"dock", @"  %s 的创建入口已接管（容量在 init 时注入）", clsName);
        }
    }

    // ② 建议视图控制器的创建入口：把「按几个槽位排版」换成同一个数量。
    SEL vcInitSel = sel_registerName(
        "initWithNumberOfRecents:iconController:applicationController:"
        "layoutStateTransitionCoordinator:suggestionsModel:iconViewProvider:");
    if (class_getInstanceMethod(cls, vcInitSel)) {
        static BOOL installedVCInit = NO;
        if (!installedVCInit &&
            TBInstallHook(cls, sel_getName(vcInitSel), 8, (IMP)tb_suggVCInit,
                          (IMP *)&tb_orig_suggVCInit, NO)) {
            installedVCInit = YES;
            hooked++;
            TBLog(@"dock", @"  %s 的创建入口已接管（槽位数在 init 时注入）", clsName);
        }
    }

    // ③ 观测点：Dock 出现时写一行日志。只读，不改任何东西。
    //
    // ★ 1.2.10：必须「只装一次」。
    //   这个函数只有一个原始实现指针（tb_orig_dockDidBecomeVisible）。如果
    //   对第二个类再装一次，指针会被第二步覆盖成「已经是我们自己的 IMP」，
    //   第一个类的调用就会走进自己的 hook —— 无限递归 → 栈溢出 → 安全模式。
    //   1.2.9 的无条件全类扫描正好给了它这个机会，这条守卫是那次事故的补丁。
    if (clsName && strstr(clsName, "Suggestions")) {
        static BOOL installedVisible = NO;
        if (!installedVisible &&
            TBInstallHook(cls, "dockViewDidBecomeVisible", 2, (IMP)tb_dockDidBecomeVisible,
                          (IMP *)&tb_orig_dockDidBecomeVisible, NO)) {
            installedVisible = YES;
            hooked++;
        }
    }

    hooked += TBHookRecentGetters(cls, NO);
    hooked += TBHookRecentGetters(cls, YES);

    return hooked;
}

#pragma mark - 温控抑制

// 「发热降亮度 / 温度告警」是 SpringBoard 自己按温度等级做的：
// 把桌面读到的等级压回 0，它就不会再主动压亮度、弹温度提示。
// App 读到的 NSProcessInfo.thermalState 也压回 normal，避免 App 自查后降画质。
// 注意：内核层的频率限制由 thermalmonitord 与温控 plist 决定，
// 插件不修改任何系统文件，因此不做（也不应该做）内核级“解锁”。
static NSInteger TBThermalAttach(Class cls, BOOL asClassMethod) {
    if (!cls) return 0;
    NSInteger attached = 0;

    const char *intGetters[] = {
        "thermalLevel",
        "_thermalLevel",
        "thermalPressureLevel",
        "thermalLevelRank"
    };
    // 刻意不接管 thermalLevelCelsius 这类「温度读数」：
    // 那是给诊断用的真实摄氏度，伪造成 0 反而可能被别处当成异常值。
    for (size_t i = 0; i < sizeof(intGetters) / sizeof(intGetters[0]); i++) {
        if (TBHookIntegerGetterForced(cls, intGetters[i], asClassMethod, 0, kAntiThermal)) attached++;
    }

    const char *boolGetters[] = {
        "isThermalLevelCritical",
        "isThermalWarningVisible",
        "isThermalLevelWarning"
    };
    for (size_t i = 0; i < sizeof(boolGetters) / sizeof(boolGetters[0]); i++) {
        if (TBHookBoolGetterForced(cls, boolGetters[i], asClassMethod, NO, kAntiThermal)) attached++;
    }
    return attached;
}

void TBIInstallThermalHooks(void) {
    NSInteger attached = 0;

    Class thermal = objc_getClass("SBThermalController");
    if (thermal) {
        attached += TBThermalAttach(thermal, NO);
        attached += TBThermalAttach(thermal, YES);
    }

    // 进程内的「热状态」也报正常（NSProcessInfoThermalStateNominal = 0）。
    Class processInfo = objc_getClass("NSProcessInfo");
    if (processInfo &&
        TBHookIntegerGetterForced(processInfo, "thermalState", NO, 0, kAntiThermal)) {
        attached++;
    }

    TBWriteHookStatus(@"Thermal", attached, attached);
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

    TBLog(@"sb", @"桌面进程开始安装 hook，浮动 Dock 开关=%@，最近使用=%ld 个",
          TBool(kFloatingDock) ? @"开" : @"关", (long)TBRecentCountNow());

    // ★ 1.2.6：先把「开关判定」换成带 0.6 秒快照的版本，再装 Dock 的 getter。
    //   顺序不能反 —— 装完再换，第一帧里 getter 还是会走裸 TBool()。
    TBSetPrefGateResolver(TBDockGateResolver);

    TB_TRY_HOOK(cls, "SBIconController", "isAppLibraryAllowed", 2, tb_isAppLibraryAllowed, &tb_orig_isAppLibraryAllowed, NO);
    TB_TRY_HOOK(cls, "SBIconController", "isAppLibrarySupported", 2, tb_isAppLibrarySupported, &tb_orig_isAppLibrarySupported, NO);
    TB_TRY_HOOK(cls, "SBRootFolderController", "trailingCustomViewController", 2, tb_trailingCustomViewController, &tb_orig_trailingCustomViewController, NO);
    TB_TRY_HOOK(cls, "SBRootFolderView", "trailingCustomView", 2, tb_trailingCustomView, &tb_orig_trailingCustomView, NO);

    // 资源库在「桌面设置 / 搜索页」里还有一个单独的开关（AppLibraryDisabler 也会关掉它）。
    // 这个是布尔 getter，用统一的安装器：方法不存在就跳过。
    {
        Class defaultsCls = objc_getClass("SBFloatingDockDefaults");
        if (defaultsCls) {
            total += 2;
            if (TBHookBOOLGetterEx(defaultsCls, "appLibraryEnabled", NO, kDisableAppLibrary)) attached++;
            if (TBHookBOOLGetterEx(defaultsCls, "appLibraryEnabled", YES, kDisableAppLibrary)) attached++;
        }
    }

    TB_TRY_HOOK(cls, "SBHomeGrabberView", "setAlpha:", 3, tb_homeGrabberSetAlpha, &tb_orig_homeGrabberSetAlpha, NO);
    TB_TRY_HOOK(cls, "SBHomeGrabberView", "layoutSubviews", 2, tb_homeGrabberLayout, &tb_orig_homeGrabberLayout, NO);

    TB_TRY_HOOK(cls, "SBDockView", "layoutSubviews", 2, tb_dockLayoutSubviews, &tb_orig_dockLayoutSubviews, NO);
    TB_TRY_HOOK(cls, "SBDockView", "didMoveToWindow", 2, tb_dockDidMoveToWindow, &tb_orig_dockDidMoveToWindow, NO);

    TB_TRY_HOOK(cls, "CCUILabeledRoundButton", "buttonTapped:", 3, tb_buttonTapped, &tb_orig_buttonTapped, NO);
    TB_TRY_HOOK(cls, "CCUIConnectivityButtonViewController", "buttonTapped:", 3, tb_ccButtonTapped, &tb_orig_ccButtonTapped, NO);

    // 浮动 Dock 只在开关打开时才挂载：它会改变整个桌面布局，
    // 关掉的时候一行 hook 都不存在，桌面 100% 保持原生。
    if (TBool(kFloatingDock)) {
        TB_TRY_HOOK(cls, "SBFloatingDockController", "isFloatingDockSupported", 2, tb_floatingDockSupported, &tb_orig_floatingDockSupported, YES);

        // ★ 1.2.13：这两条是「我们比对照实现 FloatingDockXVI 多出来」的 hook。
        //   以前只累加计数、不写日志，等于不知道它们到底装上没有 ——
        //   而定位错位的第一步，就是先确定自己究竟改了什么。逐条写明。
        {
            struct {
                const char *clsName;
                const char *selName;
                BOOL isClass;
                IMP repl;
                IMP *orig;
            } items[] = {
                { "SBRootFolder",               "supportsDock", NO,  (IMP)tb_rootFolderSupportsDock,         (IMP *)&tb_orig_rootFolderSupportsDock },
                { "SBRootFolderWithDock",       "supportsDock", NO,  (IMP)tb_rootFolderWithDockSupportsDock, (IMP *)&tb_orig_rootFolderWithDockSupportsDock },
                { "SBFloatingDockIconListView", "maxIcons",     YES, (IMP)tb_floatingDockMaxIcons,           (IMP *)&tb_orig_floatingDockMaxIcons },
            };
            for (size_t i = 0; i < sizeof(items) / sizeof(items[0]); i++) {
                Class c = objc_getClass(items[i].clsName);
                if (!c) {
                    TBLog(@"dock", @"  %s 不存在（跳过）", items[i].clsName);
                    continue;
                }
                total++;
                if (TBInstallHook(c, items[i].selName, 2, items[i].repl, items[i].orig, items[i].isClass)) {
                    attached++;
                    TBLog(@"dock", @"  %s %c%s 已接管", items[i].clsName,
                          items[i].isClass ? '+' : '-', items[i].selName);
                } else {
                    TBLog(@"dock", @"  %s %c%s 未接管（方法不存在或签名不符，已跳过）", items[i].clsName,
                          items[i].isClass ? '+' : '-', items[i].selName);
                }
            }
        }
        TB_TRY_HOOK(cls, "SBFloatingDockView", "maximumInterIconSpacing", 2, tb_floatingDockSpacing, &tb_orig_floatingDockSpacing, NO);

        // ★ 1.2.12：recentsEnabled 的 setter。
        //   只改 getter 会让「getter 说开、ivar 说关」长期并存；
        //   一起接管才能真正一致。装不上也不影响任何已有功能。
        {
            Class defaultsCls = objc_getClass("SBFloatingDockDefaults");
            if (defaultsCls &&
                TBInstallHook(defaultsCls, "setRecentsEnabled:", 3, (IMP)tb_setRecentsEnabled,
                              (IMP *)&tb_orig_setRecentsEnabled, NO)) {
                TBLog(@"dock", @"  SBFloatingDockDefaults 的 setRecentsEnabled: 已接管（与 getter 一致）");
            }
        }

        // ★ 1.2.11：recents 视图的槽位数。
        //   只在 -viewDidLoad 里纠正一次，不碰排版、不在布局链上加东西。
        //   类不存在或方法装不上就跳过 —— getter 与 init 注入仍然兜底。
        {
            Class suggVC = objc_getClass("SBFloatingDockSuggestionsViewController");
            if (suggVC) {
                total++;
                if (TBInstallHook(suggVC, "viewDidLoad", 2, (IMP)tb_suggVCViewDidLoad,
                                  (IMP *)&tb_orig_suggVCViewDidLoad, NO)) {
                    attached++;
                    TBLog(@"dock", @"  SBFloatingDockSuggestionsViewController 已接管：viewDidLoad 纠正槽位");
                } else {
                    TBLog(@"dock", @"  SBFloatingDockSuggestionsViewController 在，但 viewDidLoad 装不上");
                }
            } else {
                TBLog(@"dock", @"  没有 SBFloatingDockSuggestionsViewController（Dock 视图类名可能不同）");
            }
        }

        // 1.2.6：不再接管 SBFloatingDockView 的 layoutSubviews（1.2.5 的旋转补偿）。
        //
        // ★ 1.2.10：**这里只留「改动值」的 hook，绝不再往布局链上加东西。**
        //   1.2.9 曾在这里加了三条 —— SBIconListView 的 maximumIconCount、
        //   SBIconListGridLayoutConfiguration 的 numberOfPortraitColumns、
        //   SuggestionsViewController 的 viewWillLayoutSubviews —— 结果注销后
        //   直接进安全模式。
        //   原因很直接：前两个是 SpringBoard 排版的计算入口（桌面每一页、
        //   每个文件夹、Dock、Spotlight 全都经过），第三个在布局前写 ivar；
        //   三者都踩在 SpringBoard 启动与首次排版的关键路径上，任何一个签名
        //   或返回值类型对不上就是一次硬崩。这个代价换不来那点收益，已整段移除。
        //
        // 最近使用：recentsEnabled + maxSuggestions + 容量注入（只在创建时注入）。
        // 用运行时按类名扫描，而不是把某一个类名写死：iOS 16.0~16.7 里
        // 这几个类的名字有过增删（SBFloatingDockSuggestionsModel /
        // SBDockSuggestionsIconListView …），名字对不上就等于没装。
        NSInteger dockHooked = 0;
        dockHooked += TBDockRecentAttach(objc_getClass("SBFloatingDockDefaults"));
        dockHooked += TBDockRecentAttach(objc_getClass("SBFloatingDockSuggestionsModel"));
        dockHooked += TBDockRecentAttach(objc_getClass("SBFloatingDockController"));
        dockHooked += TBDockRecentAttach(objc_getClass("SBFloatingDockView"));
        dockHooked += TBDockRecentAttach(objc_getClass("SBFloatingDockIconListView"));
        if (dockHooked > 0) attached += 1;
        TBLog(@"dock", @"浮动 Dock 已开：接管 %ld 项 · 数量 getter %@",
              (long)dockHooked, gTBDockGotMax ? @"已接管" : @"未找到（靠 init 注入与 ivar 兜底）");
    }

    // 温控抑制：hook 一直装着，是否生效由开关决定（和其它功能保持一致）。
    TBIInstallThermalHooks();

    // 监听开关变更：透明 Dock / 手势横条改动后立即重画，不需要注销。
    TBStartVisualRefreshObserver();

    // 最近使用数量变更：立刻套到已经存在的建议模型上并重建列表，
    // 否则「改完设置回桌面」这一步永远不会反映到 Dock（Dock 早就在屏上了）。
    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBOnDockPrefChanged,
                                        (__bridge CFStringRef)TB_CHANGED,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}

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
        TBLog(@"safari", @"跳过回调：block 签名含非对象参数，按对象调用会崩");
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
    TBLog(@"safari", @"  接管 -[%s %s]（%u 参数 · block 回调）",
          class_getName(cls), sel_getName(sel), nargs);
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
    TBLog(@"safari", @"  接管 -[%s %s]（%u 参数 · 返回对象）",
          class_getName(cls), selName, nargs + 2);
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
    TBLog(@"safari", @"  接管 -[%s %s]（void setter · 开关打开时不生效）",
          class_getName(cls), selName);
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

// ---- 诊断：把「进程里真实存在的补全相关类与方法」写进日志 ----
// 为什么要这么做：iOS 16.6.1 上靠头文件猜出来的方法名很可能根本不存在，
// 前几版「装上了但完全没效果」就是这么来的。
// 与其继续猜，不如让设备自己把真实的方法名列出来 —— 用户复制日志发出来，
// 下次就能精确接管，不用再试错。
static NSInteger TBSafariDumpCandidates(void) {
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    if (!classes) return 0;

    NSInteger lines = 0;
    TBLog(@"safari", @"---- 补全相关类清单（每类最多 20 个相关方法）----");
    for (unsigned int i = 0; i < classCount && lines < 60; i++) {
        Class klass = classes[i];
        const char *name = klass ? class_getName(klass) : NULL;
        if (!name) continue;
        // 1.2.2 放宽：只要是「补全 / 地址栏 / 建议」相关的类全列出来。
        // 上一版只认 6 个关键字，正好把改过前缀的那几个类漏掉了。
        if (!strstr(name, "Complet") && !strstr(name, "UnifiedField") &&
            !strstr(name, "URLField") && !strstr(name, "AddressField") &&
            !strstr(name, "AutoFill") && !strstr(name, "HistoryURL") &&
            !strstr(name, "Suggest") && !strstr(name, "TopHit")) continue;

        NSMutableArray *hits = [NSMutableArray array];
        unsigned int methodCount = 0;
        Method *methods = class_copyMethodList(klass, &methodCount);
        if (methods) {
            for (unsigned int j = 0; j < methodCount && hits.count < 20; j++) {
                const char *selName = sel_getName(method_getName(methods[j]));
                if (!selName) continue;
                // UnifiedField / 地址栏类的无关方法太多，这里只留可能和补全有关的；
                // 其余类（名字里带 Complet）把方法全列出来。
                if (!strstr(name, "Complet")) {
                    if (!strstr(selName, "omplet") && !strstr(selName, "opHit") &&
                        !strstr(selName, "eflect") && !strstr(selName, "yped") &&
                        !strstr(selName, "uggest") && !strstr(selName, "nline") &&
                        !strstr(selName, "AutoFill") && !strstr(selName, "Reflect")) continue;
                }
                NSString *readable = [NSString stringWithUTF8String:selName];
                if (readable) [hits addObject:readable];   // addObject:nil 会直接崩
            }
            free(methods);
        }
        if (hits.count == 0) continue;
        TBLog(@"safari", @"类 %s（共 %u 个方法）: %@",
              name, methodCount, [hits componentsJoinedByString:@" | "]);
        lines++;
    }
    free(classes);
    TBLog(@"safari", @"---- 类清单结束（%ld 个类）----", (long)lines);
    return lines;
}

static void TBSafariLogClass(NSString *name) {
    if (name.length == 0) return;
    Class klass = objc_getClass(name.UTF8String);
    TBLog(@"safari", @"类 %@：%@", name, klass ? @"存在" : @"不存在");
}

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

    static BOOL gTBSafariDumped = NO;
    static int gTBSafariRound = 0;
    gTBSafariRound++;

    NSInteger attached = 0;

    if (gTBSafariRound == 1) {
        TBLog(@"safari", @"==== Safari 进程开始安装（%@ · iOS %@）====",
              TBProcessName(), [[UIDevice currentDevice] systemVersion]);
        TBSafariLogClass(@"URLCompletionProvider");
        TBSafariLogClass(@"CompletionList");
        TBSafariLogClass(@"UnifiedField");
        TBSafariLogClass(@"URLCompletionDatabase");
        TBSafariLogClass(@"WBSURLCompletionDatabase");
        TBSafariLogClass(@"SFAutoFillFeatureManager");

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
    TBLog(@"safari", @"① URLCompletionProvider（取数据的出口）：本轮 %ld 个 · 累计 %ld 个",
          (long)providerHooks, (long)gTBSafariLayerTotal[0]);

    // ①-b 地址栏 UI 层：不让 top hit 被「反射」成完整网址。
    NSInteger fieldHooks = TBSafariHookFieldLayer();
    attached += fieldHooks;
    TBSafariNoteLayer(1, fieldHooks);
    TBLog(@"safari", @"② UnifiedField（地址栏反射）：本轮 %ld 个 · 累计 %ld 个",
          (long)fieldHooks, (long)gTBSafariLayerTotal[1]);

    // ①-c 兼容层：别的客户端（SafariServices 等）走 proxy / snapshot 的情况。
    //     对 MobileSafari 无效，但留着不冲突、也不改坏任何东西。
    NSInteger clientHooks = TBSafariHookCompletionClasses();
    attached += clientHooks;
    TBSafariNoteLayer(2, clientHooks);
    TBLog(@"safari", @"③ 跨进程 proxy / snapshot 层：本轮 %ld 个 · 累计 %ld 个",
          (long)clientHooks, (long)gTBSafariLayerTotal[2]);

    // ①-c2 按关键字扫全进程（1.2.2）：类名只要带 CompletionProvider / URLCompletion /
    //      CompletionList / UnifiedField / URLField / AddressField 就接管。
    //      这一层才是「不管苹果怎么改前缀都能撞上」的那一层。
    NSInteger familyHooks = TBSafariHookFamilies();
    attached += familyHooks;
    TBSafariNoteLayer(3, familyHooks);
    TBLog(@"safari", @"③-b 全进程关键字扫描：本轮 %ld 个 · 累计 %ld 个",
          (long)familyHooks, (long)gTBSafariLayerTotal[3]);

    // ①-d 最底层：进程内 WBSURLCompletionDatabase（provider 下面那道保险）。
    BOOL dbHooked = TBInstallSafariCompletionHooks();
    if (dbHooked) attached += 1;
    TBLog(@"safari", @"④ URLCompletionDatabase（兜底层）：%@", dbHooked ? @"已接管" : @"未装上");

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

    // 诊断：类清单只在「已经拿到出口」或「试了三轮仍一无所获」时抓一次。
    // 抓得太早会漏掉稍后才 dlopen 的框架，抓得太晚会拖慢启动。
    if (!gTBSafariDumped && (providerHooks > 0 || gTBSafariRound >= 3)) {
        gTBSafariDumped = YES;
        TBSafariDumpCandidates();
    }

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
        if (gTBSafariRound <= 3 || coreReady) {
            TBLog(@"safari", @"第 %d 轮结束：累计接管 %ld 项，%.0f 秒后重试",
                  gTBSafariRound, (long)gTBSafariAttachedTotal, (double)delay);
        }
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
