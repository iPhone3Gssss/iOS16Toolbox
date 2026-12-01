//
//  TBDockCoordinator.m
//
//  这一层负责「什么时候挂、什么时候撤、数据什么时候刷新」，是所有 UIKit 操作
//  的唯一入口（全部强制主线程）。它自己不做布局，只把数据交给 TBFloatingDockView。
//

#import "TBDockCoordinator.h"
#import "TBDockRuntime.h"
#import "TBDockRecentStore.h"
#import "TBDockIconProvider.h"
#import "TBFloatingDockView.h"
#import "../Toolbox.h"

#import <objc/runtime.h>
#import <objc/message.h>

#pragma mark - 状态

static BOOL gTBDockStarted = NO;
static BOOL gTBDockPreflightOK = NO;
static BOOL gTBDockAttached = NO;
static BOOL gTBDockRecentsObserversInstalled = NO;
static BOOL gTBDockSampling = NO;
// 熔断只在「本进程第一次挂载」时判定：用户后来手动开关不算启动尝试。
static BOOL gTBDockGuardChecked = NO;
static BOOL gTBDockGuardAllowed = YES;
// 上一次看到的开关值：用来区分「用户主动从关切到开」和「别的开关变更顺带触发」
static BOOL gTBDockLastEnabled = NO;
static BOOL gTBDockLastEnabledKnown = NO;

static __weak UIView *gTBDockSystemDock = nil;
static TBFloatingDockView *gTBDockView = nil;

static BOOL gTBDockSavedInteractionEnabled = YES;
static CGFloat gTBDockSavedAlpha = 1.0;

static id gTBDockActiveObserver = nil;

// 观察的「应用到了前台」通知候选。
//
// ★ 说明（诚实记录）：这几个名字在 iOS 16.6.1 上是否全部存在，我无法在本地离线证实。
//   这里的处理方式是：
//     · 注册错名字**不会崩**，只是收不到事件；
//     · 三个名字都注册，事件进到同一个去重队列（同 identifier 只保留最新一条），
//       因此即使两个名字都命中也不会重复插入；
//     · 谁真的触发过会写进诊断日志（每个名字只记一次），下一轮据此裁剪成一条。
//   这一层是整个功能里唯一「依赖运行时验证」的地方，所以必须做成可观察、可收敛。
static NSArray<NSString *> *TBDockForegroundNotificationNames(void) {
    return @[
        @"SBApplicationDidBecomeActiveNotification",
        @"SBApplicationWillBecomeActiveNotification",
        @"SBApplicationDidFinishLaunchingNotification",
    ];
}

// 启动熔断记录（卸载脚本会一起删掉）
#define TB_DOCK_GUARD_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.dockguard.plist"

#pragma mark - 启动熔断

// 目的：万一挂载本身会把桌面带崩，也不能让它变成「装好就无限注销」。
//
// 规则：每次挂载前记一笔时间。如果上一次挂载距离现在不足 15 秒，
// 说明桌面很可能是「挂上就重启」——连续第 4 次仍如此就跳过本次挂载，
// 桌面可以正常起来，用户能进设置把这个开关关掉。
// 挂载后稳定存活 60 秒，就把计数清零（一次性的延时，不是周期定时器）。
static BOOL TBDockGuardAllowAttach(void) {
    @try {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:TB_DOCK_GUARD_PATH];
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        NSTimeInterval last = 0;
        NSInteger attempts = 0;
        BOOL blocked = NO;
        if ([dict isKindOfClass:[NSDictionary class]]) {
            last = [dict[@"last"] doubleValue];
            attempts = [dict[@"attempts"] integerValue];
            blocked = [dict[@"blocked"] boolValue];
            if (attempts < 0 || attempts > 64) attempts = 0;
        }

        // 已经熔断过：本次启动不再自动挂载。
        // 不清标记 —— 只有用户在设置里主动重新打开开关才算「再试一次」。
        if (blocked) {
            TBLog(@"dock", @"上次挂载疑似导致桌面重启，本次启动不自动挂载；"
                           @"要再试请在设置里把这个开关关掉再打开");
            return NO;
        }

        if (last > 0 && now - last < 15.0) attempts += 1;
        else attempts = 1;

        BOOL nowBlocked = (attempts > 3);
        [@{ @"last" : @(now), @"attempts" : @(attempts),
            @"blocked" : @(nowBlocked), @"version" : @2 }
            writeToFile:TB_DOCK_GUARD_PATH atomically:YES];

        if (nowBlocked) {
            TBLog(@"dock", @"最近 %ld 次启动都在 15 秒内挂载，疑似启动崩溃循环，"
                           @"本次不挂载悬浮 Dock（下次开机也不会自动挂载）",
                  (long)attempts);
            return NO;
        }
        return YES;
    } @catch (__unused NSException *e) {
        return YES;
    }
}

// 用户主动重试：清掉熔断标记并允许挂载（只由「在设置里重新打开开关」触发）
static void TBDockGuardUserRetry(void) {
    @try {
        [@{ @"last" : @0, @"attempts" : @1, @"blocked" : @NO, @"version" : @2 }
            writeToFile:TB_DOCK_GUARD_PATH atomically:YES];
    } @catch (__unused NSException *e) {}
    gTBDockGuardAllowed = YES;
    gTBDockGuardChecked = YES;
    TBLog(@"dock", @"用户在设置里重新打开了悬浮 Dock，清除熔断标记并重试");
}

static void TBDockGuardNoteStable(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        @try {
            if (!gTBDockAttached) return;
            [@{ @"last" : @0, @"attempts" : @0, @"blocked" : @NO, @"version" : @2 }
                writeToFile:TB_DOCK_GUARD_PATH atomically:YES];
        } @catch (__unused NSException *e) {}
    });
}

#pragma mark - 小工具

static void TBDockRunOnMain(dispatch_block_t block) {
    if (!block) return;
    if ([NSThread isMainThread]) {
        @try { block(); } @catch (__unused NSException *e) {}
    } else {
        dispatch_async(dispatch_get_main_queue(), ^{
            @try { block(); } @catch (__unused NSException *e) {}
        });
    }
}

static BOOL TBDockStringIsIdentifier(id value) {
    if (![value isKindOfClass:[NSString class]]) return NO;
    NSString *string = (NSString *)value;
    if (string.length < 3 || string.length > 200) return NO;
    if ([string rangeOfString:@"."].location == NSNotFound) return NO;
    if ([string rangeOfString:@" "].location != NSNotFound) return NO;
    return YES;
}

// 从通知对象里取 bundle identifier。全部走 KVC —— 键不存在会抛异常而不是崩，
// 而且不需要预先知道 SBApplication 的类层级。
static NSString *TBDockBundleIdentifierFromObject(id object) {
    if (!object) return nil;
    NSArray<NSString *> *keys = @[ @"bundleIdentifier",
                                   @"applicationBundleIdentifier",
                                   @"safeApplicationBundleIdentifier" ];
    for (NSString *key in keys) {
        @try {
            id value = [object valueForKey:key];
            if (TBDockStringIsIdentifier(value)) return value;
        } @catch (__unused NSException *e) {}
    }
    @try {
        id application = [object valueForKey:@"application"];
        if (application && application != object) {
            id value = [application valueForKey:@"bundleIdentifier"];
            if (TBDockStringIsIdentifier(value)) return value;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

#pragma mark - 读取固定 Dock

// 只读读取系统 Dock 里现有的图标 —— 不搬走、不改 frame、不重建。
//
// ★ 为什么不只扫 SBDockView 的子树：
//   iOS 16 里 SBDockView 有可能只是「背景板」，真正的图标列表（SBIconListView）
//   是它的兄弟视图。只扫自己的子树会得到 0 个图标 —— 那样我们的胶囊里就只剩
//   最近应用，而系统 Dock 又被藏了，等于把用户的 Dock 弄没了。
//
//   所以按「由近到远」三段搜索，前一段没结果才走下一段，每段都有深度与节点上限：
//     ① Dock 自己的子树（深度 8 / 400 节点）
//     ② Dock 的父视图（深度 6 / 800 节点）—— 覆盖「图标列表是兄弟视图」
//     ③ 整个窗口（深度 18 / 5000 节点）—— 最后兜底
//   命中条件：图标中心点必须落在这块 Dock 的纵向范围里（±6pt 容差），
//   主屏网格与其它页面的图标一律不会进来。
static NSArray<UIView *> *TBDockIconViewsInBand(UIView *anchor, CGFloat minY, CGFloat maxY) {
    NSMutableArray<UIView *> *out = [NSMutableArray array];
    Class iconViewClass = TBDockClass("SBIconView");
    if (!anchor || !iconViewClass) return out;

    NSInteger maxDepth = [anchor isKindOfClass:[UIWindow class]] ? 18 : 8;
    NSUInteger maxNodes = [anchor isKindOfClass:[UIWindow class]] ? 5000 : 800;

    NSMutableArray *queue = [NSMutableArray arrayWithObject:anchor];
    NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
    NSUInteger cursor = 0;
    NSUInteger visited = 0;

    while (cursor < queue.count && visited < maxNodes) {
        visited++;
        UIView *view = queue[cursor];
        NSInteger depth = depths[cursor].integerValue;
        cursor++;

        if ([view isKindOfClass:iconViewClass]) {
            @try {
                CGRect rect = [view convertRect:view.bounds toView:anchor];
                CGFloat centerY = CGRectGetMidY(rect);
                if (CGRectGetWidth(rect) >= 8.0 && centerY >= minY && centerY <= maxY) {
                    [out addObject:view];
                }
            } @catch (__unused NSException *e) {}
            continue;   // 图标视图内部不用再往下找
        }

        if (depth >= maxDepth) continue;
        for (UIView *child in view.subviews) {
            [queue addObject:child];
            [depths addObject:@(depth + 1)];
        }
        if (queue.count > maxNodes * 2) break;
    }

    if (out.count > 1) {
        // 按屏幕横向位置从左到右排，顺序与系统 Dock 一致
        [out sortUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
            CGFloat ax = 0, bx = 0;
            @try {
                ax = [a convertRect:a.bounds toView:anchor].origin.x;
                bx = [b convertRect:b.bounds toView:anchor].origin.x;
            } @catch (__unused NSException *e) {}
            if (ax < bx) return NSOrderedAscending;
            if (ax > bx) return NSOrderedDescending;
            return NSOrderedSame;
        }];
    }
    return out;
}

static NSArray<NSString *> *TBDockReadFixedIdentifiers(UIView *dockView) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if (!dockView) return result;
    if (!TBDockClass("SBIconView")) return result;

    // Dock 在「它所在的父视图」坐标系里的纵向范围
    CGRect dockRect = dockView.frame;
    if (dockRect.size.height < 8.0) return result;

    NSArray *anchors = @[
        dockView,
        dockView.superview ?: dockView,
        dockView.window ?: (dockView.superview ?: dockView),
    ];

    NSMutableArray<UIView *> *found = [NSMutableArray array];
    for (UIView *anchor in anchors) {
        CGRect band = dockRect;
        if (anchor != dockView.superview && anchor != dockView) {
            @try { band = [dockView.superview convertRect:dockRect toView:anchor]; }
            @catch (__unused NSException *e) { band = dockRect; }
        } else if (anchor == dockView) {
            band = dockView.bounds;
        }
        @try {
            found = [TBDockIconViewsInBand(anchor,
                                           CGRectGetMinY(band) - 6.0,
                                           CGRectGetMaxY(band) + 6.0) mutableCopy];
        } @catch (__unused NSException *e) {
            found = [NSMutableArray array];
        }
        if (found.count) break;
    }

    if (found.count == 0) return result;

    for (UIView *view in found) {
        @try {
            id icon = [view valueForKey:@"icon"];
            NSString *identifier = nil;
            for (NSString *key in @[ @"applicationBundleIdentifier", @"leafIdentifier", @"bundleIdentifier" ]) {
                @try {
                    id value = [icon valueForKey:key];
                    if (TBDockStringIsIdentifier(value)) { identifier = value; break; }
                } @catch (__unused NSException *e) {}
            }
            if (identifier.length && ![result containsObject:identifier]) {
                [result addObject:identifier];
            }
        } @catch (__unused NSException *e) {}
    }
    return result;
}

// 兜底来源：SpringBoard 的图标状态文件。
//
// 为什么需要它：上面那条路依赖 SBIconView 上能读出一个 bundle identifier。
// 如果某个系统版本把 -icon 或 -leafIdentifier 改了名，读出来就是空的 ——
// 那时功能会 fail closed（不接管），但用户只会看到「打开了没反应」。
// 这个文件是纯数据（buttonBar 就是 Dock 那一排），只是读，不会写。
static NSArray<NSString *> *TBDockReadFixedIdentifiersFromIconState(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSArray<NSString *> *paths = @[
        @"/var/mobile/Library/SpringBoard/IconState.plist",
        @"/var/mobile/Library/SpringBoard/DesiredIconState.plist",
    ];
    for (NSString *path in paths) {
        @try {
            NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
            if (![dict isKindOfClass:[NSDictionary class]]) continue;
            id bar = dict[@"buttonBar"];
            if (![bar isKindOfClass:[NSArray class]]) continue;
            for (id item in (NSArray *)bar) {
                // 只收字符串条目；文件夹是字典，跳过（当前不支持把文件夹放进悬浮 Dock）
                if (![item isKindOfClass:[NSString class]]) continue;
                if (!TBDockStringIsIdentifier(item)) continue;
                if (![out containsObject:item]) [out addObject:item];
            }
            if (out.count) break;
        } @catch (__unused NSException *e) {}
    }
    return out;
}

// 开关刚被打开时，系统 Dock 早已在窗口里（不会再收到 didMoveToWindow），
// 所以这里只在「用户拨开关」这一条路径上做一次有界查找。
static UIView *TBDockFindDockView(void) {
    Class dockClass = TBDockClass("SBDockView");
    if (!dockClass) return nil;

    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    @try {
        UIApplication *app = [UIApplication sharedApplication];
        id scenes = [app valueForKey:@"connectedScenes"];
        if ([scenes isKindOfClass:[NSSet class]]) {
            for (id scene in (NSSet *)scenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                    [windows addObject:window];
                }
            }
        }
    } @catch (__unused NSException *e) {}

    for (UIWindow *window in windows) {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:window];
        NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
        NSUInteger cursor = 0;
        NSUInteger visited = 0;
        while (cursor < queue.count && visited < 3000) {
            visited++;
            UIView *view = queue[cursor];
            NSInteger depth = depths[cursor].integerValue;
            cursor++;
            if ([view isKindOfClass:dockClass]) return view;
            if (depth >= 12) continue;
            for (UIView *child in view.subviews) {
                [queue addObject:child];
                [depths addObject:@(depth + 1)];
            }
            if (queue.count > 4000) break;
        }
    }
    return nil;
}

#pragma mark - 诊断采样（只读）

static void TBDockSampleGeometry(NSString *tag) {
    if (!TBLoggingEnabled()) return;
    @try {
        TBFloatingDockView *view = gTBDockView;
        if (!view) return;
        NSDictionary *snapshot = [view geometrySnapshot];
        TBLog(@"dock", @"几何[%@] 固定=%@ 最近=%@ pill=%@ 图标=%@ 安全区=%@ 滚动=%@ 父宽=%@ 系统Dock=%d",
              tag ?: @"",
              snapshot[@"fixed"], snapshot[@"recent"], snapshot[@"pill"], snapshot[@"icons"],
              snapshot[@"safe"], snapshot[@"scroll"], snapshot[@"superW"],
              gTBDockAttached ? 1 : 0);
    } @catch (__unused NSException *e) {}
}

// 转场后的分阶段只读采样：0/16/32/64/128/250/400ms。
// 只读几何、只写日志，不改任何视图状态。整条链最多 7 次，且 2 秒内不重复排。
static void TBDockScheduleStagedSample(void) {
    if (!TBLoggingEnabled()) return;
    if (gTBDockSampling) return;
    if (!gTBDockAttached) return;

    gTBDockSampling = YES;
    const int64_t delays[] = { 0, 16, 32, 64, 128, 250, 400 };
    for (size_t i = 0; i < sizeof(delays) / sizeof(delays[0]); i++) {
        int64_t ms = delays[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            TBDockSampleGeometry([NSString stringWithFormat:@"+%lldms", (long long)ms]);
            if (ms == 400) gTBDockSampling = NO;
        });
    }
}

#pragma mark - 挂载 / 卸载

// reloadFixed：是否重新扫描固定 Dock。
//   · 挂载 / 用户拨开关 / 点击图标后 → YES（用户可能刚增删了 Dock 图标）
//   · 每次回到桌面（应用激活通知）→ NO，只刷新最近使用，避免频繁全窗口遍历
static void TBDockApplyContent(BOOL reloadFixed) {
    TBFloatingDockView *view = gTBDockView;
    if (!view) return;
    @try {
        NSArray<NSString *> *fixed = reloadFixed ? TBDockReadFixedIdentifiers(gTBDockSystemDock)
                                                 : (view.fixedIdentifiers ?: @[]);
        if (fixed.count == 0) {
            // 两条来源依次兜底：先按 Dock 区域在窗口里找图标视图，再读图标状态文件。
            fixed = TBDockReadFixedIdentifiers(gTBDockSystemDock);
            if (fixed.count == 0) fixed = TBDockReadFixedIdentifiersFromIconState();
            if (fixed.count) TBLog(@"dock", @"固定 Dock 来源：图标状态文件（视图读取为空）");
        }
        NSSet *fixedSet = [NSSet setWithArray:fixed];
        NSArray<NSString *> *recent = [[TBDockRecentStore sharedStore] recentIdentifiersExcluding:fixedSet];

        view.fixedIdentifiers = fixed;
        view.recentIdentifiers = recent;
        [view reloadContent];
    } @catch (__unused NSException *e) {}
}

static void TBDockDetach(void) {
    @try {
        UIView *dock = gTBDockSystemDock;
        if (dock) {
            dock.alpha = gTBDockSavedAlpha;
            dock.userInteractionEnabled = gTBDockSavedInteractionEnabled;
        }
        TBFloatingDockView *view = gTBDockView;
        if (view) [view removeFromSuperview];
        gTBDockView = nil;
        gTBDockSystemDock = nil;
        gTBDockAttached = NO;
        TBLog(@"dock", @"悬浮 Dock 已撤除，系统 Dock 已还原");
    } @catch (__unused NSException *e) {}
}

static void TBDockAttach(UIView *dockView) {
    if (!dockView || !dockView.superview) return;

    if (gTBDockView && gTBDockView.superview == dockView.superview) {
        gTBDockSystemDock = dockView;
        gTBDockAttached = YES;
        TBDockApplyContent(YES);
        return;
    }
    if (gTBDockAttached) TBDockDetach();

    // 熔断：连续多次「开机就挂」时放弃这一次，保证桌面永远能起来。
    // 只在本次进程的第一次挂载时判定一次 —— 用户之后手动开关不算「启动尝试」。
    if (!gTBDockGuardChecked) {
        gTBDockGuardChecked = YES;
        gTBDockGuardAllowed = TBDockGuardAllowAttach();
    }
    if (!gTBDockGuardAllowed) return;

    @try {
        TBFloatingDockView *view = [[TBFloatingDockView alloc] initWithFrame:dockView.frame];
        // 家目录在主屏是竖屏锁定的，Dock 只会在容器尺寸变化时移动；
        // 用 autoresizing 跟随父视图，而不是自己算一套位置。
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                UIViewAutoresizingFlexibleHeight |
                                UIViewAutoresizingFlexibleTopMargin;

        __weak typeof(view) weakView = view;
        view.tapHandler = ^(NSString *identifier) {
            @try {
                BOOL ok = [[TBDockIconProvider sharedProvider] launchBundleIdentifier:identifier];
                if (ok) [[TBDockRecentStore sharedStore] recordForegroundApp:identifier];
                TBLog(@"dock", @"点击 %@ → 启动%@", identifier, ok ? @"成功" : @"失败");
                TBFloatingDockView *strongView = weakView;
                if (strongView) {
                    strongView.recentIdentifiers = [[TBDockRecentStore sharedStore]
                        recentIdentifiersExcluding:[NSSet setWithArray:strongView.fixedIdentifiers ?: @[]]];
                    [strongView reloadContent];
                }
            } @catch (__unused NSException *e) {}
        };

        gTBDockSystemDock = dockView;
        gTBDockSavedAlpha = dockView.alpha;
        gTBDockSavedInteractionEnabled = dockView.userInteractionEnabled;

        // 先把引用就位，再灌数据 —— 否则 TBDockApplyContent 会因为拿不到 view 直接返回。
        gTBDockView = view;
        gTBDockAttached = YES;
        TBDockApplyContent(YES);       // 数据先准备好，挂上去就不是空白

        // ★ 最关键的 fail-closed：一个固定图标都没读到就绝不接管。
        //   否则我们的胶囊里只剩最近应用，而系统 Dock 已经被藏起来 ——
        //   用户会以为「Dock 被这个插件弄没了」。
        if (view.fixedIdentifiers.count == 0) {
            TBLog(@"dock", @"没读到固定 Dock 图标，本次不接管（系统 Dock 保持原样）。"
                           @"这条日志出现就说明图标读取路径需要调整");
            gTBDockView = nil;
            gTBDockAttached = NO;
            gTBDockSystemDock = nil;
            return;
        }

        [dockView.superview insertSubview:view aboveSubview:dockView];

        // 系统 Dock 只做视觉隐藏：alpha 归零 + 关闭交互。
        // 不移动、不改变层级、不改 frame —— 撤除时原样恢复。
        dockView.alpha = 0.0;
        dockView.userInteractionEnabled = NO;

        TBFloatingDockView *strongView = view;
        NSDictionary *snapshot = [strongView geometrySnapshot];
        TBLog(@"dock", @"悬浮 Dock 已挂载：固定=%@ 最近=%@ pill=%@ 图标=%@ · %@",
              snapshot[@"fixed"], snapshot[@"recent"], snapshot[@"pill"], snapshot[@"icons"],
              [[TBDockIconProvider sharedProvider] capabilitySummary]);
        TBDockScheduleStagedSample();
        TBDockGuardNoteStable();
    } @catch (__unused NSException *e) {
        TBDockDetach();
    }
}

#pragma mark - 通知

static void TBDockForegroundNotification(NSNotification *note) {
    @try {
        if (!TBDockFeatureEnabled()) return;
        NSString *identifier = TBDockBundleIdentifierFromObject(note.object);
        if (!identifier.length) return;

        // 哪个通知名字真的在用：每个名字只记一次，下一轮据此裁剪。
        TBLogThrottled(@"dock", note.name, 3600.0, @"最近使用数据源命中：%@ → %@", note.name, identifier);

        [[TBDockRecentStore sharedStore] recordForegroundApp:identifier];
        TBDockRunOnMain(^{
            if (gTBDockAttached) TBDockApplyContent(NO);
        });
    } @catch (__unused NSException *e) {}
}

static void TBDockActiveNotification(NSNotification *note) {
    TBDockRunOnMain(^{
        if (!gTBDockAttached) return;
        TBDockApplyContent(NO);
        TBDockScheduleStagedSample();
    });
}

static void TBDockInstallRecentsObservers(void) {
    if (gTBDockRecentsObserversInstalled) return;
    gTBDockRecentsObserversInstalled = YES;

    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    for (NSString *name in TBDockForegroundNotificationNames()) {
        @try {
            [center addObserverForName:name object:nil queue:[NSOperationQueue mainQueue]
                            usingBlock:^(NSNotification *note) {
                                TBDockForegroundNotification(note);
                            }];
        } @catch (__unused NSException *e) {}
    }
    TBLog(@"dock", @"已注册 %lu 个前台事件候选（含去重）",
          (unsigned long)TBDockForegroundNotificationNames().count);
}

static void TBDockInstallActiveObserver(void) {
    if (gTBDockActiveObserver) return;
    @try {
        gTBDockActiveObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:UIApplicationDidBecomeActiveNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(NSNotification *note) {
                        TBDockActiveNotification(note);
                    }];
    } @catch (__unused NSException *e) {}
}

static void TBDockDarwinCallback(CFNotificationCenterRef center, void *observer,
                                 CFStringRef name, const void *object,
                                 CFDictionaryRef userInfo) {
    TBPreferencesInvalidate();
    TBDockRunOnMain(^{
        TBFloatingDockPreferencesChanged();
    });
}

#pragma mark - 对外入口

void TBFloatingDockStart(void) {
    if (gTBDockStarted) return;
    gTBDockStarted = YES;

    if (!TBDockProcessIsSpringBoard()) return;

    if (!TBDockSystemSupported()) {
        TBLog(@"dock", @"系统版本不是 iOS 16.x，悬浮 Dock 不启用");
        return;
    }

    gTBDockPreflightOK = TBDockPreflight();
    if (!gTBDockPreflightOK) return;

    // 开关变更：Darwin 通知（与工程其它功能同一条通道）
    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBDockDarwinCallback,
                                        (__bridge CFStringRef)TB_CHANGED,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}

    TBDockInstallActiveObserver();
    TBDockInstallRecentsObservers();

    // 启动时先清一次已卸载应用；这是一次 LaunchServices 查询，不扫目录。
    @try {
        [[TBDockRecentStore sharedStore] removeUninstalledApplications];
    } @catch (__unused NSException *e) {}

    gTBDockLastEnabled = TBDockFeatureEnabled();
    gTBDockLastEnabledKnown = YES;

    if (gTBDockLastEnabled) {
        TBDockRunOnMain(^{
            UIView *dock = TBDockFindDockView();
            if (dock) {
                TBDockAttach(dock);
            } else {
                // 桌面还没建好：等系统 Dock 自己挂到窗口时再挂（见 didMoveToWindow）。
                TBLog(@"dock", @"开关已开，但此刻还没找到系统 Dock，等它挂到窗口");
            }
        });
    } else {
        TBLog(@"dock", @"悬浮 Dock 开关为关，保持系统原生 Dock");
    }
}

void TBFloatingDockDockViewAttached(UIView *dockView) {
    if (!gTBDockStarted || !gTBDockPreflightOK) return;
    if (!dockView) return;

    TBDockRunOnMain(^{
        if (!TBDockFeatureEnabled()) return;
        TBDockAttach(dockView);
    });
}

void TBFloatingDockPreferencesChanged(void) {
    if (!gTBDockStarted || !gTBDockPreflightOK) return;

    TBDockRunOnMain(^{
        BOOL enabled = TBDockFeatureEnabled();

        // 先更新「上一次看到的开关值」，再分派 —— 否则关掉再打开时判断不到 justEnabled，
        // 熔断就永远清不掉了。
        BOOL justEnabled = enabled && (!gTBDockLastEnabledKnown || !gTBDockLastEnabled);
        gTBDockLastEnabled = enabled;
        gTBDockLastEnabledKnown = YES;

        if (!enabled) {
            if (gTBDockAttached) TBDockDetach();
            return;
        }

        if (gTBDockAttached) {
            // 数量设置可能变了：只更新自有数组，不碰任何系统容量。
            TBDockApplyContent(YES);
            [gTBDockView setNeedsLayout];
            TBDockSampleGeometry(@"prefs");
            return;
        }

        // 只有「开关从关切到开」才算用户主动重试；其它开关变更顺带触发的这次调用
        // 不允许清熔断标记（否则别的开关一动就绕过了熔断）。
        if (!gTBDockGuardAllowed && justEnabled) TBDockGuardUserRetry();

        UIView *dock = TBDockFindDockView();
        if (dock) {
            TBDockAttach(dock);
        } else {
            TBLog(@"dock", @"开关已开，但还没找到系统 Dock");
        }
    });
}
