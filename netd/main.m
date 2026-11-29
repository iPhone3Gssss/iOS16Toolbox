//
//  tbnetd — iOS16Toolbox 的「App 联网控制」后台服务
//
//  为什么需要它：
//  国行 iPhone 的「设置 → 蜂窝网络 → 无线数据」是系统用
//  SettingsCellular.framework 里的 PSAppDataUsagePolicyCache 写的，
//  写这个策略要求进程自身带 com.apple.CommCenter.fine-grained 权限。
//  设置 App 是 Apple 签的名，没有这个权限，所以插件在设置进程里直接调用
//  一定失败（返回权限错误）。做法必须换一个「自己签了权限」的进程来做 ——
//  这个后台服务就是这个进程：它以 root 身份常驻，签名里带 CommCenter 权限。
//
//  通信方式（不引入任何新协议）：
//  · 设置界面把要封锁的 App 列表写进插件自己的偏好域
//    com.zengyong.ios16toolbox 的 BlockedApps 数组；
//  · 本服务监听同一个 Darwin 通知 com.zengyong.ios16toolbox/changed，
//    收到就重读列表，和上一次已应用的结果做差集，只改变化的部分；
//  · 每次处理完把结果写到 status 文件，设置界面读它来判断服务是否在跑。
//
//  安全约束：
//  · 任何一步失败都只记录、不退出循环，绝不因为某个 App 出错就整体崩掉；
//  · 只调用系统自己的策略接口，不直接改文件、不写数据库；
//  · 列表为空时什么都不做（默认状态就是把设备还原成出厂行为）。
//

#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <notify.h>
#include <string.h>
#include <signal.h>
#include <sys/sysctl.h>

// 跨沙盒状态通道：Safari 读不到偏好文件，只能靠 Darwin notify 传。
// 这个头两边共用，键名/位定义不会错位。
#include "../TBState.h"

#define TB_DOMAIN_STR   @"com.zengyong.ios16toolbox"
#define TB_CHANGED_STR  "com.zengyong.ios16toolbox/changed"
#define TB_RELAUNCH_SAFARI_STR "com.zengyong.ios16toolbox/relaunchsafari"
#define TB_KEY_BLOCKED  @"BlockedApps"
#define TB_STATUS_PATH  @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.netd.plist"

// ---------------------------------------------------------------------------
// 诊断日志转发
//
// MobileSafari 是沙盒进程，写不进 /var/mobile/Library/Preferences —— 它只能
// 把日志写在自己的 tmp 目录里（iOS16Toolbox.safari.log）。设置 App 也读不到
// 别的 App 的容器。所以由本服务（root、无沙盒）每隔几秒把新内容搬到
// /var/mobile/Library/Preferences/com.zengyong.ios16toolbox.safari.log，
// 设置里的「诊断日志」页就能读到了。
//
// 只做「追加 + 按大小截断」，不解析、不改写内容；任何一步失败都只跳过。
// ---------------------------------------------------------------------------
#define TB_SHARED_SAFARI_LOG @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.safari.log"
#define TB_SAFARI_LOG_NAME   @"iOS16Toolbox.safari.log"
#define TB_SHARED_LOG_LIMIT  (200 * 1024)

static NSMutableDictionary<NSString *, NSNumber *> *gLogOffsets = nil;
static double gLastRelay = 0;
// 诊断用：这一轮扫了多少个 App 容器、有没有看到 Safari 的日志文件。
// 之前「Safari 日志不存在」既可能是 Safari 没写，也可能是本服务根本没扫到，
// 两个原因混在一起没法判断。把这两个数字报出去，就能一眼分清。
static NSInteger gLastScanCount = 0;
static NSInteger gLastSeeCount = 0;

static void TBAppendToSharedLog(NSData *data) {
    if (!data.length) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:TB_SHARED_SAFARI_LOG]) {
        [fm createFileAtPath:TB_SHARED_SAFARI_LOG contents:data
                  attributes:@{ NSFilePosixPermissions: @0644 }];
        return;
    }

    @try {
        // 超过上限就先砍掉前一半，日志不能无限长大。
        NSDictionary *attr = [fm attributesOfItemAtPath:TB_SHARED_SAFARI_LOG error:nil];
        unsigned long long size = [attr fileSize];
        if (size > TB_SHARED_LOG_LIMIT) {
            NSData *all = [NSData dataWithContentsOfFile:TB_SHARED_SAFARI_LOG];
            if (all.length > TB_SHARED_LOG_LIMIT) {
                NSData *tail = [all subdataWithRange:NSMakeRange(all.length - TB_SHARED_LOG_LIMIT / 2,
                                                                 TB_SHARED_LOG_LIMIT / 2)];
                [tail writeToFile:TB_SHARED_SAFARI_LOG atomically:YES];
            }
        }

        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:TB_SHARED_SAFARI_LOG];
        if (!handle) return;
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle closeFile];
        [fm setAttributes:@{ NSFilePosixPermissions: @0644 }
             ofItemAtPath:TB_SHARED_SAFARI_LOG error:nil];
    } @catch (__unused NSException *e) {}
}

static void TBRelaySafariLogs(void) {
    @try {
        if (!gLogOffsets) gLogOffsets = [NSMutableDictionary dictionary];

        NSFileManager *fm = [NSFileManager defaultManager];
        NSArray *containers = [fm contentsOfDirectoryAtPath:@"/var/mobile/Containers/Data/Application"
                                                      error:nil];
        if (!containers.count) { gLastScanCount = 0; return; }
        gLastScanCount = (NSInteger)containers.count;
        gLastSeeCount = 0;

        NSMutableData *pending = [NSMutableData data];
        for (NSString *uuid in containers) {
            if (![uuid isKindOfClass:[NSString class]] || uuid.length == 0) continue;

            NSString *path = [NSString stringWithFormat:
                              @"/var/mobile/Containers/Data/Application/%@/tmp/%@", uuid, TB_SAFARI_LOG_NAME];
            NSDictionary *attr = [fm attributesOfItemAtPath:path error:nil];
            if (!attr) continue;
            gLastSeeCount++;

            unsigned long long size = [attr fileSize];
            unsigned long long offset = [gLogOffsets[path] unsignedLongLongValue];
            if (size <= offset) continue;              // 没有新内容（或被清空过）

            NSFileHandle *reader = [NSFileHandle fileHandleForReadingAtPath:path];
            if (!reader) continue;
            NSData *chunk = nil;
            @try {
                [reader seekToFileOffset:offset];
                chunk = [reader readDataToEndOfFile];
            } @catch (__unused NSException *e) {
                chunk = nil;
            }
            @try { [reader closeFile]; } @catch (__unused NSException *e) {}

            if (chunk.length) {
                [pending appendData:chunk];
                gLogOffsets[path] = @(offset + chunk.length);
                if (gLogOffsets.count > 128) [gLogOffsets removeAllObjects];   // 防止无限增长
            }
        }

        if (pending.length) {
            TBAppendToSharedLog(pending);
            gLastRelay = [[NSDate date] timeIntervalSince1970];
        }
    } @catch (__unused NSException *e) {}
}

typedef void (*TBPolicyIMP)(id, SEL, id, BOOL, BOOL);

static id gPolicyCache = nil;
static TBPolicyIMP gPolicyApply = NULL;
static SEL gPolicySel = NULL;

// 加载 SettingsCellular.framework 并拿到策略对象。
// 只做一次；失败就返回 NO，由调用方照常继续（不会重试到死循环）。
static BOOL TBLoadPolicyCache(void) {
    if (gPolicyCache && gPolicyApply) return YES;

    @try {
        static BOOL loaded = NO;
        if (!loaded) {
            loaded = YES;
            NSBundle *bundle = [NSBundle bundleWithPath:
                                @"/System/Library/PrivateFrameworks/SettingsCellular.framework"];
            if (bundle) [bundle load];
        }
    } @catch (__unused NSException *e) {}

    @try {
        Class cls = NSClassFromString(@"PSAppDataUsagePolicyCache");
        if (!cls) return NO;

        SEL sharedSel = NSSelectorFromString(@"sharedInstance");
        id instance = nil;
        if ([cls respondsToSelector:sharedSel]) {
            instance = ((id (*)(id, SEL))objc_msgSend)(cls, sharedSel);
        }
        if (!instance) instance = [[cls alloc] init];
        if (!instance) return NO;

        SEL applySel = NSSelectorFromString(@"setUsagePoliciesForBundle:cellular:wifi:");
        if (![instance respondsToSelector:applySel]) return NO;

        gPolicyCache = instance;
        gPolicySel = applySel;
        gPolicyApply = (TBPolicyIMP)[instance methodForSelector:applySel];
        return (gPolicyApply != NULL);
    } @catch (__unused NSException *e) {
        return NO;
    }
}

// allow = YES 放行，NO 断网（蜂窝 + Wi-Fi 一起，和国行「无线数据」的关闭一致）。
static BOOL TBApplyPolicy(NSString *bundleID, BOOL allow) {
    if (bundleID.length == 0) return NO;
    if (!TBLoadPolicyCache()) return NO;
    @try {
        gPolicyApply(gPolicyCache, gPolicySel, bundleID, allow, allow);
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

// ---------------------------------------------------------------------------
// 跨沙盒状态通道（1.2.3）
//
// MobileSafari 是沙盒进程：读不到 /var/mobile/Library/Preferences 下的插件
// plist，CFPreferences 也拿不到别的域 —— 诊断日志里那条
// SafariPref = { channel = 0 } 就是这么来的。于是「禁用网址自动补全」的
// 开关在 Safari 里永远是 NO，hook 装多少都不会拦一次。
//
// 本服务是 root、无沙盒，能读 mobile 的 plist，所以由它把开关打包成
// 64 位整数，用 notify_set_state 发布；Safari 用 notify_get_state 读回。
// 每 30 秒心跳重发一次，相当于「状态自愈」。
// ---------------------------------------------------------------------------
static void TBPublishToolboxState(void) {
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"];
        if (![prefs isKindOfClass:[NSDictionary class]]) return;

        uint64_t mask = TB_STATE_VALID;
        for (int i = 0; i < TB_STATE_BOOL_COUNT; i++) {
            id value = prefs[[NSString stringWithUTF8String:kTBStateBoolBits[i].key]];
            BOOL on = NO;
            if ([value isKindOfClass:[NSNumber class]]) {
                on = [value boolValue];
            } else if ([value isKindOfClass:[NSString class]]) {
                NSString *s = [(NSString *)value lowercaseString];
                on = [s isEqualToString:@"1"] || [s isEqualToString:@"yes"] ||
                     [s isEqualToString:@"true"];
            }
            if (on) mask |= (1ULL << kTBStateBoolBits[i].bit);
        }

        id recentRaw = prefs[[NSString stringWithUTF8String:TB_STATE_KEY_RECENT]];
        NSInteger recent = 0;
        if ([recentRaw isKindOfClass:[NSNumber class]] ||
            [recentRaw isKindOfClass:[NSString class]]) {
            recent = [recentRaw integerValue];
        }
        if (recent < 0) recent = 0;
        if (recent > (NSInteger)TB_STATE_RECENT_MASK) recent = TB_STATE_RECENT_MASK;
        mask |= ((uint64_t)recent & TB_STATE_RECENT_MASK) << TB_STATE_RECENT_SHIFT;

        static int token = 0;
        if (token <= 0) {
            int t = 0;
            if (notify_register_check(TB_STATE_NAME, &t) != NOTIFY_STATUS_OK) return;
            token = t;
        }
        if (notify_set_state(token, mask) != NOTIFY_STATUS_OK) return;
        notify_post(TB_STATE_NAME);
    } @catch (__unused NSException *e) {}
}

static NSArray<NSString *> *TBReadBlockedList(void) {
    // ★ 必须以 root 的身份读 mobile 用户的偏好：
    //   直接用 CFPreferencesCopyAppValue 会读成 root 自己的域（空），
    //   这是「开关拨了但服务看不到」的经典坑。
    //   直接读 mobile 的 plist 文件最稳（cfprefsd 会在 synchronize 后立刻落盘）。
    NSArray *list = nil;
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"];
        if ([prefs isKindOfClass:[NSDictionary class]]) {
            id value = prefs[TB_KEY_BLOCKED];
            if ([value isKindOfClass:[NSArray class]]) list = value;
        }
    } @catch (__unused NSException *e) {
        list = nil;
    }

    if (!list) {
        @try {
            CFPropertyListRef raw = CFPreferencesCopyValue(CFSTR("BlockedApps"),
                                                           (__bridge CFStringRef)TB_DOMAIN_STR,
                                                           CFSTR("mobile"),
                                                           kCFPreferencesAnyHost);
            if (raw) {
                id object = (__bridge_transfer id)raw;
                if ([object isKindOfClass:[NSArray class]]) list = object;
            }
        } @catch (__unused NSException *e) {
            list = nil;
        }
    }

    NSMutableArray<NSString *> *clean = [NSMutableArray array];
    for (id item in list) {
        if ([item isKindOfClass:[NSString class]] && [(NSString *)item length] > 0) {
            [clean addObject:item];
        }
    }
    return clean;
}

static void TBWriteStatus(NSInteger blocked, NSInteger allowed, BOOL ok, NSString *note) {
    @try {
        NSDictionary *status = @{
            @"updated":  @([[NSDate date] timeIntervalSince1970]),
            @"blocked":  @(blocked),
            @"allowed":  @(allowed),
            @"ok":       ok ? @YES : @NO,
            @"note":     note.length ? note : @"",
            // 最近一次把 Safari 日志搬到共享路径的时间（0 = 还没搬过）
            @"logrelay": @(gLastRelay),
            // 本服务能看到多少个 App 容器 / 其中几个有 Safari 日志文件。
            // 装了插件并打开过 Safari 之后，containers 应该 > 0；
            // 如果 containers 一直是 0，说明是本服务读不到容器，而不是 Safari 没写。
            @"containers": @(gLastScanCount),
            @"safarilogs": @(gLastSeeCount)
        };
        [status writeToFile:TB_STATUS_PATH atomically:YES];
        // 这条文件是给「设置」进程读的，权限必须是 mobile 可读。
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644}
                                         ofItemAtPath:TB_STATUS_PATH
                                                error:nil];
    } @catch (__unused NSException *e) {}
}

// 把「当前列表」同步到系统：只处理两次之间的差集，避免无意义的重复写入。
static void TBSyncPolicies(NSMutableSet<NSString *> *applied) {
    NSArray<NSString *> *wanted = TBReadBlockedList();
    NSSet<NSString *> *wantedSet = [NSSet setWithArray:wanted];

    NSInteger changed = 0;
    BOOL failed = NO;

    for (NSString *bundleID in wantedSet) {
        if ([applied containsObject:bundleID]) continue;
        if (TBApplyPolicy(bundleID, NO)) {
            [applied addObject:bundleID];
            changed++;
        } else {
            failed = YES;
        }
    }

    for (NSString *bundleID in [applied allObjects]) {
        if ([wantedSet containsObject:bundleID]) continue;
        // 从列表里删掉的：恢复放行。
        TBApplyPolicy(bundleID, YES);
        [applied removeObject:bundleID];
        changed++;
    }

    if (changed > 0 || failed) {
        TBWriteStatus(wantedSet.count, 0, !failed,
                      failed ? @"策略接口调用失败（权限或系统版本限制）" : @"已同步");
    }
}

// ---------------------------------------------------------------------------
// 结束 MobileSafari
//
// 插件是随进程 dlopen 的：安装插件、或者改了 Safari 相关开关时，
// Safari 那个常在后台挂着的进程还是旧的 —— 不重启它就永远不会加载新 dylib。
// 这一点用户很难自己做到位（从后台卡片上滑，很多人只是回到桌面），
// 所以给一个按钮，由本服务（root）直接结束它。
//
// 不调用 killall：rootless 下 /usr/bin/killall 和 /var/jb/usr/bin/killall
// 哪个存在不确定。用 sysctl 枚举进程、按进程名 kill，最省事也最可靠。
// ---------------------------------------------------------------------------
static NSInteger TBKillProcessNamed(const char *name) {
    if (!name || !name[0]) return 0;

    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return 0;

    struct kinfo_proc *procs = malloc(size);
    if (!procs) return 0;

    NSInteger killed = 0;
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        int count = (int)(size / sizeof(struct kinfo_proc));
        for (int i = 0; i < count; i++) {
            const char *comm = procs[i].kp_proc.p_comm;
            if (!comm) continue;
            if (strcmp(comm, name) != 0) continue;
            pid_t pid = procs[i].kp_proc.p_pid;
            if (pid <= 1) continue;
            if (kill(pid, SIGKILL) == 0) killed++;
        }
    }
    free(procs);
    return killed;
}

static void TBOnRelaunchSafari(CFNotificationCenterRef center,
                               void *observer,
                               CFStringRef name,
                               const void *object,
                               CFDictionaryRef userInfo) {
    @try {
        NSInteger n = TBKillProcessNamed("MobileSafari");
        NSLog(@"[tbnetd] relaunch safari: killed %ld", (long)n);
        // 顺带把 Safari 的日志转发一次，用户点完按钮回到诊断页就能看到最新内容。
        TBRelaySafariLogs();
        TBWriteStatus(0, 0, YES, n > 0 ? @"已结束 Safari（重新打开即可加载插件）"
                                       : @"没找到正在运行的 Safari（它本来就没开）");
    } @catch (__unused NSException *e) {}
}

static void TBOnChanged(CFNotificationCenterRef center,
                        void *observer,
                        CFStringRef name,
                        const void *object,
                        CFDictionaryRef userInfo) {
    NSMutableSet<NSString *> *applied = (__bridge NSMutableSet<NSString *> *)observer;
    if (!applied) return;
    TBSyncPolicies(applied);
    // 开关一变，立刻把新状态推给 Safari（不用等 30 秒心跳）。
    TBPublishToolboxState();
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // 卸载前用：把当前封锁过的 App 全部恢复联网。
        // 这一步必须做 —— 策略是写进系统（CommCenter）的，
        // 插件删掉了策略还在，用户就没有界面可以解开了。
        if (argc > 1 && strcmp(argv[1], "--allow-all") == 0) {
            NSArray<NSString *> *blocked = TBReadBlockedList();
            NSInteger restored = 0;
            for (NSString *bundleID in blocked) {
                if (TBApplyPolicy(bundleID, YES)) restored++;
            }
            NSLog(@"[tbnetd] allow-all: restored %ld of %lu",
                  (long)restored, (unsigned long)blocked.count);
            return 0;
        }

        NSMutableSet<NSString *> *applied = [NSMutableSet set];

        // 启动时先按已保存的列表应用一遍：重启后策略依然生效。
        TBSyncPolicies(applied);

        // 跨沙盒状态：先把当前开关推给 Safari（它读不到偏好文件）。
        TBPublishToolboxState();

        // 策略接口是否可用，直接写在状态里 —— 用户/我们都不用猜。
        BOOL available = TBLoadPolicyCache();
        TBWriteStatus(applied.count, 0, available,
                      available ? @"后台服务已就绪"
                                : @"未找到 PSAppDataUsagePolicyCache（该功能不可用）");

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)applied,
                                        TBOnChanged,
                                        CFSTR(TB_CHANGED_STR),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        // 设置页「重启 Safari」按钮
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBOnRelaunchSafari,
                                        CFSTR(TB_RELAUNCH_SAFARI_STR),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        // 日志转发：每 3 秒扫一遍 App 容器的 tmp，把 Safari 写的新内容搬过来。
        // 只读文件、只追加，失败就跳过，不影响联网控制。
        TBRelaySafariLogs();
        CFRunLoopTimerRef logTimer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + 3.0,
            3.0,
            0, 0,
            ^(CFRunLoopTimerRef t) {
                TBRelaySafariLogs();
            });
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), logTimer, kCFRunLoopDefaultMode);

        // 心跳：即使 Darwin 通知被系统丢掉，30 秒内也会重新对齐一次列表。
        CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + 30.0,
            30.0,
            0, 0,
            ^(CFRunLoopTimerRef t) {
                TBSyncPolicies(applied);
                TBRelaySafariLogs();
                TBPublishToolboxState();   // 状态自愈：就算某次通知丢了，30 秒内对齐
                TBWriteStatus(applied.count, 0, TBLoadPolicyCache(), @"心跳");
            });
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopDefaultMode);

        CFRunLoopRun();   // 常驻，直到 launchd 让我们退出
    }
    return 0;
}
