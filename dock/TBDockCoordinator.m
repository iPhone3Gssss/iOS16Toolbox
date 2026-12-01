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
// 胶囊实际所在的宿主视图（可能是 Dock 的父视图，也可能是更上层的全屏容器）
static __weak UIView *gTBDockHost = nil;
// 挂载前校验失败的次数。只用于日志与「同一次会话里别无限重试」，不写任何标记文件。
static NSInteger gTBDockSoftFailures = 0;

static BOOL gTBDockSavedInteractionEnabled = YES;
static CGFloat gTBDockSavedAlpha = 1.0;

static id gTBDockActiveObserver = nil;
static NSTimeInterval gTBDockLastRecoverAttempt = 0;
// 本会话「回到桌面补挂」的次数上限，避免在真的挂不上时反复扫窗口树。
static NSInteger gTBDockRecoverAttempts = 0;

// 观察的「应用到了前台」通知候选。
//
// ★ 说明（诚实记录）：这几个名字在 iOS 16.6.1 上是否全部存在，我无法在本地离线证实。
//   1.9.3 真机上前三个一次都没触发过（日志里没有任何「最近使用数据源命中」），
//   所以 1.9.4 补了三个 SBWorkspace 系候选，同时给 RecentStore 加了不依赖通知的兜底来源
//   （SBApplicationController -runningApplications）。即使这里全部落空，最近使用也能有内容。
//     · 注册错名字**不会崩**，只是收不到事件；
//     · 全部注册，事件进到同一个去重队列（同 identifier 只保留最新一条）；
//     · 谁真的触发过会写进诊断日志（每个名字只记一次），下一轮据此裁剪。
static NSArray<NSString *> *TBDockForegroundNotificationNames(void) {
    return @[
        @"SBApplicationDidBecomeActiveNotification",
        @"SBApplicationWillBecomeActiveNotification",
        @"SBApplicationDidFinishLaunchingNotification",
        // 1.9.4 新增：iOS 14+ 里应用生命周期有一部分改由 SBWorkspace 广播。
        @"SBWorkspaceApplicationDidBecomeActiveNotification",
        @"SBWorkspaceApplicationDidLaunchNotification",
        @"SBApplicationActivationDidChangeNotification",
    ];
}

// 启动熔断记录（卸载脚本会一起删掉）
#define TB_DOCK_GUARD_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.dockguard.plist"
#define TB_DOCK_APPROVAL_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.dockapproval.plist"
#define TB_DOCK_APPROVAL_VERSION @"1.9.8-recents-live-capacity"
#define TB_DOCK_OVERLAY_HEIGHT 96.0
// 找宿主时最多向上找几层。iOS 16 的图标层比想象中深
// （Dock → Dock 容器 → 图标列表 → 页面 → 根文件夹 → 桌面视图 → 窗口根视图 → 窗口），
// 6 层在真机上会「爬到一半就放弃」，所以放宽到 12；每次最多 12 次坐标换算，开销可忽略。
#define TB_DOCK_HOST_MAX_DEPTH 12

#pragma mark - 本版本人工批准

// 1.9.2 起这个文件的语义变了：
//   · approved=YES 只是在诊断里证明「这一版确实成功挂上过一次」；
//   · 真正决定「开机要不要自动挂」的是 denied（安全锁）。
//
// 为什么改：1.9.1 要求「先关→开拿到批准，之后开机才挂」。真机上一旦几何校验
// 失败一次，arm 就再也拿不到批准 —— 用户看到的就是「开关是开的，但桌面没反应」，
// 而且每次都得重新关开。现在把「没批准」和「被安全锁拒绝」分开：
//   没批准（升级上来的旧开关）→ 开机照常尝试，挂载前照样要过全套几何/hitTest；
//   被安全锁拒绝（真的在隐藏原生 Dock 之后出过问题）→ 开机不试，等用户主动关开。
static BOOL TBDockBootDenied(void) {
    @try {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:TB_DOCK_APPROVAL_PATH];
        if (![dict isKindOfClass:[NSDictionary class]]) return NO;
        if (![dict[@"version"] isEqualToString:TB_DOCK_APPROVAL_VERSION]) return NO;
        return [dict[@"denied"] boolValue];
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static void TBDockStoreCurrentApproval(void) {
    @try {
        NSDictionary *dict = @{ @"approved" : @YES,
                                @"denied" : @NO,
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
                                  @"denied" : @YES,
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
    // 同时解除安全锁：用户的「关→开」是唯一的再试入口。
    @try { [[NSFileManager defaultManager] removeItemAtPath:TB_DOCK_APPROVAL_PATH error:nil]; }
    @catch (__unused NSException *e) {}
    gTBDockSoftFailures = 0;
    TBLog(@"dock", @"用户在设置里重新打开了悬浮 Dock，清除熔断标记与安全锁并重试");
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

#pragma mark - 挂载前软失败

// 挂载前（还没有隐藏原生 Dock 之前）的任何校验失败都走这里。
//
// ★ 为什么不再写安全锁：1.9.1 把「几何校验没过」也当成安全锁，于是真机上
//   第一次校验失败就写 denied，之后开机不试、必须手动关开 —— 用户看到的就是
//   「装上了、开关是开的、桌面什么都没变」。而挂载前失败时系统 Dock 一个像素都
//   没动过，根本不存在风险，完全没有理由锁死。
//   现在只累计次数并记一行日志，重试由调用方的一次性阶梯负责。
//   真正会锁死的只有「已经隐藏原生 Dock 之后」出的问题（见 TBDockValidateOrRecover）。
static void TBDockNoteMountFailure(NSString *reason) {
    gTBDockSoftFailures += 1;
    TBLog(@"dock", @"本次挂载未通过（第 %ld 次）：%@；原生 Dock 完全没动",
          (long)gTBDockSoftFailures, reason ?: @"未说明");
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

static NSArray<UIView *> *TBDockIconViewsInBand(UIView *anchor, CGFloat minY, CGFloat maxY);

// Dock 里图标的并集（窗口坐标）。只有「SBDockView 本身不是底部窄条」时才用得上。
// 校验很严：数量 2~12、并集高 20~160、宽 ≥160、不越出窗口 —— 任何一条不满足就放弃，
// 宁可这次不挂，也不拿一个可能是「整页图标」的矩形去当 Dock 位置。
static CGRect TBDockBottomIconsUnion(UIView *dockView, UIWindow *window, CGFloat minCenterY) {
    NSArray<UIView *> *icons = nil;
    @try {
        icons = TBDockIconViewsInBand(dockView, minCenterY, CGRectGetMaxY(window.bounds));
    } @catch (__unused NSException *e) {
        return CGRectNull;
    }
    if (icons.count < 2 || icons.count > 12) return CGRectNull;

    CGFloat minX = CGFLOAT_MAX, minY = CGFLOAT_MAX, maxX = -CGFLOAT_MAX, maxY = -CGFLOAT_MAX;
    for (UIView *icon in icons) {
        CGRect rect = CGRectZero;
        @try { rect = [icon convertRect:icon.bounds toView:window]; }
        @catch (__unused NSException *e) { return CGRectNull; }
        if (!TBDockRectHasFiniteValues(rect) || rect.size.width < 8.0 || rect.size.height < 8.0) {
            return CGRectNull;
        }
        minX = MIN(minX, CGRectGetMinX(rect));
        minY = MIN(minY, CGRectGetMinY(rect));
        maxX = MAX(maxX, CGRectGetMaxX(rect));
        maxY = MAX(maxY, CGRectGetMaxY(rect));
    }

    CGRect unionRect = CGRectMake(minX, minY, maxX - minX, maxY - minY);
    if (unionRect.size.height < 20.0 || unionRect.size.height > 160.0) return CGRectNull;
    if (unionRect.size.width < 160.0) return CGRectNull;
    if (CGRectGetMaxY(unionRect) > CGRectGetMaxY(window.bounds) + 1.0) return CGRectNull;
    return unionRect;
}

// ── 解析底部窄带 ─────────────────────────────────────────────────────────
//
// 1.9.1 的写法把「窗口安全区」当成唯一事实来源，还要求 Dock 的父视图能完整容纳
// 整条 88pt 窄带。真机日志（1.9.1，iOS 16.6.1）显示：找到 1 个可见 SBDockView，
// 但一个都过不了校验 —— 这两条恰好是最容易不成立的两条：
//   ① didMoveToWindow / 刚回桌面时 window.safeAreaInsets.bottom 可能是 0，
//      被下界 20 直接拒绝（而安全区是唯一来源，于是永远挂不上）；
//   ② SBDockView.superview 往往是紧包着 Dock 的容器（高度≈Dock 高度），
//      「窄带必须完整落在宿主 bounds 内」必然不成立。
//
// 现在改成三段锚点 + 自下而上找宿主：
//   锚点① 系统 Dock 自己的矩形（转到窗口坐标）——任何方向、任何层级下的真实位置；
//   锚点② SBDockView 若是全屏/大容器，用 Dock 图标的并集；
//   锚点③ 安全区兜底（只在它已就绪时用，否则会压进 Home Indicator）。
// 无论走哪条，窄带都被夹在「窗口底部 88pt、下沿不越过 20pt 安全线、
// 上沿不高于屏幕 55%」，所以结构上不可能再出现「挂到屏幕中部」或「压住手势条」。
static BOOL TBDockResolveBand(UIView *dockView, UIView **outHost, CGRect *outHostFrame,
                              CGRect *outWindowFrame, NSString **outWhy, BOOL *outTransient) {
    if (outWhy) *outWhy = @"未说明";
    // 默认按「环境还没准备好」处理：这种失败只说明这次算不出来，绝不代表功能坏了。
    // 只有后面的「坐标换算不一致 / 窄带越界」才降级成真失败（那才是真的算错了）。
    if (outTransient) *outTransient = YES;
    if (!dockView || !dockView.superview) {
        if (outWhy) *outWhy = @"Dock 没有父视图（可能正在重建）";
        return NO;
    }
    UIWindow *window = dockView.window;
    if (!window) {
        if (outWhy) *outWhy = @"Dock 不在窗口上（可能正在转场）";
        return NO;
    }
    if (window.hidden || window.alpha < 0.01) {
        if (outWhy) *outWhy = @"窗口不可见";
        return NO;
    }

    CGRect win = window.bounds;
    if (!TBDockRectHasFiniteValues(win)) {
        if (outWhy) *outWhy = @"窗口 bounds 非法";
        return NO;
    }
    if (CGRectGetWidth(win) < 240.0 || CGRectGetHeight(win) < 300.0) {
        if (outWhy) *outWhy = @"窗口尺寸异常";
        return NO;
    }

    UIEdgeInsets safe = window.safeAreaInsets;
    CGFloat safeBottom = 0.0;
    if (isfinite((double)safe.bottom) && safe.bottom > 0.0 && safe.bottom < 200.0) {
        safeBottom = safe.bottom;
    }

    // 下沿绝不进入 Home Indicator。
    //   · 安全区已就绪：用真实 safe.bottom（竖屏 34 / 横屏 21），下界取 20 不误伤横屏；
    //   · 安全区还是 0（窗口刚建好、刚回桌面）：按最坏情况 34 留白 —— 否则窄带会压到
    //     手势条上，胶囊吃掉 Home Indicator 区域的上滑（1.9.1 的 P1-2 正是这个问题）。
    CGFloat bottomMargin = (safeBottom > 0.0) ? MAX(20.0, safeBottom) : 34.0;
    CGFloat bottomLimit = CGRectGetMaxY(win) - bottomMargin;
    CGFloat bandTopLimit = CGRectGetMinY(win) + CGRectGetHeight(win) * 0.55;
    if (bottomLimit - TB_DOCK_OVERLAY_HEIGHT < bandTopLimit) {
        if (outWhy) *outWhy = @"窗口高度不足以放底部窄带";
        return NO;
    }

    // 锚点①：系统 Dock 自己的矩形
    CGRect anchor = CGRectNull;
    CGRect dockInWindow = CGRectZero;
    @try { dockInWindow = [dockView convertRect:dockView.bounds toView:window]; }
    @catch (__unused NSException *e) { dockInWindow = CGRectZero; }

    // ★ 1.9.5：转场期间整个桌面层会被整体缩放（回桌面约 0.88）。
    //   这时 Dock 的窗口矩形是**临时值**，按它算出来的 band 会整体上移约 20pt
    //   （真机日志 21:51:15.707：root 从 {0,722} 变成 {0,701.84}），
    //   动画一结束再跳回来 —— 用户看到的就是「图标错位一下再归位」。
    //   只接受缩放已回到 1.0 的采样；否则按「环境未就绪」跳过，胶囊原地不动。
    if (TBDockRectHasFiniteValues(dockInWindow) &&
        dockView.bounds.size.width > 1.0 && dockView.bounds.size.height > 1.0) {
        CGFloat scaleX = CGRectGetWidth(dockInWindow) / dockView.bounds.size.width;
        CGFloat scaleY = CGRectGetHeight(dockInWindow) / dockView.bounds.size.height;
        if (fabs(scaleX - 1.0) > 0.02 || fabs(scaleY - 1.0) > 0.02) {
            if (outWhy) {
                *outWhy = [NSString stringWithFormat:@"桌面正在转场/缩放（%.3f × %.3f），暂不重算位置",
                           (double)scaleX, (double)scaleY];
            }
            if (outTransient) *outTransient = YES;
            return NO;
        }
    }

    if (TBDockRectHasFiniteValues(dockInWindow)) {
        CGFloat dw = CGRectGetWidth(dockInWindow);
        CGFloat dh = CGRectGetHeight(dockInWindow);
        if (dw >= 160.0 && dh >= 18.0 && dh <= 240.0 &&
            CGRectGetMaxY(dockInWindow) <= CGRectGetMaxY(win) + 1.0 &&
            CGRectGetMidY(dockInWindow) >= bandTopLimit) {
            anchor = dockInWindow;
        }
    }

    // 锚点②：图标并集
    if (CGRectIsNull(anchor)) {
        CGRect icons = TBDockBottomIconsUnion(dockView, window, bandTopLimit);
        if (!CGRectIsNull(icons)) anchor = icons;
    }

    // 锚点③：安全区兜底。
    // 只允许在 key window 上兜底 —— 安全区不携带任何「这就是主屏 Dock」的信息，
    // 万一命中的是辅助窗口（切换器/弹层），兜底会把胶囊挂到根本不该出现的地方。
    if (CGRectIsNull(anchor)) {
        BOOL isKeyWindow = NO;
        @try { isKeyWindow = [window isKeyWindow]; } @catch (__unused NSException *e) {}
        if (!isKeyWindow) {
            if (outWhy) *outWhy = @"无锚点，且该窗口不是 key window";
            return NO;
        }
        if (safeBottom < 20.0) {
            if (outWhy) *outWhy = @"Dock 矩形与图标并集都不可用，且安全区尚未就绪";
            return NO;
        }
        anchor = CGRectMake(CGRectGetMinX(win), bottomLimit, CGRectGetWidth(win), 1.0);
    }

    CGFloat bandBottom = MIN(CGRectGetMidY(anchor) + TB_DOCK_OVERLAY_HEIGHT / 2.0, bottomLimit);
    CGRect band = CGRectMake(CGRectGetMinX(win), bandBottom - TB_DOCK_OVERLAY_HEIGHT,
                             CGRectGetWidth(win), TB_DOCK_OVERLAY_HEIGHT);
    band = CGRectIntersection(band, win);
    if (!TBDockRectHasFiniteValues(band) ||
        fabs(CGRectGetHeight(band) - TB_DOCK_OVERLAY_HEIGHT) > 0.5 ||
        fabs(CGRectGetWidth(band) - CGRectGetWidth(win)) > 0.5) {
        if (outWhy) *outWhy = @"窄带超出窗口";
        if (outTransient) *outTransient = NO;     // 算错了，属于真失败
        return NO;
    }

    // 自下而上找第一个能完整容纳窄带的祖先当宿主。
    // 为什么不能直接用 dockView.superview：它可能只有 Dock 那么高。
    UIView *host = nil;
    CGRect hostFrame = CGRectZero;
    UIView *probe = dockView.superview;
    UIView *lastProbe = nil;
    NSInteger reached = 0;
    BOOL hitHiddenAncestor = NO;
    for (NSInteger depth = 0; depth < TB_DOCK_HOST_MAX_DEPTH && probe; depth++) {
        reached = depth + 1;
        // ★ UIWindow 自己的 -window 返回 nil，所以 probe == window 要单独放行，
        //   否则「根视图不满足时退到窗口」这一步永远走不到。
        if (probe != window && probe.window != window) break;
        // 祖先被隐藏 / 被整体淡出：说明桌面此刻根本没显示（App 在前台、切换器、转场）。
        // 这是「环境未就绪」，不是功能坏了 —— 1.9.2 就是把它当成真失败，连着三次就把
        // 自己锁死了（真机日志 21:40:25 那三行）。
        if (probe.hidden || probe.alpha < 0.01) {
            hitHiddenAncestor = YES;
            break;
        }
        lastProbe = probe;
        CGRect converted = CGRectZero;
        @try { converted = [window convertRect:band toView:probe]; }
        @catch (__unused NSException *e) { break; }
        if (TBDockRectHasFiniteValues(converted) &&
            CGRectContainsRect(CGRectInset(probe.bounds, -1.5, -1.5), converted)) {
            host = probe;
            hostFrame = converted;
            break;
        }
        if (probe == window) break;
        probe = probe.superview;
    }
    if (!host) {
        if (outWhy) {
            *outWhy = [NSString stringWithFormat:
                       @"没有能完整容纳窄带的宿主（向上 %ld 层，%@；末层 %@ %@；dock %@）",
                       (long)reached,
                       hitHiddenAncestor ? @"桌面未显示（祖先被隐藏）" : @"到顶或超出层数上限",
                       lastProbe ? NSStringFromClass([lastProbe class]) : @"nil",
                       lastProbe ? NSStringFromCGRect(lastProbe.bounds) : @"-",
                       NSStringFromCGRect(dockInWindow)];
        }
        // 桌面没显示 → 停在这里就好，等回桌面再挂；不要据此认为几何坏了。
        if (outTransient) *outTransient = YES;
        return NO;
    }

    // 反算回窗口坐标，确认宿主上没有会扭曲坐标的 transform。
    CGRect back = CGRectZero;
    @try { back = [host convertRect:hostFrame toView:window]; }
    @catch (__unused NSException *e) { back = CGRectZero; }
    if (!TBDockRectHasFiniteValues(back) ||
        fabs(CGRectGetMidY(back) - CGRectGetMidY(band)) > 2.0 ||
        fabs(CGRectGetWidth(back) - CGRectGetWidth(band)) > 4.0) {
        if (outWhy) *outWhy = @"宿主坐标换算不一致（可能带 transform）";
        if (outTransient) *outTransient = NO;
        return NO;
    }

    if (outHost) *outHost = host;
    if (outHostFrame) *outHostFrame = hostFrame;
    if (outWindowFrame) *outWindowFrame = band;
    if (outWhy) *outWhy = @"通过";
    if (outTransient) *outTransient = NO;
    return YES;
}

// 上一次成功定位时，系统 Dock 在窗口里的矩形。用来做「什么都没变就什么都不做」的快速判定。
static CGRect gTBDockLastDockRect;   // 静态区变量默认全 0
static BOOL gTBDockLastDockRectValid = NO;

static BOOL TBDockPositionOverlay(UIView *dockView, BOOL *outTransient) {
    TBFloatingDockView *view = gTBDockView;
    UIView *host = gTBDockHost;
    if (outTransient) *outTransient = YES;
    if (!view || !dockView || !host) return NO;

    CGRect dockNow = CGRectZero;
    @try { dockNow = [dockView convertRect:dockView.bounds toView:dockView.window]; }
    @catch (__unused NSException *e) { dockNow = CGRectZero; }

    // ── 快速路径：宿主没变、Dock 的矩形一像素没动 → 直接算通过 ──────────────
    // 回桌面、切应用、改任一设置都会触发位置复核。此时若 Dock 位置没变，
    // 重新解析 band 只会引入噪声（转场中祖先视图可能暂时不可见/尺寸是临时的），
    // 而 overlay 的 frame 是挂载时已经验收过的。1.9.2 就是在这里反复判失败，
    // 连续三次后把自己锁死（真机 21:40:25 那三行）。
    if (view.superview == host && view.window && view.window == dockView.window &&
        gTBDockLastDockRectValid && TBDockRectHasFiniteValues(dockNow) &&
        fabs(CGRectGetMinY(dockNow) - CGRectGetMinY(gTBDockLastDockRect)) < 1.0 &&
        fabs(CGRectGetMinX(dockNow) - CGRectGetMinX(gTBDockLastDockRect)) < 1.0 &&
        fabs(CGRectGetWidth(dockNow) - CGRectGetWidth(gTBDockLastDockRect)) < 1.0 &&
        fabs(CGRectGetHeight(dockNow) - CGRectGetHeight(gTBDockLastDockRect)) < 1.0) {
        if (outTransient) *outTransient = NO;
        return YES;
    }

    UIView *newHost = nil;
    CGRect hostFrame = CGRectZero;
    CGRect bandWindow = CGRectZero;
    NSString *why = nil;
    BOOL transient = YES;
    if (!TBDockResolveBand(dockView, &newHost, &hostFrame, &bandWindow, &why, &transient)) {
        if (outTransient) *outTransient = transient;
        TBLogThrottled(@"dock", @"geo-reject", 5.0, @"几何未通过（%@）：%@；稍后再验",
                       transient ? @"环境未就绪" : @"真失败", why ?: @"未说明");
        return NO;
    }

    if (newHost != host || view.superview != host) {
        // 转场/重建时宿主会变。这里只搬到新宿主，不碰原生 Dock 的可见性。
        TBLog(@"dock", @"位置复核：宿主变化，把胶囊搬到新的承载视图");
        @try {
            [view removeFromSuperview];
            [newHost addSubview:view];
        } @catch (__unused NSException *e) {
            if (outTransient) *outTransient = NO;
            return NO;
        }
        gTBDockHost = newHost;
    }

    view.frame = hostFrame;
    view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    [view setNeedsLayout];
    [view layoutIfNeeded];

    if (!view.window || ![view validateInteractiveGeometry]) {
        TBLog(@"dock", @"几何拒绝：overlay 未进入窗口或按钮 hitTest 校验失败");
        if (outTransient) *outTransient = NO;
        return NO;
    }

    CGRect actualWindowFrame = CGRectZero;
    @try { actualWindowFrame = [view convertRect:view.bounds toView:view.window]; }
    @catch (__unused NSException *e) { actualWindowFrame = CGRectZero; }
    if (!TBDockRectHasFiniteValues(actualWindowFrame) ||
        fabs(CGRectGetMinY(actualWindowFrame) - CGRectGetMinY(bandWindow)) > 2.0 ||
        fabs(CGRectGetMaxY(actualWindowFrame) - CGRectGetMaxY(bandWindow)) > 2.0) {
        TBLog(@"dock", @"几何拒绝：overlay 实际 window frame 与目标不一致");
        if (outTransient) *outTransient = NO;
        return NO;
    }

    if (TBDockRectHasFiniteValues(dockNow)) {
        gTBDockLastDockRect = dockNow;
        gTBDockLastDockRectValid = YES;
    }
    if (outTransient) *outTransient = NO;
    return YES;
}

// 位置复核失败的三种情况必须区别对待，否则会变成「一次转场抖动就永久失效」：
//   ① 宿主变了（转场/重建中很常见）→ 撤除后延迟重挂一次，**不解除授权**；
//   ② 宿主已经不在窗口上 → 只撤除（原生 Dock 随宿主一起消失），**不解除授权**；
//   ③ 几何 / hitTest 明确不通过 → 撤除 + 解除授权（需用户手动关开才再试）。
#define TB_DOCK_REWRAP_INTERVAL 2.0
#define TB_DOCK_REWRAP_MAX      3

static void TBDockDetach(void);
static void TBDockAttach(UIView *dockView);
static void TBDockAttemptAttach(NSString *tag);

static NSInteger gTBDockRewrapCount = 0;
// 连续几次「位置复核」都没过。单次不锁死（转场抖动很常见），连续三次才认为是真坏了。
static NSInteger gTBDockValidateFailures = 0;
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

    if (view.superview != gTBDockHost) {
        TBLog(@"dock", @"位置复核：承载视图已变化（%@），撤除后重挂一次，不解除授权",
              reason ?: @"未说明");
        TBDockDetach();
        TBDockReattachAfterRewrap(dock);
        return;
    }

    BOOL transient = NO;
    if (TBDockPositionOverlay(dock, &transient)) {
        gTBDockRewrapCount = 0;          // 稳定了，重挂计数清零
        gTBDockValidateFailures = 0;
        return;
    }

    // ★ 瞬时（桌面此刻没显示 / 正在转场）→ 什么都不做：
    //   胶囊留在原宿主里（那块区域本来也看不见），原生 Dock 的 alpha 保持我们设的 0；
    //   回到桌面时激活通知会再复核一次。绝不因为这种状态撤除或锁死。
    if (transient) {
        TBLogThrottled(@"dock", @"geo-transient", 8.0,
                       @"位置复核本次不适用（%@）；胶囊保持原样，回桌面再验", reason ?: @"未说明");
        return;
    }

    if (!dock.window || !dock.superview) {
        TBLog(@"dock", @"位置复核：宿主已离开窗口，只撤除（不解除授权）");
        TBDockDetach();
        return;
    }

    // 真失败（坐标算出来但对不上 / 按钮命中不到）：先还原原生 Dock，再计数。
    // 连续 3 次才「停止本次会话」，而且不写盘 —— 重启后自动再试。
    // 写盘锁死（1.9.2 的 denied）会把一次偶发故障变成永久不生效，风险远大于收益。
    gTBDockValidateFailures += 1;
    TBDockDetach();
    if (gTBDockValidateFailures >= 3) {
        gTBDockValidateFailures = 0;
        gTBDockSessionArmed = NO;
        TBLog(@"dock", @"位置复核连续 3 次真失败（%@）；本次会话不再尝试，原生 Dock 已还原。"
                       @"重启后会自动再试，或把开关关掉再打开立即重试", reason ?: @"未说明");
    } else {
        TBLog(@"dock", @"位置复核未通过（第 %ld 次）：%@；已还原原生 Dock，回桌面时会再试",
              (long)gTBDockValidateFailures, reason ?: @"未说明");
    }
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
// 所以这里只在「用户拨开关 / 开机重试」这两条路径上做一次有界查找。
//
// 每个窗口收集至多 4 个可见 SBDockView（1.9.1 命中第一个就 break，
// 万一第一个是装饰性的/不是主屏那个就整轮放弃），再按
// keyWindow → 前台活跃 scene → 其它 三档优先级，逐个过 TBDockResolveBand。
static UIView *TBDockFindDockView(void) {
    Class dockClass = TBDockClass("SBDockView");
    if (!dockClass) return nil;

    UIApplication *app = nil;
    @try { app = [UIApplication sharedApplication]; } @catch (__unused NSException *e) {}
    if (!app) return nil;

    NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
    NSHashTable<UIWindow *> *seenWindows = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    @try {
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
    } @catch (__unused NSException *e) {}

    @try {
        // 私有/弃用接口：用 objc_msgSend 取，避免 -Wdeprecated-declarations 在
        // 本工程（-Werror）下直接编译失败。运行时不存在就返回 nil，后面已判空。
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

    NSMutableArray<UIView *> *tier0 = [NSMutableArray array];
    NSMutableArray<UIView *> *tier1 = [NSMutableArray array];
    NSMutableArray<UIView *> *tier2 = [NSMutableArray array];

    for (UIWindow *window in windows) {
        NSMutableArray<UIView *> *found = [NSMutableArray array];
        NSMutableArray *queue = [NSMutableArray arrayWithObject:window];
        NSMutableArray<NSNumber *> *depths = [NSMutableArray arrayWithObject:@0];
        NSUInteger cursor = 0;
        NSUInteger visited = 0;
        while (cursor < queue.count && visited < 3000 && found.count < 4) {
            visited++;
            UIView *view = queue[cursor];
            NSInteger depth = depths[cursor].integerValue;
            cursor++;
            if ([view isKindOfClass:dockClass]) {
                if (view.window == window && view.superview && !view.hidden && view.alpha > 0.01) {
                    [found addObject:view];
                }
                continue;   // Dock 内部不再往下找
            }
            if (depth >= 12) continue;
            for (UIView *child in view.subviews) {
                [queue addObject:child];
                [depths addObject:@(depth + 1)];
            }
            if (queue.count > 4000) break;
        }
        if (found.count == 0) continue;

        BOOL isKey = NO;
        BOOL isActiveScene = NO;
        @try { isKey = [window isKeyWindow]; } @catch (__unused NSException *e) {}
        @try {
            UIWindowScene *scene = window.windowScene;
            isActiveScene = (scene && scene.activationState == UISceneActivationStateForegroundActive);
        } @catch (__unused NSException *e) {}

        for (UIView *candidate in found) {
            if (isKey) [tier0 addObject:candidate];
            else if (isActiveScene) [tier1 addObject:candidate];
            else [tier2 addObject:candidate];
        }
    }

    NSString *firstWhy = nil;
    NSString *firstDetail = nil;
    NSUInteger total = 0;
    for (NSArray<UIView *> *tier in @[ tier0, tier1, tier2 ]) {
        for (UIView *candidate in tier) {
            total++;
            NSString *why = nil;
            if (TBDockResolveBand(candidate, NULL, NULL, NULL, &why, NULL)) return candidate;
            if (!firstWhy) {
                firstWhy = why;
                CGRect dockRect = CGRectZero;
                @try { dockRect = [candidate convertRect:candidate.bounds toView:candidate.window]; }
                @catch (__unused NSException *e) {}
                UIEdgeInsets safe = candidate.window.safeAreaInsets;
                firstDetail = [NSString stringWithFormat:@"dock=%@ win=%@ safe底=%.0f",
                               NSStringFromCGRect(dockRect),
                               NSStringFromCGRect(candidate.window.bounds), safe.bottom];
            }
        }
    }

    if (total > 0) {
        TBLogThrottled(@"dock", @"find-reject", 8.0,
                       @"未接管：%lu 个候选 SBDockView 都过不了底部几何校验（%@；%@）",
                       (unsigned long)total, firstWhy ?: @"未说明", firstDetail ?: @"");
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
        // 1.9.5：重建出来的按钮默认 frame 是 (0,0)，要等下一次 layout 才排到位。
        // 回桌面时如果跨了一帧，用户就会看到图标先在左上角挤一下再散开。
        // 这里同帧排好，视觉上直接是最终位置。
        [view layoutIfNeeded];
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
    gTBDockHost = nil;
    gTBDockAttached = NO;
    gTBDockLastDockRectValid = NO;
    TBLog(@"dock", @"悬浮 Dock 已撤除，系统 Dock 交互与透明度已恢复");
}

static void TBDockAttach(UIView *dockView) {
    if (!gTBDockSessionArmed) return;
    if (!dockView || !dockView.superview || !dockView.window) return;

    if (gTBDockAttached && gTBDockSystemDock == dockView &&
        gTBDockView && gTBDockView.superview == gTBDockHost) {
        TBDockApplyContent(YES);
        BOOL transient = NO;
        if (!TBDockPositionOverlay(dockView, &transient)) {
            if (transient) {
                TBLogThrottled(@"dock", @"reattach-transient", 8.0,
                               @"重复挂载：环境未就绪，保持现状，稍后再验");
            } else {
                // 走同一套分级：单次真失败只还原原生 Dock，连续三次才停本次会话。
                TBDockValidateOrRecover(@"重复挂载时位置复核失败");
            }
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
                // 1.9.4：launchBundleIdentifier 现在保证「主线程毫秒级返回」。
                // 返回 YES 表示已派发给系统，不代表已确认启动成功。
                BOOL dispatched = [[TBDockIconProvider sharedProvider] launchBundleIdentifier:identifier];
                if (dispatched) [[TBDockRecentStore sharedStore] recordForegroundApp:identifier];
                TBLog(@"dock", @"点击 %@ → %@", identifier,
                      dispatched ? @"已派发" : @"未派发（1 秒内重复点击，或启动接口不可用）");
                // 刷新放到本 runloop 之后：在 touchUpInside 里拆掉按钮本身，
                // 会把 UIControl 的触摸收尾流程打断（表现为图标闪一下或高亮不恢复）。
                __weak TBFloatingDockView *weakInner = weakView;
                dispatch_async(dispatch_get_main_queue(), ^{
                    TBFloatingDockView *strongView = weakInner;
                    if (!strongView) return;
                    @try {
                        strongView.recentIdentifiers = [[TBDockRecentStore sharedStore]
                            recentIdentifiersExcluding:[NSSet setWithArray:strongView.fixedIdentifiers ?: @[]]];
                        [strongView reloadContent];
                        [strongView setNeedsLayout];
                    } @catch (__unused NSException *e) {}
                });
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
            gTBDockHost = nil;
            TBDockNoteMountFailure(@"固定 Dock 图标读取为空");
            return;
        }

        UIView *host = nil;
        CGRect hostFrame = CGRectZero;
        CGRect bandWindow = CGRectZero;
        NSString *why = nil;
        BOOL transient = YES;
        if (!TBDockResolveBand(dockView, &host, &hostFrame, &bandWindow, &why, &transient)) {
            [view removeFromSuperview];
            gTBDockView = nil;
            gTBDockSystemDock = nil;
            gTBDockHost = nil;
            if (transient) {
                // 桌面此刻没显示（App 在前台 / 正在转场）：这不是故障，不累计失败，
                // 回桌面时激活通知会再挂一次。
                TBLogThrottled(@"dock", @"mount-skip", 6.0,
                               @"这次先不挂（环境未就绪）：%@；原生 Dock 完全没动", why ?: @"未说明");
            } else {
                TBLog(@"dock", @"几何拒绝：%@；原生 Dock 完全保持原样", why ?: @"未说明");
                TBDockNoteMountFailure(why ?: @"底部窄带坐标校验失败");
            }
            return;
        }

        // 加到「能完整容纳窄带的那一层」而不是硬指定 Dock 的父视图：
        // 父视图可能只有 Dock 那么高，硬加进去窄带会被裁掉或错位。
        gTBDockHost = host;
        view.frame = hostFrame;
        view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
        [host addSubview:view];
        [view setNeedsLayout];
        [view layoutIfNeeded];

        // 先验证 overlay 自己的 window 坐标与按钮 hitTest，再允许隐藏原生 Dock。
        BOOL verifyTransient = NO;
        if (!TBDockPositionOverlay(dockView, &verifyTransient) ||
            ![view validateInteractiveGeometry]) {
            [view removeFromSuperview];
            gTBDockView = nil;
            gTBDockSystemDock = nil;
            gTBDockHost = nil;
            if (verifyTransient) {
                TBLogThrottled(@"dock", @"verify-transient", 6.0,
                               @"挂载前验收遇到环境变化，本次放弃；原生 Dock 未改动");
            } else {
                TBLog(@"dock", @"挂载前验收失败：overlay 几何或按钮 hitTest 不通过，回退原生 Dock");
                TBDockNoteMountFailure(@"overlay frame 或按钮 hitTest 校验失败");
            }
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
        gTBDockSoftFailures = 0;
        gTBDockRecoverAttempts = 0;
        gTBDockValidateFailures = 0;
        TBDockGuardNoteStable();
    } @catch (__unused NSException *e) {
        TBDockDetach();
        TBDockTripSafetyLatch(@"挂载路径发生 Objective-C 异常");
    }
}

#pragma mark - 手势栈探测（只读）

// ★ 1.9.5：为「从底部上滑呼出浮动 Dock」做前置勘察。
//
// 为什么先探测而不直接 hook：真机上要让底部上滑「先浮出 Dock」，必须接管 SpringBoard
// 的 home 手势链路。那条链路在 iOS 16.6.1 上具体是哪些类、挂在哪个 window 上，
// 我在本地无法离线确认。盲 hook 等于拿桌面赌安全模式 —— 一旦钩错，表现就是死机 /
// 无限注销。所以这一轮**只读不写**：把真实存在的类名、主窗口上挂着的手势识别器
// 记进诊断日志，下一版据此精确下钩子，不猜。
//
// 这一层严格约束：
//   · 只调 objc_getClass 和读属性/GestureRecognizer 数组，不 hook、不改任何状态、不创建手势；
//   · 每进程只跑一次（3 秒后，等 SpringBoard 把窗口建完）；
//   · 日志最多 16 个类名 / 16 个识别器，避免刷屏。
static void TBDockProbeGestureStack(void) {
    @try {
        NSArray<NSString *> *interesting = @[
            @"SBFluidSwitcherGestureManager",
            @"SBFluidSwitcherViewController",
            @"SBHomeGestureSettings",
            @"SBHomeGesturePanGestureRecognizer",
            @"SBScreenEdgePanGestureRecognizer",
            @"SBSwitcherController",
            @"SBWorkspace",
            @"SBApplicationController",
            @"SBIconController",
        ];
        NSMutableArray<NSString *> *present = [NSMutableArray array];
        for (NSString *name in interesting) {
            if (objc_getClass(name.UTF8String)) [present addObject:name];
        }
        TBLog(@"dock", @"手势探测：相关类 %lu/%lu 存在：%@",
              (unsigned long)present.count, (unsigned long)interesting.count,
              [present componentsJoinedByString:@", "]);

        UIWindow *mainWindow = nil;
        @try {
            Class appClass = objc_getClass("UIApplication");
            if (appClass) {
                id app = ((id (*)(id, SEL))objc_msgSend)(appClass, sel_registerName("sharedApplication"));
                if (app) {
                    // app.windows 在 iOS 15 起弃用，本工程 -Werror 会直接编译失败，
                    // 所以一律走运行时取值（1.9.1 踩过这个坑）。
                    id windows = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("windows"));
                    if ([windows isKindOfClass:[NSArray class]]) {
                        for (id candidate in (NSArray *)windows) {
                            if (![candidate isKindOfClass:[UIWindow class]]) continue;
                            UIWindow *window = (UIWindow *)candidate;
                            if (window.isKeyWindow) { mainWindow = window; break; }
                        }
                        if (!mainWindow) {
                            for (id candidate in (NSArray *)windows) {
                                if (![candidate isKindOfClass:[UIWindow class]]) continue;
                                mainWindow = (UIWindow *)candidate;
                                break;
                            }
                        }
                    }
                }
            }
        } @catch (__unused NSException *e) {}

        if (!mainWindow) {
            TBLog(@"dock", @"手势探测：没有找到可用的主窗口，跳过识别器枚举");
            return;
        }

        NSMutableArray<NSString *> *recognizers = [NSMutableArray array];
        @try {
            for (UIGestureRecognizer *recognizer in mainWindow.gestureRecognizers) {
                if (![recognizer isKindOfClass:[UIGestureRecognizer class]]) continue;
                NSString *name = NSStringFromClass([recognizer class]);
                if (!name.length || [recognizers containsObject:name]) continue;
                [recognizers addObject:name];
                if (recognizers.count >= 16) break;
            }
        } @catch (__unused NSException *e) {}

        TBLog(@"dock", @"手势探测：主窗口 %@ 上识别器 %lu 个：%@",
              NSStringFromClass([mainWindow class]),
              (unsigned long)recognizers.count,
              recognizers.count ? [recognizers componentsJoinedByString:@", "] : @"无");
    } @catch (__unused NSException *e) {}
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
        if (!TBDockFeatureEnabled() || !gTBDockSessionArmed) return;

        // 没挂上（开机太早 / 上次复核失败已还原）→ 回到桌面时补挂一次，5 秒节流。
        // 这条同时也是开机阶梯之外的最后一道保险：只要用户回到桌面，就有一次机会。
        if (!gTBDockAttached) {
            // 每次回桌面最多补挂一次（5 秒节流），整个会话最多 20 次。
            // 这是纯上限保护：不是周期定时器，用完就不再扫窗口树。
            if (gTBDockRecoverAttempts >= 20) return;
            NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
            if (now - gTBDockLastRecoverAttempt >= 5.0) {
                gTBDockLastRecoverAttempt = now;
                gTBDockRecoverAttempts += 1;
                TBDockAttemptAttach(@"回到桌面");
            }
            return;
        }

        TBDockApplyContent(NO);
        if (!gTBDockView) return;                 // ApplyContent 不会清它，这里只做防御
        UIView *dock = gTBDockSystemDock;
        if (dock) TBDockValidateOrRecover(@"SpringBoard 激活后位置复核失败");
        if (gTBDockAttached) TBDockScheduleStagedSample();

        // ★ 1.9.5：上面这次复核多半会被「桌面正在缩放」挡回（那是对的，不该在动画里重排）。
        // 这里补一次一次性复核，等转场结束、缩放回到 1.0 再确认位置。
        // 只是一个 dispatch_after，跑一次就结束，不是周期定时器。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.7 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (!gTBDockAttached || !gTBDockSessionArmed) return;
            if (!gTBDockView || !gTBDockSystemDock) return;
            TBDockApplyContent(NO);
            TBDockValidateOrRecover(@"回桌面转场结束后位置复核失败");
        });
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

#pragma mark - 挂载尝试与阶梯重试

// 「试着挂一次」：找不到宿主只记一行（节流），不做任何状态变更。
static void TBDockAttemptAttach(NSString *tag) {
    if (!gTBDockSessionArmed) return;
    if (!TBDockFeatureEnabled()) return;
    UIView *dock = TBDockFindDockView();
    if (!dock) {
        // 找不到宿主绝大多数是「桌面此刻没显示」（App 在前台 / 正在转场），
        // 所以这里不累计失败次数 —— 一旦累计到上限，「回到桌面自动补挂」这条唯一的
        // 兜底就会被永久关掉，用户就只能靠重启。
        TBLogThrottled(@"dock", @"find-fail", 10.0,
                       @"没有可用的 Dock 宿主（%@），保留原生 Dock", tag ?: @"");
        return;
    }
    TBDockAttach(dock);
}

// 一次性阶梯：只在「还没挂上」时继续。不是周期定时器，跑完就结束。
// 开机时 Dock 可能还没完成首次布局（safeArea/宿主尺寸都是临时的），
// 1.9.1 就是在这一刻校验失败后永远不再尝试，所以用户看到「没效果」。
static void TBDockScheduleAttempts(const int64_t *delays, size_t count, NSString *tag) {
    for (size_t i = 0; i < count; i++) {
        int64_t ms = delays[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, ms * NSEC_PER_MSEC),
                       dispatch_get_main_queue(), ^{
            if (gTBDockAttached) return;
            if (!gTBDockSessionArmed) return;
            if (!TBDockFeatureEnabled()) return;
            TBDockAttemptAttach(tag);
        });
    }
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

    // 手势栈只读探测：3 秒后跑一次（等 SpringBoard 把窗口建完），每进程一次。
    // 只在功能开启时做，关着的时候一行日志都不写。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (!TBDockFeatureEnabled()) return;
        TBDockProbeGestureStack();
    });

    // 清理已卸载的条目：内部是一次 LaunchServices 查询，放到后台，
    // 不要占着开机主线程（1.9.3 真机上这段曾让桌面起来慢半秒）。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            @try { [[TBDockRecentStore sharedStore] removeUninstalledApplications]; }
            @catch (__unused NSException *e) {}
        }
    });

    gTBDockLastEnabled = TBDockFeatureEnabled();
    gTBDockLastEnabledKnown = YES;
    // 只有「上次是被安全锁拒绝的」才不在开机时尝试；单纯没有批准标记不再拦。
    gTBDockSessionArmed = !TBDockBootDenied();

    if (gTBDockLastEnabled && gTBDockSessionArmed) {
        TBDockRunOnMain(^{
            TBDockAttemptAttach(@"启动");
        });
        // 开机首次尝试往往太早（Dock 还没完成布局），补 4 次一次性重试。
        static const int64_t bootDelays[] = { 1200, 4000, 9000, 18000 };
        TBDockScheduleAttempts(bootDelays, sizeof(bootDelays) / sizeof(bootDelays[0]), @"启动重试");
    } else if (gTBDockLastEnabled) {
        TBLog(@"dock", @"上次安全锁已拒绝悬浮 Dock；本次开机不自动挂载。要再试请在设置里关闭后重新打开");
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

        // armed=NO 只有两种来源：起读时读到旧版安全锁，或本次会话连续三次真失败。
        // 都不应该在每次偏好刷新时反复尝试；日志写清楚「怎么恢复」即可，
        // 不要再出现「人工批准」这种让人误解的说法。
        if (!justEnabled && !gTBDockSessionArmed) {
            TBLogThrottled(@"dock", @"disarmed", 30.0,
                           @"本次会话已停止尝试悬浮 Dock（开关仍是开）；重启会自动再试，"
                           @"或把开关关掉再打开立即重试");
            return;
        }
        if (justEnabled) {
            gTBDockSessionArmed = YES;
            // ★ 无条件清熔断。原写法带 `gTBDockGuardChecked` 条件，而新进程第一次挂载前
            //   它是 NO：于是「关→开」清不掉 blocked，紧接着 TBDockAttach 的首次判定
            //   又读到 blocked=YES 直接 return —— 用户按提示做一次并不生效，要关开两次。
            //   这条路径本来就是「用户主动重试」的唯一入口，无条件调用才符合语义。
            //   同时会删掉安全锁文件（approval.plist），让开机路径恢复自动尝试。
            TBDockGuardUserRetry();
        }

        TBDockAttemptAttach(@"开关");
        if (justEnabled) {
            static const int64_t toggleDelays[] = { 600, 1800, 4000 };
            TBDockScheduleAttempts(toggleDelays,
                                   sizeof(toggleDelays) / sizeof(toggleDelays[0]), @"开关重试");
        }
    });
}
