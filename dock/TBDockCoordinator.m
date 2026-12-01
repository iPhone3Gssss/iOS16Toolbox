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
#import <math.h>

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
// 1.9.0 曾把全屏 SBDockView.frame 当成 Dock frame。升级后不能直接继承旧的“已开启”状态。
// 新版本需经过用户一次明确 off→on 且几何校验成功，才写入本版本批准标记。
static BOOL gTBDockSessionArmed = NO;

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
#define TB_DOCK_APPROVAL_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.dockapproval.plist"
#define TB_DOCK_APPROVAL_VERSION @"1.9.1-p0-geometry-hit-test"
#define TB_DOCK_OVERLAY_HEIGHT 88.0
#define TB_DOCK_BOTTOM_MARGIN 8.0
#define TB_DOCK_MAX_OVERLAY_HEIGHT 120.0

#pragma mark - 本版本人工批准

static BOOL TBDockHasCurrentApproval(void) {
    @try {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:TB_DOCK_APPROVAL_PATH];
        return [dict isKindOfClass:[NSDictionary class]] &&
               [dict[@"approved"] boolValue] &&
               [dict[@"version"] isEqualToString:TB_DOCK_APPROVAL_VERSION];
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static void TBDockStoreCurrentApproval(void) {
    @try {
        NSDictionary *dict = @{ @"approved" : @YES,
                                @"version" : TB_DOCK_APPROVAL_VERSION,
                                @"time" : @([[NSDate date] timeIntervalSince1970]) };
        [dict writeToFile:TB_DOCK_APPROVAL_PATH atomically:YES];
    } @catch (__unused NSException *e) {}
}

static void TBDockTripSafetyLatch(NSString *reason) {
    gTBDockSessionArmed = NO;
    @try {
        // 用明确的 approved=NO 覆盖旧批准标记，并保留该拒绝状态。
        // 用户之后手动关闭→打开且挂载通过时，TBDockStoreCurrentApproval 再写回 YES。
        NSDictionary *denied = @{ @"approved" : @NO,
                                  @"version" : TB_DOCK_APPROVAL_VERSION,
                                  @"time" : @([[NSDate date] timeIntervalSince1970]) };
        BOOL persisted = [denied writeToFile:TB_DOCK_APPROVAL_PATH atomically:YES];
        if (!persisted) {
            // 如果不能写入拒绝状态，至少尝试删除旧的 YES 批准标记。
            [[NSFileManager defaultManager] removeItemAtPath:TB_DOCK_APPROVAL_PATH error:nil];
        }
    } @catch (__unused NSException *e) {}
    TBLog(@"dock", @"安全锁已触发：%@；原生 Dock 保持可用。再次启用需手动关闭后重新打开",
          reason ?: @"未说明原因");
}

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
        NSDictionary *nextGuard = @{ @"last" : @(now), @"attempts" : @(attempts),
                                      @"blocked" : @(nowBlocked), @"version" : @2 };
        BOOL persisted = [nextGuard writeToFile:TB_DOCK_GUARD_PATH atomically:YES];
        if (!persisted) {
            // 熔断状态无法落盘时不允许挂载：否则每次 SpringBoard 重启都会重置计数，
            // 失去防注销循环的保护。
            TBLog(@"dock", @"启动熔断状态写入失败，本次拒绝挂载以避免重启循环");
            return NO;
        }

        if (nowBlocked) {
            TBLog(@"dock", @"最近 %ld 次启动都在 15 秒内挂载，疑似启动崩溃循环，"
                           @"本次不挂载悬浮 Dock（下次开机也不会自动挂载）",
                  (long)attempts);
            return NO;
        }
        return YES;
    } @catch (__unused NSException *e) {
        // 无法读取/更新熔断状态时采用 fail-closed，保留原生 Dock。
        return NO;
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

#pragma mark - 安全宿主几何

static BOOL TBDockRectHasFiniteValues(CGRect rect) {
    return isfinite((double)rect.origin.x) && isfinite((double)rect.origin.y) &&
           isfinite((double)rect.size.width) && isfinite((double)rect.size.height) &&
           rect.size.width > 0.0 && rect.size.height > 0.0;
}

// 目标不是把系统 SBDockView 复制过来，而是只建立一个窄的底部 overlay。
// 所有坐标先在 UIWindow 坐标系中确定，再转换到 SBDockView.superview。
static BOOL TBDockCalculateOverlayFrame(UIView *dockView, CGRect *outFrame, CGRect *outWindowFrame) {
    if (!dockView || !dockView.superview || !dockView.window) return NO;
    UIView *parent = dockView.superview;
    UIWindow *window = dockView.window;
    if (parent.window != window || window.hidden || window.alpha < 0.01) return NO;

    UIEdgeInsets safe = window.safeAreaInsets;
    // ★ 下界必须是 20 而不是 0：safeAreaInsets 在窗口刚建好时可能还是 0，
    //   那时算出来的 overlay 会贴到屏幕底 8pt，胶囊（高 74）压进 Home Indicator
    //   手势区（iPhone 13 Pro 为最下面 34pt），落在那一带的 Y 轴上滑会被胶囊吞掉。
    //   取到 0/过小就当作「几何还没就绪」，直接拒绝（fail-closed，原生 Dock 不动）。
    //   横屏 iPhone 的 safe.bottom 是 21，所以下界取 20 不会误伤横屏。
    if (!isfinite((double)safe.bottom) || safe.bottom < 20.0 || safe.bottom > 200.0) return NO;

    CGRect safeWindow = UIEdgeInsetsInsetRect(window.bounds, safe);
    if (!TBDockRectHasFiniteValues(safeWindow) || CGRectGetWidth(safeWindow) < 240.0 ||
        CGRectGetHeight(safeWindow) < 300.0) return NO;

    CGRect safeParent = CGRectZero;
    @try { safeParent = [window convertRect:safeWindow toView:parent]; }
    @catch (__unused NSException *e) { return NO; }
    if (!TBDockRectHasFiniteValues(safeParent)) return NO;

    CGFloat overlayHeight = TB_DOCK_OVERLAY_HEIGHT;
    if (overlayHeight < 74.0 || overlayHeight > TB_DOCK_MAX_OVERLAY_HEIGHT) return NO;

    CGRect frame = CGRectMake(CGRectGetMinX(safeParent),
                              CGRectGetMaxY(safeParent) - TB_DOCK_BOTTOM_MARGIN - overlayHeight,
                              CGRectGetWidth(safeParent),
                              overlayHeight);
    if (!TBDockRectHasFiniteValues(frame)) return NO;

    // overlay 必须完整位于宿主 bounds 内；不允许用超出 bounds 的全屏覆盖层“兜底”。
    CGRect parentBoundsWithTolerance = CGRectInset(parent.bounds, -1.0, -1.0);
    if (!CGRectContainsRect(parentBoundsWithTolerance, frame)) return NO;

    CGRect windowFrame = CGRectZero;
    @try { windowFrame = [parent convertRect:frame toView:window]; }
    @catch (__unused NSException *e) { return NO; }
    if (!TBDockRectHasFiniteValues(windowFrame)) return NO;

    // 防止宿主带 transform 或坐标层级不匹配导致换算后落到屏幕中部。
    CGFloat expectedBottom = CGRectGetMaxY(safeWindow) - TB_DOCK_BOTTOM_MARGIN;
    if (fabs(CGRectGetMaxY(windowFrame) - expectedBottom) > 2.0) return NO;
    if (fabs(CGRectGetWidth(windowFrame) - CGRectGetWidth(safeWindow)) > 2.0) return NO;
    if (CGRectGetHeight(windowFrame) > TB_DOCK_MAX_OVERLAY_HEIGHT) return NO;
    if (CGRectGetMinY(windowFrame) < CGRectGetMinY(safeWindow) +
        CGRectGetHeight(safeWindow) * 0.55) return NO;

    if (outFrame) *outFrame = frame;
    if (outWindowFrame) *outWindowFrame = windowFrame;
    return YES;
}

static BOOL TBDockPositionOverlay(UIView *dockView) {
    TBFloatingDockView *view = gTBDockView;
    if (!view || !dockView || view.superview != dockView.superview) return NO;

    CGRect frame = CGRectZero;
    CGRect windowFrame = CGRectZero;
    if (!TBDockCalculateOverlayFrame(dockView, &frame, &windowFrame)) {
        TBLog(@"dock", @"几何拒绝：宿主/窗口坐标校验失败，保留原生 Dock");
        return NO;
    }

    view.frame = frame;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    [view setNeedsLayout];
    [view layoutIfNeeded];

    if (!view.window || ![view validateInteractiveGeometry]) {
        TBLog(@"dock", @"几何拒绝：overlay 未进入窗口或按钮 hitTest 校验失败");
        return NO;
    }

    CGRect actualWindowFrame = [view convertRect:view.bounds toView:view.window];
    if (!TBDockRectHasFiniteValues(actualWindowFrame) ||
        fabs(CGRectGetMinY(actualWindowFrame) - CGRectGetMinY(windowFrame)) > 2.0 ||
        fabs(CGRectGetMaxY(actualWindowFrame) - CGRectGetMaxY(windowFrame)) > 2.0) {
        TBLog(@"dock", @"几何拒绝：overlay 实际 window frame 与目标不一致");
        return NO;
    }
    return YES;
}

// 位置复核失败的三种情况必须区别对待，否则会变成「一次转场抖动就永久失效」：
//   ① 宿主父视图变了（转场/重建中很常见）→ 撤除后延迟重挂一次，**不解除授权**；
//   ② 宿主已经不在窗口上 → 只撤除（原生 Dock 随宿主一起消失），**不解除授权**；
//   ③ 几何 / hitTest 明确不通过 → 撤除 + 解除授权（需用户手动关开才再试）。
//   1.9.1 原稿把三种都当成 ③，而它挂在 UIApplicationDidBecomeActive 上 ——
//   SpringBoard 每次回桌面都会触发，等于「迟早自己把自己锁死」。
#define TB_DOCK_REWRAP_INTERVAL 2.0
#define TB_DOCK_REWRAP_MAX      3

static void TBDockDetach(void);
static void TBDockAttach(UIView *dockView);

static NSInteger gTBDockRewrapCount = 0;
static NSTimeInterval gTBDockRewrapLastTime = 0;

static void TBDockReattachAfterRewrap(UIView *dockView) {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (now - gTBDockRewrapLastTime < TB_DOCK_REWRAP_INTERVAL) gTBDockRewrapCount += 1;
    else gTBDockRewrapCount = 1;
    gTBDockRewrapLastTime = now;

    if (gTBDockRewrapCount > TB_DOCK_REWRAP_MAX) {
        TBLog(@"dock", @"宿主在 2 秒内反复变形 %ld 次，本次放弃重挂，保留原生 Dock",
              (long)gTBDockRewrapCount);
        return;
    }

    __weak UIView *weakDock = dockView;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *dock = weakDock;
        if (!dock || !dock.superview || !dock.window) return;
        if (!TBDockFeatureEnabled() || !gTBDockSessionArmed) return;
        TBDockAttach(dock);
    });
}

static void TBDockValidateOrRecover(NSString *reason) {
    TBFloatingDockView *view = gTBDockView;
    UIView *dock = gTBDockSystemDock;
    if (!view) return;
    if (!dock) { TBDockDetach(); return; }

    if (view.superview != dock.superview) {
        TBLog(@"dock", @"位置复核：宿主父视图已变化（%@），撤除后重挂一次，不解除授权",
              reason ?: @"未说明");
        TBDockDetach();
        TBDockReattachAfterRewrap(dock);
        return;
    }

    if (TBDockPositionOverlay(dock)) {
        gTBDockRewrapCount = 0;          // 稳定了，重挂计数清零
        return;
    }

    if (!dock.window || !dock.superview) {
        TBLog(@"dock", @"位置复核：宿主已离开窗口，只撤除（不解除授权）");
        TBDockDetach();
        return;
    }

    TBDockDetach();
    TBDockTripSafetyLatch(reason ?: @"位置复核失败");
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

// 只相信「Dock 底部的一条」，不相信 dockView.frame 的高度。
//
// ★ 为什么必须这样：1.9.0「悬浮 Dock 挂到屏幕中部」的根因就是
//   SBDockView.frame 可能对应全屏/大区域。1.9.1 只改了 overlay 的坐标计算，
//   这里如果仍旧拿整个 frame 当纵向 band，第二段（退到父视图）就会把整页
//   主屏图标都满足「中心落在 band 内」，被当成固定 Dock 应用读进来 ——
//   胶囊里塞进二十多个图标、挤进横向滚动，最近使用区被推出视口。
//   真机上 1.9.0 只读到 4 个，是因为第一段（Dock 子树）先命中，属于碰巧。
#define TB_DOCK_BAND_MAX_HEIGHT 140.0
#define TB_DOCK_BAND_MAX_ICONS  16

static NSArray<NSString *> *TBDockReadFixedIdentifiers(UIView *dockView) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    if (!dockView) return result;
    if (!TBDockClass("SBIconView")) return result;

    NSArray *anchors = @[
        dockView,
        dockView.superview ?: dockView,
        dockView.window ?: (dockView.superview ?: dockView),
    ];

    NSMutableArray<UIView *> *found = [NSMutableArray array];
    for (UIView *anchor in anchors) {
        // 直接把 dockView 的 bounds 转到当前 anchor，再只截取底部一条。
        // 这样 anchor 是 dockView / superview / window 时都不用分别写坐标分支。
        CGRect dockInAnchor = CGRectZero;
        @try { dockInAnchor = [dockView convertRect:dockView.bounds toView:anchor]; }
        @catch (__unused NSException *e) { continue; }
        if (dockInAnchor.size.height < 8.0 || dockInAnchor.size.width < 8.0) continue;

        if (dockInAnchor.size.height > TB_DOCK_BAND_MAX_HEIGHT) {
            dockInAnchor = CGRectMake(CGRectGetMinX(dockInAnchor),
                                      CGRectGetMaxY(dockInAnchor) - TB_DOCK_BAND_MAX_HEIGHT,
                                      CGRectGetWidth(dockInAnchor),
                                      TB_DOCK_BAND_MAX_HEIGHT);
        }

        @try {
            found = [TBDockIconViewsInBand(anchor,
                                           CGRectGetMinY(dockInAnchor) - 6.0,
                                           CGRectGetMaxY(dockInAnchor) + 6.0) mutableCopy];
        } @catch (__unused NSException *e) {
            found = [NSMutableArray array];
        }
        if (found.count) break;
    }

    if (found.count == 0) return result;
    if (found.count > TB_DOCK_BAND_MAX_ICONS) {
        TBLog(@"dock", @"固定图标读取异常：一次读到 %lu 个（上限 %d），整批丢弃、本次不接管",
              (unsigned long)found.count, TB_DOCK_BAND_MAX_ICONS);
        return result;
    }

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

    UIApplication *app = nil;
    @try { app = [UIApplication sharedApplication]; } @catch (__unused NSException *e) {}
    if (!app) return nil;

    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    NSHashTable<UIWindow *> *seenWindows = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    @try {
        // 优先取 scene windows；SpringBoard 的部分窗口生命周期并不一定经由
        // UIApplication.connectedScenes 暴露，所以同时保留 iOS 16 的 windows 兜底。
        id scenes = nil;
        @try { scenes = [app valueForKey:@"connectedScenes"]; } @catch (__unused NSException *e) {}
        if ([scenes isKindOfClass:[NSSet class]]) {
            for (id scene in (NSSet *)scenes) {
                if (![scene isKindOfClass:[UIWindowScene class]]) continue;
                for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                    if (![window isKindOfClass:[UIWindow class]] || window.hidden || window.alpha < 0.01 ||
                        [seenWindows containsObject:window]) continue;
                    [seenWindows addObject:window];
                    [windows addObject:window];
                }
            }
        }
        @try {
            // ★ 不能写 app.windows：iOS 15 起该属性被标记弃用，而本工程把弃用声明
            //   当错误（-Werror,-Wdeprecated-declarations），写了就编译不过。
            //   这里按「私有/弃用接口探测」处理：运行时取值，取不到就是 nil（下面已判空）。
            NSArray<UIWindow *> *legacyWindows = ((id (*)(id, SEL))objc_msgSend)(
                app, sel_registerName("windows"));
            if ([legacyWindows isKindOfClass:[NSArray class]]) {
                for (UIWindow *window in legacyWindows) {
                    if (![window isKindOfClass:[UIWindow class]] || window.hidden || window.alpha < 0.01 ||
                        [seenWindows containsObject:window]) continue;
                    [seenWindows addObject:window];
                    [windows addObject:window];
                }
            }
        } @catch (__unused NSException *e) {}
    } @catch (__unused NSException *e) {}

    // 候选分三档：0 = key window，1 = 前台活跃 scene，2 = 其它可见窗口。
    //
    // ★ 为什么不再要求「全屏唯一」：
    //   1.9.1 原稿写成「可见 SBDockView 不唯一就 return nil」。但 SpringBoard 里
    //   同时存在多个 SBDockView 是常态（主屏、应用切换器、多 scene 各一个），
    //   那样首次「关→开」永远拿不到批准标记，之后开机也不挂载 ——
    //   用户看到的现象是「开关打开了、桌面什么都没变」。
    //   现在的做法：先按优先级挑，再逐个过一遍底部几何校验（TBDockCalculateOverlayFrame），
    //   第一个通过的才用。都不过才返回 nil（也不解除授权，只是这一次不挂）。
    NSMutableArray<UIView *> *tier0 = [NSMutableArray array];
    NSMutableArray<UIView *> *tier1 = [NSMutableArray array];
    NSMutableArray<UIView *> *tier2 = [NSMutableArray array];

    for (UIWindow *window in windows) {
        NSMutableArray *queue = [NSMutableArray arrayWithObject:window];
        NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
        NSUInteger cursor = 0;
        NSUInteger visited = 0;
        UIView *candidate = nil;
        while (cursor < queue.count && visited < 3000) {
            visited++;
            UIView *view = queue[cursor];
            NSInteger depth = depths[cursor].integerValue;
            cursor++;
            if ([view isKindOfClass:dockClass]) {
                if (view.window == window && view.superview && !view.hidden && view.alpha > 0.01) {
                    candidate = view;
                    break;
                }
                continue;
            }
            if (depth >= 12) continue;
            for (UIView *child in view.subviews) {
                [queue addObject:child];
                [depths addObject:@(depth + 1)];
            }
            if (queue.count > 4000) break;
        }
        if (!candidate) continue;

        BOOL isKey = NO;
        BOOL isActiveScene = NO;
        @try { isKey = [window isKeyWindow]; } @catch (__unused NSException *e) {}
        @try {
            UIWindowScene *scene = window.windowScene;
            isActiveScene = (scene && scene.activationState == UISceneActivationStateForegroundActive);
        } @catch (__unused NSException *e) {}

        if (isKey) [tier0 addObject:candidate];
        else if (isActiveScene) [tier1 addObject:candidate];
        else [tier2 addObject:candidate];
    }

    for (NSArray<UIView *> *tier in @[ tier0, tier1, tier2 ]) {
        for (UIView *candidate in tier) {
            if (TBDockCalculateOverlayFrame(candidate, NULL, NULL)) return candidate;
        }
    }

    NSUInteger total = tier0.count + tier1.count + tier2.count;
    if (total > 0) {
        TBLog(@"dock", @"宿主拒绝：找到 %lu 个可见 SBDockView，但都过不了底部几何校验；"
                       @"本次不接管（原生 Dock 保持原样）",
              (unsigned long)total);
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
        UIView *nativeDock = gTBDockSystemDock;
        NSString *nativeFrame = nativeDock ? NSStringFromCGRect(nativeDock.frame) : @"nil";
        NSString *nativeBounds = nativeDock ? NSStringFromCGRect(nativeDock.bounds) : @"nil";
        TBLog(@"dock", @"几何[%@] 固定=%@ 最近=%@ root=%@ bounds=%@ win=%@ parent=%@ pill=%@ 图标=%@ 安全区=%@ 滚动=%@ 原生DockFrame=%@ 原生DockBounds=%@ overlayAttached=%d nativeAlpha=%.2f nativeInteraction=%d",
              tag ?: @"", snapshot[@"fixed"], snapshot[@"recent"],
              snapshot[@"rootFrame"], snapshot[@"rootBounds"], snapshot[@"windowFrame"],
              snapshot[@"parentBounds"], snapshot[@"pill"], snapshot[@"icons"],
              snapshot[@"safe"], snapshot[@"scroll"], nativeFrame, nativeBounds,
              gTBDockAttached ? 1 : 0, nativeDock ? nativeDock.alpha : -1.0,
              nativeDock ? (nativeDock.userInteractionEnabled ? 1 : 0) : -1);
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
    // 幂等恢复：即使 overlay 已丢失 superview，也尽力恢复原生 Dock。
    UIView *dock = gTBDockSystemDock;
    @try {
        if (dock) {
            dock.alpha = gTBDockSavedAlpha;
            dock.userInteractionEnabled = gTBDockSavedInteractionEnabled;
        }
    } @catch (__unused NSException *e) {}

    @try { [gTBDockView removeFromSuperview]; } @catch (__unused NSException *e) {}
    gTBDockView = nil;
    gTBDockSystemDock = nil;
    gTBDockAttached = NO;
    TBLog(@"dock", @"悬浮 Dock 已撤除，系统 Dock 交互与透明度已恢复");
}

static void TBDockAttach(UIView *dockView) {
    if (!gTBDockSessionArmed) return;
    if (!dockView || !dockView.superview || !dockView.window) return;

    if (gTBDockAttached && gTBDockSystemDock == dockView &&
        gTBDockView && gTBDockView.superview == dockView.superview) {
        TBDockApplyContent(YES);
        if (!TBDockPositionOverlay(dockView)) {
            TBDockDetach();
            TBDockTripSafetyLatch(@"重复挂载时位置复核失败");
        } else TBDockSampleGeometry(@"reattach");
        return;
    }
    if (gTBDockAttached) TBDockDetach();

    // 熔断：连续多次「开机就挂」时放弃这一次，保证桌面永远能起来。
    if (!gTBDockGuardChecked) {
        gTBDockGuardChecked = YES;
        gTBDockGuardAllowed = TBDockGuardAllowAttach();
    }
    if (!gTBDockGuardAllowed) return;

    @try {
        TBFloatingDockView *view = [[TBFloatingDockView alloc] initWithFrame:CGRectZero];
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
                    [strongView setNeedsLayout];
                }
            } @catch (__unused NSException *e) {}
        };

        // 保存状态，但此时绝不隐藏原生 Dock。
        gTBDockSystemDock = dockView;
        gTBDockSavedAlpha = dockView.alpha;
        gTBDockSavedInteractionEnabled = dockView.userInteractionEnabled;
        gTBDockView = view;
        gTBDockAttached = NO;

        // 先读真实固定图标。一个都读不到时绝不接管系统 Dock。
        TBDockApplyContent(YES);
        if (view.fixedIdentifiers.count == 0) {
            TBLog(@"dock", @"没读到固定 Dock 图标，拒绝挂载；原生 Dock 完全保持原样");
            [view removeFromSuperview];
            gTBDockView = nil;
            gTBDockSystemDock = nil;
            TBDockTripSafetyLatch(@"固定 Dock 图标读取为空");
            return;
        }

        CGRect targetFrame = CGRectZero;
        if (!TBDockCalculateOverlayFrame(dockView, &targetFrame, NULL)) {
            TBLog(@"dock", @"几何拒绝：无法计算唯一底部 Dock band，保留原生 Dock");
            [view removeFromSuperview];
            gTBDockView = nil;
            gTBDockSystemDock = nil;
            TBDockTripSafetyLatch(@"底部 Dock band 坐标校验失败");
            return;
        }

        view.frame = targetFrame;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
        [dockView.superview insertSubview:view aboveSubview:dockView];
        [view setNeedsLayout];
        [view layoutIfNeeded];

        // 先验证 overlay 自己的 window 坐标与按钮 hitTest，再允许隐藏原生 Dock。
        if (!TBDockPositionOverlay(dockView) || ![view validateInteractiveGeometry]) {
            TBLog(@"dock", @"挂载前验收失败：overlay 几何或按钮 hitTest 不通过，回退原生 Dock");
            [view removeFromSuperview];
            gTBDockView = nil;
            gTBDockSystemDock = nil;
            TBDockTripSafetyLatch(@"overlay frame 或按钮 hitTest 校验失败");
            return;
        }

        // 最后一步才隐藏系统 Dock 的视觉与交互；不动 frame、transform、hidden、层级。
        dockView.alpha = 0.0;
        dockView.userInteractionEnabled = NO;
        gTBDockAttached = YES;

        NSDictionary *snapshot = [view geometrySnapshot];
        TBLog(@"dock", @"悬浮 Dock 已挂载：固定=%@ 最近=%@ root=%@ win=%@ pill=%@ 图标=%@ · %@",
              snapshot[@"fixed"], snapshot[@"recent"], snapshot[@"rootFrame"],
              snapshot[@"windowFrame"], snapshot[@"pill"], snapshot[@"icons"],
              [[TBDockIconProvider sharedProvider] capabilitySummary]);
        TBDockSampleGeometry(@"attached");
        TBDockScheduleStagedSample();
        TBDockStoreCurrentApproval();
        TBDockGuardNoteStable();
    } @catch (__unused NSException *e) {
        TBDockDetach();
        TBDockTripSafetyLatch(@"挂载路径发生 Objective-C 异常");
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
            if (!gTBDockAttached) return;
            TBDockApplyContent(NO);
            TBDockValidateOrRecover(@"应用前后台切换后位置复核失败");
        });
    } @catch (__unused NSException *e) {}
}

static void TBDockActiveNotification(NSNotification *note) {
    TBDockRunOnMain(^{
        if (!gTBDockAttached) return;
        TBDockApplyContent(NO);
        if (!gTBDockView) return;                 // ApplyContent 不会清它，这里只做防御
        UIView *dock = gTBDockSystemDock;
        if (dock) TBDockValidateOrRecover(@"SpringBoard 激活后位置复核失败");
        if (gTBDockAttached) TBDockScheduleStagedSample();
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
        TBLog(@"dock", @"仅支持 iOS 16.6.1；当前系统不启用悬浮 Dock");
        return;
    }

    gTBDockPreflightOK = TBDockPreflight();
    if (!gTBDockPreflightOK) return;

    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL, TBDockDarwinCallback,
                                        (__bridge CFStringRef)TB_CHANGED, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}

    TBDockInstallActiveObserver();
    TBDockInstallRecentsObservers();

    @try { [[TBDockRecentStore sharedStore] removeUninstalledApplications]; }
    @catch (__unused NSException *e) {}

    gTBDockLastEnabled = TBDockFeatureEnabled();
    gTBDockLastEnabledKnown = YES;
    gTBDockSessionArmed = TBDockHasCurrentApproval();

    if (gTBDockLastEnabled && gTBDockSessionArmed) {
        TBDockRunOnMain(^{
            UIView *dock = TBDockFindDockView();
            if (dock) TBDockAttach(dock);
            else TBLog(@"dock", @"未找到唯一可见 Home Screen SBDockView；保留原生 Dock");
        });
    } else if (gTBDockLastEnabled) {
        // 关键升级保护：1.9.0 的旧开关值不能直接触发新的 overlay。
        // 用户需先关闭再重新打开一次，完成新的几何/hitTest 验收后才记住批准状态。
        TBLog(@"dock", @"检测到旧版悬浮 Dock 开关仍为开启，但缺少 1.9.1 安全批准标记；本次不挂载。请在设置中关闭后重新打开");
    } else {
        TBLog(@"dock", @"悬浮 Dock 开关为关，保持系统原生 Dock");
    }
}

void TBFloatingDockDockViewAttached(UIView *dockView) {
    if (!gTBDockStarted || !gTBDockPreflightOK || !gTBDockSessionArmed) return;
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
        BOOL justEnabled = enabled && (!gTBDockLastEnabledKnown || !gTBDockLastEnabled);
        gTBDockLastEnabled = enabled;
        gTBDockLastEnabledKnown = YES;

        if (!enabled) {
            gTBDockSessionArmed = NO;
            if (gTBDockAttached || gTBDockView) TBDockDetach();
            return;
        }

        if (gTBDockAttached) {
            TBDockApplyContent(YES);
            UIView *dock = gTBDockSystemDock;
            if (!dock) { TBDockDetach(); return; }
            TBDockValidateOrRecover(@"偏好刷新时位置复核失败");
            if (gTBDockAttached) TBDockSampleGeometry(@"prefs");
            return;
        }

        // 只有用户明确从关切到开才给本次进程授权；其它偏好刷新不能绕过升级保护。
        if (!justEnabled && !gTBDockSessionArmed) {
            TBLog(@"dock", @"悬浮 Dock 尚未获得本版本人工批准；请关闭后重新打开");
            return;
        }
        if (justEnabled) {
            gTBDockSessionArmed = YES;
            // ★ 无条件清熔断。原写法带 `gTBDockGuardChecked` 条件，而新进程第一次挂载前
            //   它是 NO：于是「关→开」清不掉 blocked，紧接着 TBDockAttach 的首次判定
            //   又读到 blocked=YES 直接 return —— 用户按提示做一次并不生效，要关开两次。
            //   这条路径本来就是「用户主动重试」的唯一入口，无条件调用才符合语义。
            TBDockGuardUserRetry();
        }

        UIView *dock = TBDockFindDockView();
        if (dock) TBDockAttach(dock);
        else TBLog(@"dock", @"开关已开，但没有找到唯一合法的系统 Dock 宿主；不接管");
    });
}
