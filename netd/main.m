//
//  tbnetd — iOS16Toolbox 的「App 联网控制」后台服务
//
//  为什么需要它：
//  「某个 App 不许联网」这件事在 iOS 里没有公开接口。唯一能一次管住
//  Wi-Fi 与蜂窝数据的做法是写系统内核的 NECP 策略（NetworkExtension 的
//  NEPolicySession 一族私有接口），而写它要求调用方带
//  com.apple.private.necp.policies 权限 —— 「设置」App 是 Apple 签的名，
//  拿不到这个权限，所以在设置进程里直接调用必然失败。
//  于是把这件事交给一个自带权限、以 root 常驻的进程：本服务。
//  （1.6.1 及以前用的是 SettingsCellular 的 PSAppDataUsagePolicyCache，
//    它在 iOS 16.6.1 上不存在，且只覆盖蜂窝，已废弃。）
//
//  通信方式（不引入任何新协议）：
//  · 设置界面把要封锁的 App 列表写进插件自己的偏好域
//    com.zengyong.ios16toolbox 的 BlockedApps 数组；
//  · 本服务监听同一个 Darwin 通知 com.zengyong.ios16toolbox/changed，
//    收到就重读列表；和上一次生效的结果一样就什么都不做，不一样就整份重建；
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
#include <sys/stat.h>
#include <sys/types.h>
#include <sys/sysctl.h>
#include <signal.h>
#include <stdlib.h>

// 跨沙盒状态通道：Safari 读不到偏好文件，只能靠 Darwin notify 传。
// 这个头两边共用，键名/位定义不会错位。
#include "../TBState.h"

#define TB_DOMAIN_STR   @"com.zengyong.ios16toolbox"
#define TB_CHANGED_STR  "com.zengyong.ios16toolbox/changed"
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

// ---------------------------------------------------------------------------
// App 联网控制 —— 系统级 NECP 策略（NetworkExtension 私有接口）
//
// 1.6.1 及以前用的是 SettingsCellular.framework 的 PSAppDataUsagePolicyCache。
// 它在 iOS 16.6.1 上**根本不存在**（诊断里「后台服务 ok = 0」就是它），
// 而且就算存在也只管蜂窝数据、管不到 Wi-Fi —— 所以开关拨了等于没拨。
//
// 现在改成 NECP：给目标 App 加一条「蜂窝 + Wi-Fi 都拒绝」的路由规则，
// 内核按「这条连接属于哪个 App」去匹配。特点：
//   · 一次覆盖 Wi-Fi / 蜂窝 / 热点，跟当前用哪种网络无关；
//   · 不往任何 App 里注入代码，也就不可能让 App 崩；
//   · 策略挂在「策略会话」上，本服务一退出（注销 / 卸载 / 重启）就自动失效，
//     不会留下一个用户没界面可解的后台状态。
//
// 需要的权限：com.apple.private.necp.policies / necp.match
// （见 netd/entitlements.plist）。没有权限时 apply 会失败 —— 这时如实返回
// 失败并写进状态，界面会显示「上次写入失败」，绝不假装成功。
//
// 接口组合（NEPolicySession / NEPolicy / NEPolicyCondition / NEPolicyRouteRule）
// 参考 AirKeeper（udevsharold/airkeeper，GPLv3）在 iOS 14 上验证过的用法。
// ---------------------------------------------------------------------------

#define TB_POLICY_ORDER 500
// NEPolicyRouteRuleActionDeny = 2
// NEPolicyRouteRuleType：Cellular = 2，WiFi = 3
#define TB_ROUTE_DENY     2
#define TB_ROUTE_CELLULAR 2
#define TB_ROUTE_WIFI     3

// 只声明用得到的那几个私有接口。类名/方法名来自 NetworkExtension 的
// 实际符号（与 AirKeeper 用的完全一致），不自己发明。
@interface NEPolicySession : NSObject
- (NSUInteger)addPolicy:(id)policy;
- (BOOL)removeAllPolicies;
- (BOOL)apply;
@end

@interface NEPolicy : NSObject
- (instancetype)initWithOrder:(uint32_t)order
                       result:(id)result
                   conditions:(NSArray *)conditions;
@end

static id gPolicySession = nil;
static NSString *gPolicyNote = nil;      // 最近一次失败原因（写给界面看）
static CFAbsoluteTime gPolicyRetryAt = 0;
static CFAbsoluteTime gPolicyAppliedAt = 0;
static BOOL gPoliciesReady = NO;

// 加载 NetworkExtension 并确认有 NEPolicySession。只试一次，结果记住。
static BOOL TBLoadNetworkExtension(void) {
    static int state = 0;               // 0 = 没试过，1 = 有，-1 = 没有
    if (state == 1) return YES;
    if (state == -1) return NO;

    @try {
        NSBundle *bundle = [NSBundle bundleWithPath:
                            @"/System/Library/Frameworks/NetworkExtension.framework"];
        if (bundle) [bundle load];
    } @catch (__unused NSException *e) {}

    state = NSClassFromString(@"NEPolicySession") ? 1 : -1;
    return (state == 1);
}

// 取（或创建）策略会话。失败后 120 秒内不再重试，避免每 30 秒刷一次日志。
static id TBPolicySessionCreate(void) {
    if (gPolicySession) return gPolicySession;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gPolicyRetryAt > now) return nil;
    gPolicyRetryAt = now + 120.0;

    if (!TBLoadNetworkExtension()) {
        gPolicyNote = @"系统里没有 NEPolicySession（NetworkExtension 不可用）";
        return nil;
    }

    @try {
        Class cls = NSClassFromString(@"NEPolicySession");
        id session = [[cls alloc] init];
        if (!session) {
            gPolicyNote = @"创建网络策略会话失败（多半是权限不足）";
            return nil;
        }
        // NEPolicySessionPriorityControl = 1：控制类策略，能压过系统的默认路由
        SEL setPriority = NSSelectorFromString(@"setPriority:");
        if ([session respondsToSelector:setPriority]) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(session, setPriority, 1);
        }
        gPolicySession = session;
        gPolicyNote = nil;
        return session;
    } @catch (__unused NSException *e) {
        gPolicyNote = @"创建网络策略会话时抛出异常";
        return nil;
    }
}

// bundleID → .app 内主可执行文件路径。只在「按 bundleID 取 UUID 失败」时才用，
// 5 分钟内复用同一份扫描结果（这条路径只在列表变化时走，不在心跳里）。
static NSDictionary<NSString *, NSString *> *TBAppExecutableMap(void) {
    static NSDictionary *map = nil;
    static CFAbsoluteTime builtAt = 0;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (map && (now - builtAt) < 300.0) return map;

    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        NSString *root = @"/var/containers/Bundle/Application";
        NSArray *subdirs = [fm contentsOfDirectoryAtPath:root error:nil];
        for (NSString *sub in subdirs) {
            @autoreleasepool {
                NSString *dir = [root stringByAppendingPathComponent:sub];
                NSArray *items = [fm contentsOfDirectoryAtPath:dir error:nil];
                for (NSString *item in items) {
                    if (![[item pathExtension] isEqualToString:@"app"]) continue;
                    NSString *appPath = [dir stringByAppendingPathComponent:item];
                    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                                          [appPath stringByAppendingPathComponent:@"Info.plist"]];
                    if (![info isKindOfClass:[NSDictionary class]]) continue;

                    NSString *bundleID = info[@"CFBundleIdentifier"];
                    NSString *exe = info[@"CFBundleExecutable"];
                    if (![bundleID isKindOfClass:[NSString class]] || !bundleID.length) continue;
                    if (![exe isKindOfClass:[NSString class]] || !exe.length) continue;

                    result[bundleID] = [appPath stringByAppendingPathComponent:exe];
                }
            }
        }
    } @catch (__unused NSException *e) {}

    map = result;
    builtAt = now;
    return map;
}

// 取这个 App 所有可执行文件的 UUID（主 App + 扩展）。
// NECP 是靠「有效 App 的 UUID」认进程的，所以必须先拿到 UUID。
static NSArray *TBPolicyUUIDsForBundle(NSString *bundleID) {
    if (bundleID.length == 0) return nil;

    Class infoCls = NSClassFromString(@"NEProcessInfo");
    if (!infoCls) return nil;

    SEL byBundle = NSSelectorFromString(@"copyUUIDsForBundleID:uid:");
    if ([infoCls respondsToSelector:byBundle]) {
        @try {
            NSArray *uuids = ((id (*)(id, SEL, id, unsigned int))objc_msgSend)(infoCls, byBundle, bundleID, 0);
            if ([uuids isKindOfClass:[NSArray class]] && uuids.count) return uuids;
        } @catch (__unused NSException *e) {}
    }

    NSString *path = TBAppExecutableMap()[bundleID];
    SEL byPath = NSSelectorFromString(@"copyUUIDsForExecutable:");
    if (path.length && [infoCls respondsToSelector:byPath]) {
        @try {
            NSArray *uuids = ((id (*)(id, SEL, id))objc_msgSend)(infoCls, byPath, path);
            if ([uuids isKindOfClass:[NSArray class]] && uuids.count) return uuids;
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

// 把「要封锁的 App 列表」整份写进内核：先清空，再按列表重建，最后一次 apply。
// 只有列表真的变了才会被调用（见 TBSyncPolicies），所以重建的代价可以接受。
static BOOL TBApplyBlockedApps(NSArray<NSString *> *bundleIDs,
                               NSInteger *appliedCount,
                               NSString **noteOut) {
    id session = TBPolicySessionCreate();
    if (!session) {
        if (noteOut) *noteOut = gPolicyNote ?: @"网络策略不可用";
        if (appliedCount) *appliedCount = 0;
        return NO;
    }

    Class policyCls = NSClassFromString(@"NEPolicy");
    Class resultCls = NSClassFromString(@"NEPolicyResult");
    Class condCls   = NSClassFromString(@"NEPolicyCondition");
    Class routeCls  = NSClassFromString(@"NEPolicyRouteRule");
    if (!policyCls || !resultCls || !condCls || !routeCls) {
        gPolicyNote = @"NetworkExtension 里缺少 NEPolicy 相关类";
        if (noteOut) *noteOut = gPolicyNote;
        if (appliedCount) *appliedCount = 0;
        return NO;
    }

    // 结果 = 「蜂窝拒绝 + Wi-Fi 拒绝」。两条都 deny，等于没有可用路由。
    id result = nil;
    @try {
        SEL ruleSel = NSSelectorFromString(@"routeRuleWithAction:forType:");
        id cellular = ((id (*)(id, SEL, NSInteger, NSInteger))objc_msgSend)
                      (routeCls, ruleSel, TB_ROUTE_DENY, TB_ROUTE_CELLULAR);
        id wifi = ((id (*)(id, SEL, NSInteger, NSInteger))objc_msgSend)
                  (routeCls, ruleSel, TB_ROUTE_DENY, TB_ROUTE_WIFI);
        NSMutableArray *rules = [NSMutableArray array];
        if (cellular) [rules addObject:cellular];
        if (wifi) [rules addObject:wifi];
        if (rules.count == 2) {
            SEL resSel = NSSelectorFromString(@"routeRules:");
            result = ((id (*)(id, SEL, id))objc_msgSend)(resultCls, resSel, rules);
        }
    } @catch (__unused NSException *e) {
        result = nil;
    }

    if (!result) {
        gPolicyNote = @"构造「拒绝联网」规则失败";
        if (noteOut) *noteOut = gPolicyNote;
        if (appliedCount) *appliedCount = 0;
        return NO;
    }

    // 清空前记一下原本有没有策略：决定「空列表」时要不要真的 apply
    NSInteger before = 0;
    @try {
        id local = [session valueForKey:@"policies"];
        if ([local isKindOfClass:[NSDictionary class]]) before = (NSInteger)[(NSDictionary *)local count];
    } @catch (__unused NSException *e) {}

    @try {
        SEL clearSel = NSSelectorFromString(@"removeAllPolicies");
        if ([session respondsToSelector:clearSel]) {
            ((BOOL (*)(id, SEL))objc_msgSend)(session, clearSel);
        }
    } @catch (__unused NSException *e) {}

    NSInteger added = 0;
    NSMutableArray<NSString *> *missing = [NSMutableArray array];

    for (NSString *bundleID in bundleIDs) {
        @autoreleasepool {
            if (bundleID.length == 0) continue;

            NSArray *uuids = TBPolicyUUIDsForBundle(bundleID);
            if (uuids.count == 0) {
                [missing addObject:bundleID];
                continue;
            }

            BOOL any = NO;
            for (id uuid in uuids) {
                id cond = nil;
                @try {
                    SEL condSel = NSSelectorFromString(@"effectiveApplication:");
                    cond = ((id (*)(id, SEL, id))objc_msgSend)(condCls, condSel, uuid);
                    // accountIdentifier 只是个标签（用来认领/排查），有就写，没有也不影响匹配
                    if (cond) {
                        SEL setAcc = NSSelectorFromString(@"setAccountIdentifier:");
                        if ([cond respondsToSelector:setAcc]) {
                            ((void (*)(id, SEL, id))objc_msgSend)(cond, setAcc, bundleID);
                        }
                    }
                } @catch (__unused NSException *e) {
                    cond = nil;
                }
                if (!cond) continue;

                id policy = nil;
                @try {
                    policy = [[policyCls alloc] initWithOrder:TB_POLICY_ORDER
                                                       result:result
                                                   conditions:@[ cond ]];
                } @catch (__unused NSException *e) {
                    policy = nil;
                }
                if (!policy) continue;

                @try {
                    SEL addSel = NSSelectorFromString(@"addPolicy:");
                    ((NSUInteger (*)(id, SEL, id))objc_msgSend)(session, addSel, policy);
                    any = YES;
                } @catch (__unused NSException *e) {}
            }
            if (any) added++;
        }
    }

    // apply 的返回值类型按实际签名来读：不同版本这里可能是 BOOL，也可能是 void。
    // 返回 void 时只要没抛异常就算成功（这是唯一能安全判断的方式）。
    BOOL applied = NO;
    @try {
        SEL applySel = NSSelectorFromString(@"apply");
        NSMethodSignature *sig = [session methodSignatureForSelector:applySel];
        const char *ret = sig ? [sig methodReturnType] : NULL;
        if (ret && ret[0] == 'v') {
            ((void (*)(id, SEL))objc_msgSend)(session, applySel);
            applied = YES;
        } else {
            applied = ((BOOL (*)(id, SEL))objc_msgSend)(session, applySel);
        }
    } @catch (__unused NSException *e) {
        applied = NO;
    }

    // 空列表 + 本来就没有策略：没什么可提交的，不必因为 apply 的返回值
    // （不同版本不一样）误报「写入失败」。
    if (!applied && bundleIDs.count == 0 && before == 0) applied = YES;

    if (!applied) {
        gPolicyNote = @"系统拒绝写入网络策略（tbnetd 没有 necp.policies 权限）";
        if (noteOut) *noteOut = gPolicyNote;
        if (appliedCount) *appliedCount = 0;
        return NO;
    }

    gPolicyNote = nil;
    gPolicyAppliedAt = CFAbsoluteTimeGetCurrent();
    if (appliedCount) *appliedCount = added;
    if (noteOut) {
        if (missing.count) {
            *noteOut = [NSString stringWithFormat:@"已封锁 %ld 个；%lu 个找不到可执行文件（可能已卸载）",
                        (long)added, (unsigned long)missing.count];
        } else {
            *noteOut = nil;      // 正常：由调用方写「已同步」
        }
    }
    return YES;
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

// ---------------------------------------------------------------------------
// 温控（发热降频 / 降亮度）—— 1.7.0
//
// 真正干活的是 iOS16ToolboxThermal.dylib（只注入 thermalmonitord）：
// 它在温控服务里把「降亮度表」抹平、把降温动作变成空函数。
// 但 dylib 只在进程启动时加载一次，所以开关一变必须让温控服务重启，
// 新状态才会生效 —— 这件事只能由 root 的本服务来做（设置进程没这个权限）。
//
// 用 SIGTERM 而不是 launchctl：不依赖二进制路径，也不会留下 launchd 的状态。
// 这个守护进程是 KeepAlive 的，被信号杀掉后 launchd 会立刻重新拉起，
// 重新拉起时才轮到 ElleKit 注入新 dylib、dylib 再按开关决定装不装 hook。
// 万一没有被拉起，设备只是回到「没有温控服务」的状态（本插件功能失效），
// 重启一次即恢复，不会影响桌面、更不会进安全模式。
// ---------------------------------------------------------------------------
#define TB_KEY_THERMAL @"AntiThermalDim"

static int    gThermalOn   = -1;    // -1 = 还不知道；0/1 = 上一次处理过的开关值
static double gThermalAt   = 0;     // 上一次重启的时间（CFAbsoluteTime，只用于 10 秒防抖比较）
// ★ 1.7.1：上面那个是 CFAbsoluteTime（2001-01-01 起算），不能直接写进状态文件 ——
//   诊断页按 Unix 时间解释它，1.7.0 里就显示成了「1995-11-30 21:08:20」。
//   防抖比较必须继续用它（单调、不受用户改系统时间影响），
//   所以另存一个 Unix 时间专门给状态文件用。
static double gThermalAtUnix = 0;   // 上一次重启的时间（Unix 秒，写进状态文件）
static int    gThermalKick = 0;     // 重启过多少次（诊断用）

static BOOL TBReadThermalPref(void) {
    // 先问 cfprefsd（拿 mobile 用户的域）：设置页刚拨完开关时，
    // 值一定已经在 cfprefsd 手里，而 plist 文件可能还没落盘。
    // 顺序反过来的话会出现「开关变了、服务读到的还是旧值」，功能就不生效。
    @try {
        CFPropertyListRef raw = CFPreferencesCopyValue(CFSTR("AntiThermalDim"),
                                                       (__bridge CFStringRef)TB_DOMAIN_STR,
                                                       CFSTR("mobile"),
                                                       kCFPreferencesAnyHost);
        if (raw) {
            id object = (__bridge_transfer id)raw;
            if ([object isKindOfClass:[NSNumber class]]) return [object boolValue];
        }
    } @catch (__unused NSException *e) {}

    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"];
        if ([prefs isKindOfClass:[NSDictionary class]]) {
            id value = prefs[TB_KEY_THERMAL];
            if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
        }
    } @catch (__unused NSException *e) {}

    return NO;
}

// 按进程名找 pid。p_comm 最长 16 字节，"thermalmonitord" 正好 15 个字符。
static pid_t TBFindProcess(const char *name) {
    if (!name) return -1;
    int mib[4] = { CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0 };
    size_t size = 0;
    if (sysctl(mib, 4, NULL, &size, NULL, 0) != 0 || size == 0) return -1;

    struct kinfo_proc *procs = (struct kinfo_proc *)malloc(size);
    if (!procs) return -1;

    pid_t found = -1;
    if (sysctl(mib, 4, procs, &size, NULL, 0) == 0) {
        int count = (int)(size / sizeof(struct kinfo_proc));
        for (int i = 0; i < count; i++) {
            if (strcmp(procs[i].kp_proc.p_comm, name) == 0) {
                found = procs[i].kp_proc.p_pid;
                break;
            }
        }
    }
    free(procs);
    return found;
}

static BOOL TBRestartThermalDaemon(void) {
    pid_t pid = TBFindProcess("thermalmonitord");
    if (pid <= 0) return NO;
    if (kill(pid, SIGTERM) != 0) return NO;
    gThermalAt = CFAbsoluteTimeGetCurrent();
    gThermalAtUnix = [[NSDate date] timeIntervalSince1970];
    gThermalKick++;
    return YES;
}

// 只在「开关值和上一次处理过的不一样」时才重启温控服务。
// 10 秒防抖：设置页拨开关会连发几条通知，不要连着重启守护进程。
static void TBSyncThermal(BOOL force) {
    BOOL want = TBReadThermalPref();
    int wantInt = want ? 1 : 0;
    if (!force && gThermalOn == wantInt) return;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gThermalOn != -1 && (now - gThermalAt) < 10.0) return;

    gThermalOn = wantInt;
    TBRestartThermalDaemon();
}

static void TBWriteStatus(NSInteger blocked, BOOL ok, NSString *note) {
    @try {
        // 1.6.6：只写真正有意义的字段。
        // 以前的 allowed / logrelay / containers / safarilogs 现在永远是 0：
        //   · allowed 是 1.6.1 那套「按 App 放行」留下的，NECP 改造后没有对应概念；
        //   · 后三个是「扫容器转发 Safari 日志」的计数，已证实本机永远扫到 0 个容器。
        // 一直显示 0 会让人以为是坏了，所以不再写进状态。
        NSDictionary *status = @{
            @"updated":  @([[NSDate date] timeIntervalSince1970]),
            @"blocked":  @(blocked),
            @"ok":       ok ? @YES : @NO,
            @"note":     note.length ? note : @"",
            // 1.7.0：温控开关当前值 + 重启过温控服务几次 + 上次重启时间。
            // 诊断页靠它判断「开关变了但服务没被重启」这种情况。
            // 1.7.1：thermalAt 必须写 Unix 时间（用 gThermalAtUnix），
            //        写 gThermalAt 会在诊断页显示成 1995 年。
            @"thermal":     @(gThermalOn == 1 ? 1 : 0),
            @"thermalKick": @(gThermalKick),
            @"thermalAt":   @(gThermalAtUnix)
        };
        [status writeToFile:TB_STATUS_PATH atomically:YES];
        // 这条文件是给「设置」进程读的，权限必须是 mobile 可读。
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0644}
                                         ofItemAtPath:TB_STATUS_PATH
                                                error:nil];
    } @catch (__unused NSException *e) {}
}

// 把「当前列表」同步到内核。
//
// 列表没变就什么都不做 —— NECP 的 apply 是系统调用，没必要每 30 秒来一次。
// 变了就整份重建（先 removeAllPolicies 再按列表加），比逐个做差集简单，
// 也不会留下「删了一半」的中间状态。
static void TBSyncPolicies(NSMutableSet<NSString *> *applied) {
    NSArray<NSString *> *wanted = TBReadBlockedList();
    NSSet<NSString *> *wantedSet = [NSSet setWithArray:wanted];

    // 列表没变就跳过 —— 但每 10 分钟强制重建一次：
    // App 更新后主可执行文件的 UUID 会变，旧策略就匹配不上了（等于悄悄放行），
    // 重建一次即可跟上。列表为空时不需要，直接跳过。
    BOOL stale = (wantedSet.count > 0 &&
                  (CFAbsoluteTimeGetCurrent() - gPolicyAppliedAt) > 600.0);
    if (gPoliciesReady && !stale && [wantedSet isEqualToSet:applied]) return;

    NSInteger count = 0;
    NSString *note = nil;
    BOOL ok = TBApplyBlockedApps(wanted, &count, &note);

    gPoliciesReady = ok;
    if (ok) {
        [applied removeAllObjects];
        [applied addObjectsFromArray:wanted];
    }

    TBWriteStatus(count, ok, note ?: (ok ? @"已同步" : @"网络策略不可用"));
}

// ---------------------------------------------------------------------------
// 工作日（含调休）闹钟 —— 节假日数据
//
// 桌面（SpringBoard）负责按数据维护闹钟，但它不该做「可能长时间阻塞的
// 网络请求」；本服务是常驻 root 守护，顺带把数据取回来。
//
// 1.6.1 起数据源在设置里可选（4 个预置镜像 + 自定义地址），这里跟着走：
//   · 先用设置里选的那个源，取不到再依次退到其它预置镜像；
//   · 合并写回（不覆盖）：11、12 月会连明年的数据一起取，两次写入不能互相冲掉；
//   · 顺手存一份 names（节日名），只给设置页显示，桌面不读它。
//
// 缓存格式（桌面与设置页都读这一份）：
//   { year: 2026, updated: 时间戳, count: 39,
//     days:  { "2026-01-01": 1(休息) / 0(上班调休) },
//     names: { "2026-01-01": "元旦" } }
// 全失败就继续用上一次的缓存 —— 没有数据时桌面按「周一到周五」兜底，
// 功能不会因此停摆。
// ---------------------------------------------------------------------------
#define TB_WORKDAY_PREF   @"WorkdayAlarm"
#define TB_HOLIDAY_SOURCE @"HolidaySource"
#define TB_HOLIDAY_CUSTOM @"HolidayCustomURL"
#define TB_HOLIDAY_PATH   @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.holidays.plist"
#define TB_PREFS_PATH     @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"
// 拿不到新数据时也要让桌面按（可能已经变了的）日期重算一次
#define TB_WORKDAY_SYNC_STR "com.zengyong.ios16toolbox/workdaysync"

static BOOL TBWorkdayPrefOn(void) {
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:TB_PREFS_PATH];
        id value = [prefs isKindOfClass:[NSDictionary class]] ? prefs[TB_WORKDAY_PREF] : nil;
        if ([value isKindOfClass:[NSNumber class]]) return [value boolValue];
        if ([value isKindOfClass:[NSString class]]) {
            NSString *s = [(NSString *)value lowercaseString];
            return [s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"];
        }
    } @catch (__unused NSException *e) {}
    return NO;
}

static NSInteger TBCurrentYearCN(void) {
    @try {
        NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        NSTimeZone *tz = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        if (tz) cal.timeZone = tz;
        return [cal component:NSCalendarUnitYear fromDate:[NSDate date]];
    } @catch (__unused NSException *e) {
        return 0;
    }
}

static NSInteger TBCurrentMonthCN(void) {
    @try {
        NSCalendar *cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        NSTimeZone *tz = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        if (tz) cal.timeZone = tz;
        return [cal component:NSCalendarUnitMonth fromDate:[NSDate date]];
    } @catch (__unused NSException *e) {
        return 0;
    }
}

// 以 root 身份读 mobile 的偏好：直接读文件最稳（CFPreferences 会读成 root 自己的域）。
static NSString *TBWorkdayPrefString(NSString *key) {
    if (key.length == 0) return nil;
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:TB_PREFS_PATH];
        id value = [prefs isKindOfClass:[NSDictionary class]] ? prefs[key] : nil;
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}

// 预置镜像：编号 → 地址模板（%ld = 年份）。和设置页里那份必须保持一致。
static NSString *TBHolidayTemplate(NSString *source) {
    if ([source isEqualToString:@"fastly"]) {
        return @"https://fastly.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%ld.json";
    }
    if ([source isEqualToString:@"gcore"]) {
        return @"https://gcore.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%ld.json";
    }
    if ([source isEqualToString:@"github"]) {
        return @"https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/%ld.json";
    }
    if ([source isEqualToString:@"custom"]) return nil;      // 自定义走 CustomURL
    return @"https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%ld.json";
}

// 这一年的候选地址：设置里选的排第一，其余镜像兜底。任何一个能取到就够。
static NSArray<NSString *> *TBHolidayURLList(NSInteger year) {
    NSMutableArray *urls = [NSMutableArray array];

    NSString *source = TBWorkdayPrefString(TB_HOLIDAY_SOURCE);
    NSString *custom = TBWorkdayPrefString(TB_HOLIDAY_CUSTOM);

    if ([source isEqualToString:@"custom"] && custom.length) {
        NSString *url = custom;
        if ([url containsString:@"{year}"]) {
            url = [url stringByReplacingOccurrencesOfString:@"{year}"
                                                 withString:[NSString stringWithFormat:@"%ld", (long)year]];
        }
        url = [url stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (url.length) [urls addObject:url];
    }

    NSArray *order = @[ source.length ? source : @"jsdelivr",
                        @"jsdelivr", @"fastly", @"gcore", @"github" ];
    NSMutableSet *seen = [NSMutableSet set];
    for (NSString *ident in order) {
        if (![ident isKindOfClass:[NSString class]] || ident.length == 0) continue;
        if ([seen containsObject:ident]) continue;
        [seen addObject:ident];

        NSString *tpl = TBHolidayTemplate(ident);
        if (!tpl.length) continue;
        NSString *url = nil;
        @try {
            url = [NSString stringWithFormat:tpl, (long)year];
        } @catch (__unused NSException *e) {
            url = nil;
        }
        if (url.length && ![urls containsObject:url]) [urls addObject:url];
    }
    return urls;
}

static NSInteger TBHolidayCachedYear(void) {
    @try {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:TB_HOLIDAY_PATH];
        id y = [d isKindOfClass:[NSDictionary class]] ? d[@"year"] : nil;
        if ([y isKindOfClass:[NSNumber class]]) return [y integerValue];
    } @catch (__unused NSException *e) {}
    return 0;
}

// 同步 GET（调用方必须在后台线程）。超时自己控制，不依赖默认的 60 秒。
static NSData *TBHTTPGet(NSString *urlString, NSTimeInterval timeout) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = timeout;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:@"iOS16Toolbox" forHTTPHeaderField:@"User-Agent"];

    __block NSData *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [[NSURLSession sharedSession]
        dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            if ([data isKindOfClass:[NSData class]] && data.length > 0) result = data;
            dispatch_semaphore_signal(sem);
        }];
    [task resume];
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                               (int64_t)((timeout + 5.0) * NSEC_PER_SEC)));
    return result;
}

// 解析。任何一步不符合预期就返回 nil，绝不写入半份数据。
// 兼容两种常见写法：
//   { "year": 2026, "days": [ {"date":"2026-01-01","isOffDay":true}, … ] }   ← holiday-cn
//   { "days": { "2026-01-01": true, … } }                                     ← 手写的接口
static NSDictionary *TBHolidayParse(NSData *data, NSInteger year) {
    if (![data isKindOfClass:[NSData class]] || data.length == 0) return nil;

    id json = nil;
    @try {
        json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
    } @catch (__unused NSException *e) {
        return nil;
    }
    if (![json isKindOfClass:[NSDictionary class]]) return nil;

    id rawDays = json[@"days"];
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSMutableDictionary *names = [NSMutableDictionary dictionary];

    if ([rawDays isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)rawDays) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSString *date = item[@"date"];
            id offDay = item[@"isOffDay"];
            if (![date isKindOfClass:[NSString class]] || date.length != 10) continue;
            if (![offDay isKindOfClass:[NSNumber class]]) continue;
            map[date] = [offDay boolValue] ? @1 : @0;
            id name = item[@"name"];
            if ([name isKindOfClass:[NSString class]] && [(NSString *)name length]) {
                names[date] = name;
            }
        }
    } else if ([rawDays isKindOfClass:[NSDictionary class]]) {
        for (id key in (NSDictionary *)rawDays) {
            if (![key isKindOfClass:[NSString class]] || [(NSString *)key length] != 10) continue;
            id value = ((NSDictionary *)rawDays)[key];
            if ([value isKindOfClass:[NSNumber class]]) {
                map[key] = [value boolValue] ? @1 : @0;
            } else if ([value isKindOfClass:[NSDictionary class]]) {
                id offDay = ((NSDictionary *)value)[@"isOffDay"];
                if ([offDay isKindOfClass:[NSNumber class]]) {
                    map[key] = [offDay boolValue] ? @1 : @0;
                }
            }
        }
    }

    if (map.count == 0) return nil;

    // 只认「确实包含这一年」的数据：防止某个接口回一份别的年份的东西。
    NSString *prefix = [NSString stringWithFormat:@"%04ld-", (long)year];
    BOOL matched = NO;
    for (NSString *key in map) {
        if ([key hasPrefix:prefix]) { matched = YES; break; }
    }
    if (!matched) return nil;

    return @{ @"days": map, @"names": names };
}

// 合并落盘。读旧文件 → 合并 → 一次性写回；任何一步失败都不动旧文件。
static BOOL TBHolidayMergeSave(NSDictionary *parsed, NSInteger year) {
    if (![parsed isKindOfClass:[NSDictionary class]]) return NO;

    NSMutableDictionary *days = [NSMutableDictionary dictionary];
    NSMutableDictionary *names = [NSMutableDictionary dictionary];
    @try {
        NSDictionary *old = [NSDictionary dictionaryWithContentsOfFile:TB_HOLIDAY_PATH];
        if ([old isKindOfClass:[NSDictionary class]]) {
            id oldDays = old[@"days"];
            if ([oldDays isKindOfClass:[NSDictionary class]]) {
                [days addEntriesFromDictionary:oldDays];
            }
            id oldNames = old[@"names"];
            if ([oldNames isKindOfClass:[NSDictionary class]]) {
                [names addEntriesFromDictionary:oldNames];
            }
        }
    } @catch (__unused NSException *e) {}

    id newDays = parsed[@"days"];
    if (![newDays isKindOfClass:[NSDictionary class]]) return NO;
    [days addEntriesFromDictionary:newDays];

    id newNames = parsed[@"names"];
    if ([newNames isKindOfClass:[NSDictionary class]]) {
        [names addEntriesFromDictionary:newNames];
    }

    if (days.count == 0) return NO;

    @try {
        // year 字段只用来判断「今年到底有没有数据」，决定多久重试一次：
        // 只要表里确实有今年的日期就算有，否则记成这次取到的年份（明年），
        // 于是仍然按 6 小时重试，不会因为存了明年的数据就误以为今年齐了。
        NSInteger currentYear = TBCurrentYearCN();
        NSString *prefix = [NSString stringWithFormat:@"%04ld-", (long)currentYear];
        BOOL hasCurrentYear = NO;
        for (NSString *key in days) {
            if ([key hasPrefix:prefix]) { hasCurrentYear = YES; break; }
        }

        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        out[@"year"] = @(hasCurrentYear ? currentYear : year);
        out[@"updated"] = @([[NSDate date] timeIntervalSince1970]);
        out[@"count"] = @(days.count);
        out[@"days"] = days;
        if (names.count) out[@"names"] = names;

        BOOL ok = [out writeToFile:TB_HOLIDAY_PATH atomically:YES];
        if (ok) chmod(TB_HOLIDAY_PATH.UTF8String, 0644);
        return ok;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static void TBWorkdayRefreshIfNeeded(BOOL force) {
    static double lastTry = 0;
    static BOOL fetching = NO;

    if (fetching) return;
    if (!TBWorkdayPrefOn()) return;

    NSInteger year = TBCurrentYearCN();
    if (year <= 0) return;

    // 已经有今年数据：7 天后再看一眼（国务院可能年中补发通知）；
    // 还没有：每 6 小时试一次，别因为一次断网就永远不重试。
    BOOL haveThisYear = (TBHolidayCachedYear() == year);
    double now = CFAbsoluteTimeGetCurrent();
    double interval = haveThisYear ? (7.0 * 86400.0) : (6.0 * 3600.0);
    if (!force && lastTry > 0 && (now - lastTry) < interval) return;

    lastTry = now;
    fetching = YES;

    NSInteger month = TBCurrentMonthCN();

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            // 11、12 月顺手把明年的也取回来：未来 7 天的窗口会跨年，
            // 元旦那几天没有明年的数据就会被当成普通工作日。
            NSMutableArray *years = [NSMutableArray arrayWithObject:@(year)];
            if (month >= 11) [years addObject:@(year + 1)];

            BOOL gotThisYear = NO;
            BOOL gotAny = NO;

            for (NSNumber *item in years) {
                NSInteger targetYear = [item integerValue];
                for (NSString *url in TBHolidayURLList(targetYear)) {
                    NSData *data = TBHTTPGet(url, 15.0);
                    if (!data) continue;

                    NSDictionary *parsed = TBHolidayParse(data, targetYear);
                    if (!parsed) continue;

                    if (TBHolidayMergeSave(parsed, year)) {
                        gotAny = YES;
                        if (targetYear == year) gotThisYear = YES;
                        NSLog(@"[tbnetd] holiday %ld updated via %@", (long)targetYear, url);
                        break;
                    }
                }
            }

            if (!gotAny) {
                NSLog(@"[tbnetd] holiday data unavailable, keep previous cache");
            } else if (gotThisYear) {
                // 让桌面立刻用新数据重算一次，不用等 30 分钟心跳。
                CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                     CFSTR(TB_WORKDAY_SYNC_STR),
                                                     NULL, NULL, true);
            }
            fetching = NO;
        }
    });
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
    // 1.7.0：温控开关变了 → 重启温控服务，让它按新状态重新加载 dylib。
    TBSyncThermal(NO);
    // 工作日闹钟刚打开时立刻取一次数据，不用等 6 小时的重试窗口。
    TBWorkdayRefreshIfNeeded(YES);
}

int main(int argc, char *argv[]) {
    @autoreleasepool {
        // 卸载前用：把当前封锁过的 App 全部恢复联网。
        // 这一步必须做 —— 策略是写进系统（CommCenter）的，
        // 插件删掉了策略还在，用户就没有界面可以解开了。
        if (argc > 1 && strcmp(argv[1], "--allow-all") == 0) {
            // 清空本会话里的策略。策略是挂在会话上的，本进程一退出就彻底没了；
            // 这一步只是让「还在跑的那个 tbnetd」也能立刻放行。
            NSInteger applied = 0;
            NSString *note = nil;
            BOOL ok = TBApplyBlockedApps(@[], &applied, &note);
            NSLog(@"[tbnetd] allow-all: ok=%d note=%@", ok, note ?: @"");
            return 0;
        }

        NSMutableSet<NSString *> *applied = [NSMutableSet set];

        // 启动时先按已保存的列表应用一遍：重启后策略依然生效。
        TBSyncPolicies(applied);

        // 跨沙盒状态：先把当前开关推给 Safari（它读不到偏好文件）。
        TBPublishToolboxState();

        // 1.7.0：温控。启动时对齐一次：开关开着就把温控服务重启一次 ——
        // 开机时守护进程可能比越狱注入环境更早就起来了，那一轮 dylib 没被加载，
        // 重启一次才能保证接管。关着就完全不动系统服务。
        gThermalOn = TBReadThermalPref() ? 1 : 0;
        if (gThermalOn == 1) TBRestartThermalDaemon();

        // 策略接口是否可用，直接写在状态里 —— 用户/我们都不用猜。
        BOOL available = (TBPolicySessionCreate() != nil);
        TBWriteStatus(applied.count, available,
                      available ? @"后台服务已就绪"
                                : (gPolicyNote ?: @"网络策略不可用"));

        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        (__bridge const void *)applied,
                                        TBOnChanged,
                                        CFSTR(TB_CHANGED_STR),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        // 日志转发：把 Safari 写在自己沙盒 tmp 里的日志搬到共享路径。
        //
        // ★ 1.4.0：原来是单独的 3 秒定时器，每次都要遍历 /var/mobile/Containers
        //   下几百个 App 目录、逐个 stat 一次 —— 一天 28800 次全量扫描，只为了一
        //   份诊断日志。现在合并到下面的 30 秒心跳里（心跳本来就要跑），
        //   少一个定时器、少 10 倍 I/O；日志最多晚 30 秒出现，对排查没有影响。
        TBRelaySafariLogs();

        // 工作日闹钟：启动时补一次数据（开关关着就什么都不做）。
        TBWorkdayRefreshIfNeeded(NO);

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
                TBSyncThermal(NO);         // 开关通知丢了的兜底：30 秒内也会对齐
                TBWorkdayRefreshIfNeeded(NO);   // 数据过期才真的联网
                TBWriteStatus(applied.count, gPoliciesReady,
                              gPoliciesReady ? @"心跳" : (gPolicyNote ?: @"网络策略不可用"));
            });
        CFRunLoopAddTimer(CFRunLoopGetCurrent(), timer, kCFRunLoopDefaultMode);

        CFRunLoopRun();   // 常驻，直到 launchd 让我们退出
    }
    return 0;
}
