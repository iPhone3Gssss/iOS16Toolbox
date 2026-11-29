//
//  Toolbox.m
//
//  设计原则（非常重要）：
//  1. 任何 hook 前都先校验 类 / 方法 / 返回值类型 / 参数个数，不符合就不 hook，
//     宁可功能不生效，也绝不因为 selector 不存在而在 SpringBoard 里崩溃。
//  2. 所有可能抛异常的 KVC / 私有 API 调用全部包 @try。
//  3. 偏好读取失败一律当作「关闭」，不会导致注销循环。
//

#import "Toolbox.h"
#import "TBState.h"

#include <notify.h>
#include <string.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <time.h>

// Safari 拦到一次补全时发给桌面的 Darwin 通知（见文件后部 TBNoteSafariBlocked）
#define TB_SAFARI_HIT @"com.zengyong.ios16toolbox/safarihit"
// Safari 把「能不能读到开关、走哪条通道」也通过通知名报给桌面（它写不了盘）
#define TB_SAFARI_DIAG_PREFIX @"com.zengyong.ios16toolbox/safaridiag/"
// 探针：往返一次，「有没有回应」就是「Safari 进程到底有没有加载插件」的铁证。
#define TB_SAFARI_PROBE   @"com.zengyong.ios16toolbox/probe"
#define TB_SAFARI_ALIVE   @"com.zengyong.ios16toolbox/alive"
#define TB_SAFARI_HOOKSP  @"com.zengyong.ios16toolbox/hooks/"
// 1.2.3：分层接管数（Safari 写不了盘，「哪一层装到了什么」只能靠通知带出来）
#define TB_SAFARI_LAYERP  @"com.zengyong.ios16toolbox/layer/"
// 设置页「重启 Safari」→ tbnetd 以 root 身份结束 MobileSafari（装完插件必须重启它）
#define TB_RELAUNCH_SAFARI @"com.zengyong.ios16toolbox/relaunchsafari"

#pragma mark - 进程判定

NSString *TBProcessName(void) {
    static NSString *cached = nil;
    if (cached) return cached;
    @try {
        NSString *name = [[NSProcessInfo processInfo] processName];
        cached = name.length ? name : @"unknown";
    } @catch (__unused NSException *e) {
        cached = @"unknown";
    }
    return cached;
}

BOOL TBIsSpringBoard(void) {
    static int cached = -1;
    if (cached >= 0) return cached == 1;
    NSString *name = [[NSProcessInfo processInfo] processName];
    cached = [name isEqualToString:@"SpringBoard"] ? 1 : 0;
    return cached == 1;
}

BOOL TBIsPreferences(void) {
    static int cached = -1;
    if (cached >= 0) return cached == 1;
    NSString *name = [[NSProcessInfo processInfo] processName];
    cached = [name isEqualToString:@"Preferences"] ? 1 : 0;
    return cached == 1;
}

BOOL TBIsSafari(void) {
    static int cached = -1;
    if (cached >= 0) return cached == 1;
    cached = 0;
    @try {
        // 两条独立判据，任一成立就算。
        // 1.2.1 只看了进程名：一旦 NSProcessInfo 在某个进程里返回的是显示名
        // （Safari 而不是 MobileSafari），整条 Safari 链路会被整体跳过，
        // 表现和「没注入」完全一样 —— 这是上一轮最难分辨的一种情况。
        NSString *name = [[NSProcessInfo processInfo] processName];
        if ([name isEqualToString:@"MobileSafari"] ||
            [name isEqualToString:@"SafariViewService"]) {
            cached = 1;
        } else {
            NSString *bundle = [[NSBundle mainBundle] bundleIdentifier];
            if ([bundle isEqualToString:@"com.apple.mobilesafari"] ||
                [bundle isEqualToString:@"com.apple.SafariViewService"]) {
                cached = 1;
            }
        }
    } @catch (__unused NSException *e) {
        cached = 0;
    }
    return cached == 1;
}

#pragma mark - 诊断日志

// 所有进程共用的文本日志。为什么要文件而不是 NSLog：
// NSLog 只能在连着电脑时看，用户自己看不到；而这一套的目的就是让用户
// 在设置里直接看到「哪个进程装了什么、哪个方法真的被调用了」，
// 然后一键复制/分享出来。
//
// 路径分两份：
//   · 主日志：桌面 / 设置 / 后台服务直接写；
//   · Safari 日志：Safari 是沙盒进程，写不了主日志 —— 先试主日志，
//     失败就写自己 tmp 目录里的 iOS16Toolbox.safari.log，
//     由 root 的 tbnetd 转发到 ...safari.log，设置页才读得到。
NSString *TBLogPath(void) {
    return @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.log";
}

NSString *TBSafariRelayLogPath(void) {
    return @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.safari.log";
}

static NSString *const kTBLogFallbackName = @"iOS16Toolbox.safari.log";
static const unsigned long long kTBLogLimit = 256 * 1024;

// 递归锁：日志函数会因为「写失败要不要换路径」这类判断层层调用，
// 普通 NSLock 在极端情况下会把自己锁死。
static NSRecursiveLock *TBLogLock(void) {
    static NSRecursiveLock *lock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lock = [[NSRecursiveLock alloc] init]; });
    return lock;
}

static NSString *gTBLogActualPath = nil;   // 本进程实际写到哪个文件
static BOOL gTBLogGiveUp = NO;             // 两条路都写不进去
static unsigned long long gTBLogBytes = 0;

static NSString *TBLogStamp(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    struct tm tmv;
    localtime_r(&tv.tv_sec, &tmv);
    return [NSString stringWithFormat:@"%02d:%02d:%02d.%03d",
            tmv.tm_hour, tmv.tm_min, tmv.tm_sec, (int)(tv.tv_usec / 1000)];
}

// 追加写。失败返回 NO（沙盒拒绝、磁盘满等），调用方负责换路径或放弃。
static BOOL TBLogAppend(NSString *path, NSData *data) {
    if (path.length == 0 || data.length == 0) return NO;
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        NSDictionary *attr = @{ NSFilePosixPermissions: @0644 };
        if (![fm createFileAtPath:path contents:data attributes:attr]) return NO;
        return YES;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) return NO;
    BOOL ok = NO;
    @try {
        [handle seekToEndOfFile];
        [handle writeData:data];
        ok = YES;
    } @catch (__unused NSException *e) {
        ok = NO;
    }
    @try { [handle closeFile]; } @catch (__unused NSException *e) {}
    return ok;
}

// 超过上限就把前一半丢掉，只留最近的内容：日志是给用户看的，不能无限长大。
static void TBLogRotateIfNeeded(NSString *path) {
    if (gTBLogBytes < kTBLogLimit) return;
    @try {
        NSData *all = [NSData dataWithContentsOfFile:path];
        if (all.length > kTBLogLimit) {
            NSUInteger keep = kTBLogLimit / 2;
            NSUInteger start = all.length > keep ? all.length - keep : 0;
            const uint8_t *bytes = (const uint8_t *)all.bytes;

            // ★ 1.2.6：从「整行」开始留，绝不按字节硬切。
            //   以前直接 subdata(末尾一半)，切点经常落在一个汉字的多字节序列中间，
            //   于是文件开头就是非法 UTF-8 → 设置页整份日志 UTF-8 解码失败、
            //   退化成 Latin-1 显示 —— 用户看到的就是满屏「æ­¤...」这种乱码。
            NSUInteger lineStart = start;
            while (lineStart < all.length && bytes[lineStart] != '\n') lineStart++;
            if (lineStart < all.length) {
                start = lineStart + 1;                 // 跳过换行，从下一行开头算
            } else {
                // 极端情况：末尾一半里一个换行都没有。退回到「跳过一个字符的续字节」，
                // 至少不会把多字节字符切断。
                start = all.length > keep ? all.length - keep : 0;
                while (start < all.length && (bytes[start] & 0xC0) == 0x80) start++;
            }
            if (start >= all.length) start = 0;        // 保底：宁可留着，不要写空文件

            NSData *tail = [all subdataWithRange:NSMakeRange(start, all.length - start)];
            [tail writeToFile:path atomically:YES];
            gTBLogBytes = tail.length;
        } else {
            gTBLogBytes = all.length;
        }
    } @catch (__unused NSException *e) {}
}

void TBLog(NSString *tag, NSString *format, ...) {
    if (format.length == 0) return;

    NSString *message = nil;
    @try {
        va_list args;
        va_start(args, format);
        message = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
    } @catch (__unused NSException *e) {
        return;
    }
    if (message.length == 0) return;

    NSString *line = [NSString stringWithFormat:@"%@ [%@] %@ | %@\n",
                      TBLogStamp(), TBProcessName(), tag.length ? tag : @"-", message];
    NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
    if (!data) return;

    NSRecursiveLock *lock = TBLogLock();
    [lock lock];
    @try {
        if (gTBLogGiveUp) return;

        if (!gTBLogActualPath) {
            if (TBLogAppend(TBLogPath(), data)) {
                gTBLogActualPath = TBLogPath();
                gTBLogBytes = data.length;
                return;
            }
            // 写不进主日志的进程（沙盒 App）走这条：写到自己的 tmp，等 tbnetd 转发。
            // 1.2.2 起不再要求「认得出是 Safari」才兜底：只要主日志写不进去就兜底。
            // 之前是先判 TBIsSafari() 再兜底，一旦进程判定出错，日志就地蒸发，
            // 于是「没注入」和「注入了但写不进去」在诊断页上完全无法区分。
            {
                NSString *fallback = [NSTemporaryDirectory() stringByAppendingPathComponent:kTBLogFallbackName];
                if (TBLogAppend(fallback, data)) {
                    gTBLogActualPath = fallback;
                    gTBLogBytes = data.length;
                    return;
                }
            }
            gTBLogGiveUp = YES;
            return;
        }

        if (TBLogAppend(gTBLogActualPath, data)) {
            gTBLogBytes += data.length;
            TBLogRotateIfNeeded(gTBLogActualPath);
        }
    } @catch (__unused NSException *e) {
        // 日志永远不该影响功能
    } @finally {
        [lock unlock];
    }
}

// 同一 key 的日志在 interval 秒内只写一次。hook 级的调用追踪必须节流，
// 否则用户打几个字就能把日志刷爆。
void TBLogThrottled(NSString *tag, NSString *key, double interval,
                    NSString *format, ...) {
    if (format.length == 0) return;

    static NSMutableDictionary<NSString *, NSNumber *> *stamps = nil;
    static NSLock *stampLock = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        stamps = [NSMutableDictionary dictionary];
        stampLock = [[NSLock alloc] init];
    });

    NSString *ident = key.length ? key : format;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();

    [stampLock lock];
    BOOL allow = NO;
    @try {
        NSNumber *last = stamps[ident];
        if (!last || now - last.doubleValue >= interval) {
            allow = YES;
            if (stamps.count > 64) [stamps removeAllObjects];   // 防止无限增长
            stamps[ident] = @(now);
        }
    } @catch (__unused NSException *e) {
        allow = YES;
    } @finally {
        [stampLock unlock];
    }
    if (!allow) return;

    NSString *message = nil;
    @try {
        va_list args;
        va_start(args, format);
        message = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
    } @catch (__unused NSException *e) {
        return;
    }
    if (message.length) TBLog(tag, @"%@", message);
}

#pragma mark - 偏好读取

// ★ 这一节 1.2.1 重写过，原因是一个「看着诡异、其实是必然」的 bug：
//
//   设置里把「最近使用图标」从 2 改成 3 → 回桌面还是 2 个；
//   日志里却写着「开关变更：目标 2 个」——说明桌面读到的**就是 2**。
//
// 根因不在 Dock 的 hook，而在读偏好的方式。CFPreferences 在每个进程里都有
// 一份缓存，只有 cfprefsd 主动通知「这个域被别处改了」才会失效；而
// CFPreferencesAppSynchronize 只保证「本进程的写入落盘」，并不会重新拉取。
// SpringBoard 是只读方（它自己从不写这份偏好），实测经常收不到那次刷新，
// 于是一直拿着开机时读到的 2。
//
// 所以现在：**先直接读 plist 文件**（文件是什么，读到的就是什么，没有缓存），
// 读不到（沙盒拒绝 / 文件还没生成）才退回 CFPreferences。stat 一次拿 mtime，
// 文件没变就用上次解析好的字典，开销可以忽略。

// CFPreferences flush（只对「自己写」有意义，保留但降频）
static CFAbsoluteTime gTBLastSync = 0;

static void TBEnsurePreferencesFresh(void) {
    // 只有设置进程会写这份偏好，其它进程 sync 没有意义（也刷新不了缓存）。
    if (!TBIsPreferences()) return;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gTBLastSync < 0.25) return;
    gTBLastSync = now;
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)TB_DOMAIN);
    } @catch (__unused NSException *e) {}
}

// 定义在下面「跨沙盒状态通道」一节
static void TBStateInvalidate(void);

void TBPreferencesInvalidate(void) {
    gTBLastSync = 0;
    // 1.2.3：开关一变，通知通道也要立刻重读，否则 Safari 会拿着上一秒的值。
    TBStateInvalidate();
}

// 通道含义：0=没读到 1=CFPreferences 2=任意用户 3=直读 plist
static int gTBPrefChannel = 0;

int TBPreferencesChannel(void) {
    return gTBPrefChannel;
}

// 直读 plist：mtime 没变就复用上次解析结果，变了立刻重读。
static NSDictionary *TBPrefFileDictionary(void) {
    static NSDictionary *cached = nil;
    static struct timespec cachedTime = {0, 0};
    static BOOL cachedValid = NO;

    @try {
        NSString *path = [@"/var/mobile/Library/Preferences/"
                          stringByAppendingPathComponent:[TB_DOMAIN stringByAppendingString:@".plist"]];
        struct stat st;
        if (path.length == 0 || stat(path.UTF8String, &st) != 0) {
            cachedValid = NO;
            cached = nil;
            return nil;
        }
        if (cachedValid &&
            st.st_mtimespec.tv_sec == cachedTime.tv_sec &&
            st.st_mtimespec.tv_nsec == cachedTime.tv_nsec) {
            return cached;
        }
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
        if (![dict isKindOfClass:[NSDictionary class]]) dict = nil;
        cached = dict;
        cachedTime = st.st_mtimespec;
        cachedValid = YES;
        return cached;
    } @catch (__unused NSException *e) {}
    return nil;
}

#pragma mark - 跨沙盒状态通道（1.2.3）

// 这是本版最关键的一段。诊断证据：SafariPref = { channel = 0, on = 0 } ——
// MobileSafari 里三条读偏好通道**全部**失败（沙盒读不到
// /var/mobile/Library/Preferences，也拿不到别的 CFPreferences 域）。
// 结果就是：20 个 hook 装得再好，TBool(kDisableAutoFill) 也永远是 NO，
// 一次都不会拦。所以必须换一条不依赖文件系统的通道。
//
// notify_get_state 是一次本地 Mach 调用，任何 App 都能用；
// 发布方是 tbnetd（root，每 30 秒 + 收到变更）和桌面（收到变更）。
static int      gTBStateToken = 0;
static bool     gTBStateTokenTried = false;
static uint64_t gTBStateMask = 0;
static bool     gTBStateValid = false;
static CFAbsoluteTime gTBStateReadAt = 0;

static void TBStateInvalidate(void) {
    gTBStateReadAt = 0;
}

BOOL TBStateChannelValid(void) {
    return gTBStateValid ? YES : NO;
}

static BOOL TBStateTokenReady(void) {
    if (gTBStateToken > 0) return YES;
    if (gTBStateTokenTried) return NO;
    gTBStateTokenTried = true;
    int token = 0;
    if (notify_register_check(TB_STATE_NAME, &token) != NOTIFY_STATUS_OK) return NO;
    gTBStateToken = token;
    return YES;
}

// 0.5 秒内的重复读只走内存：地址栏每敲一个键都会问好几遍开关，
// 不能每次都打一次 Mach 调用。
static BOOL TBRefreshStateChannel(void) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (gTBStateReadAt > 0 && now - gTBStateReadAt < 0.5) return gTBStateValid;

    gTBStateReadAt = now;
    if (!TBStateTokenReady()) { gTBStateValid = false; return NO; }

    uint64_t value = 0;
    if (notify_get_state(gTBStateToken, &value) != NOTIFY_STATUS_OK) {
        gTBStateValid = false;
        return NO;
    }
    gTBStateMask = value;
    gTBStateValid = (value & TB_STATE_VALID) ? true : false;
    return gTBStateValid;
}

static NSNumber *TBStateValueForKey(NSString *key) {
    if (key.length == 0) return nil;
    if (!TBRefreshStateChannel()) return nil;

    const char *raw = key.UTF8String;
    if (!raw) return nil;

    for (int i = 0; i < TB_STATE_BOOL_COUNT; i++) {
        if (strcmp(raw, kTBStateBoolBits[i].key) == 0) {
            return @((gTBStateMask >> kTBStateBoolBits[i].bit) & 1ULL);
        }
    }
    if (strcmp(raw, TB_STATE_KEY_RECENT) == 0) {
        return @((gTBStateMask >> TB_STATE_RECENT_SHIFT) & TB_STATE_RECENT_MASK);
    }
    return nil;
}

static bool TBStateValueIsOn(id value) {
    if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
    if ([value isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)value lowercaseString];
        return [s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"];
    }
    return false;
}

// 把当前偏好打包发布。只能在「读得到 plist」的进程调用：
// 桌面 / 设置 / tbnetd。读不到就什么都不写，绝不能把状态发成「全关」。
void TBPublishState(void) {
    @try {
        NSDictionary *prefs = TBPrefFileDictionary();
        if (![prefs isKindOfClass:[NSDictionary class]]) return;

        uint64_t mask = TB_STATE_VALID;
        for (int i = 0; i < TB_STATE_BOOL_COUNT; i++) {
            NSString *key = [NSString stringWithUTF8String:kTBStateBoolBits[i].key];
            if (key.length == 0) continue;
            if (TBStateValueIsOn(prefs[key])) mask |= (1ULL << kTBStateBoolBits[i].bit);
        }

        NSInteger recent = 0;
        id rawRecent = prefs[[NSString stringWithUTF8String:TB_STATE_KEY_RECENT]];
        if ([rawRecent isKindOfClass:[NSNumber class]] ||
            [rawRecent isKindOfClass:[NSString class]]) {
            recent = [rawRecent integerValue];
        }
        if (recent < 0) recent = 0;
        if (recent > (NSInteger)TB_STATE_RECENT_MASK) recent = TB_STATE_RECENT_MASK;
        mask |= ((uint64_t)recent & TB_STATE_RECENT_MASK) << TB_STATE_RECENT_SHIFT;

        static int pubToken = 0;
        if (pubToken <= 0) {
            int token = 0;
            if (notify_register_check(TB_STATE_NAME, &token) != NOTIFY_STATUS_OK) return;
            pubToken = token;
        }
        if (notify_set_state(pubToken, mask) != NOTIFY_STATUS_OK) return;
        notify_post(TB_STATE_NAME);

        // 自己下一次读也走 Mach：发布方和读取方在同一个进程时（桌面）也能立刻看到。
        gTBStateReadAt = 0;
    } @catch (__unused NSException *e) {}
}

// 读偏好的顺序：文件 → 当前用户 → 任意用户 → 跨沙盒通知通道 → 沙盒兜底。
//
// 文件排第一是 1.2.1 的核心修正：
//   · 文件是最新的一手数据，不受任何进程内缓存影响；
//   · Safari 沙盒里读不到这个路径，会自动落到后面几条（不会因此拿不到值）。
//
// 1.2.3 加了第 ④ 条：Safari 实测三条全断（诊断里 channel=0），
// 只有 Darwin notify 的 64 位状态能跨沙盒。见 TBState.h。
static id TBReadPrefObject(NSString *key) {
    if (key.length == 0) return nil;

    id value = TBPrefFileDictionary()[key];
    if (value) { gTBPrefChannel = 3; return value; }

    value = (__bridge_transfer id)CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                            (__bridge CFStringRef)TB_DOMAIN);
    if (value) { gTBPrefChannel = 1; return value; }

    value = (__bridge_transfer id)CFPreferencesCopyValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)TB_DOMAIN,
                                                        kCFPreferencesAnyUser,
                                                        kCFPreferencesAnyHost);
    if (value) { gTBPrefChannel = 2; return value; }

    // ④ 跨沙盒状态通道。桌面 / tbnetd 把开关打包成 64 位发布，
    //    Safari 直接读回来 —— 这一步不碰文件系统，不会被沙盒拦。
    NSNumber *pushed = TBStateValueForKey(key);
    if (pushed) { gTBPrefChannel = 4; return pushed; }

    // ⑤ 最后的兜底：只有 Safari + 「禁用网址自动补全」这一个开关。
    //    理由：这个功能此前从来没生效过，而它失效的唯一原因就是读不到开关；
    //    用户装了插件、打开开关、却因为沙盒读不到而永远关不上，是不可接受的。
    //    真正的值会在 1 秒内由通知通道送达（用户关掉时同样会变回 NO），
    //    所以这里只在「通道还没就绪」的极短窗口内生效。
    if (TBIsSafari() && [key isEqualToString:kDisableAutoFill]) {
        gTBPrefChannel = 5;
        return @YES;
    }

    gTBPrefChannel = 0;
    return nil;
}

BOOL TBool(NSString *key) {
    if (key.length == 0) return NO;
    @try {
        TBEnsurePreferencesFresh();
        id value = TBReadPrefObject(key);
        if ([value isKindOfClass:[NSNumber class]]) {
            return [(NSNumber *)value boolValue];
        }
        if ([value isKindOfClass:[NSString class]]) {
            NSString *s = [(NSString *)value lowercaseString];
            return ([s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"]);
        }
    } @catch (__unused NSException *e) {
        return NO;
    }
    return NO;
}

// ★ 1.2.6：开关判定的一层「可替换 resolver」。
//
// Dock 的实时 getter 内部要判「这个功能开着吗」。如果每次都直接 TBool(key)，
// 就等于绕过了 Hooks.m 里的「0.6 秒值快照」：旋转 / 回桌面的那一小段时间里，
// Dock 一秒能问几十次，只要有一次读到 NO，这一帧就整体回落成系统默认
// （最近使用消失），下一帧又恢复 —— 肉眼看到的就是图标错位 + 闪。
// 所以 SpringBoard 在装 Dock hook 之前，把判定换成带快照的版本。
static BOOL (*gTBPrefGateResolver)(NSString *key) = NULL;

void TBSetPrefGateResolver(BOOL (*resolver)(NSString *key)) {
    gTBPrefGateResolver = resolver;
}

static BOOL TBGateValue(NSString *key) {
    if (gTBPrefGateResolver) return gTBPrefGateResolver(key);
    return TBool(key);
}

NSInteger TBInteger(NSString *key, NSInteger fallback) {
    if (key.length == 0) return fallback;
    @try {
        TBEnsurePreferencesFresh();
        id value = TBReadPrefObject(key);
        if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value integerValue];
        // plist 里偶尔会存成字符串（手改 / 旧版本写入），也认。
        if ([value isKindOfClass:[NSString class]]) return [(NSString *)value integerValue];
    } @catch (__unused NSException *e) {
        return fallback;
    }
    return fallback;
}

static void TBOnPreferencesChanged(CFNotificationCenterRef center,
                                   void *observer,
                                   CFStringRef name,
                                   const void *object,
                                   CFDictionaryRef userInfo) {
    TBPreferencesInvalidate();

    // 1.2.3：开关一变就把新状态推到通知通道，Safari 那边下一次读就能拿到。
    // 发三次是因为「设置写完」到「plist 真正落盘」之间有一小段窗口，
    // 立刻读有可能还是旧值；后两次是幂等的。
    if (!TBIsSpringBoard() && !TBIsPreferences()) return;
    @try {
        TBPublishState();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ TBPublishState(); });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ TBPublishState(); });
    } @catch (__unused NSException *e) {}
}

// 定义在文件后部（Safari 拦截计数那一段），这里先声明
static void TBOnSafariHit(CFNotificationCenterRef center, void *observer, CFStringRef name,
                          const void *object, CFDictionaryRef userInfo);
static void TBOnSafariDiag(CFNotificationCenterRef center, void *observer, CFStringRef name,
                           const void *object, CFDictionaryRef userInfo);
static void TBOnSafariProbe(CFNotificationCenterRef center, void *observer, CFStringRef name,
                            const void *object, CFDictionaryRef userInfo);
static void TBOnSafariAlive(CFNotificationCenterRef center, void *observer, CFStringRef name,
                            const void *object, CFDictionaryRef userInfo);
static void TBOnSafariHookCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                const void *object, CFDictionaryRef userInfo);
static void TBOnSafariLayerCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                 const void *object, CFDictionaryRef userInfo);

static void TBAddDarwinObserver(const char *name, CFNotificationCallback callback) {
    if (!name) return;
    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        callback,
                                        (__bridge CFStringRef)[NSString stringWithUTF8String:name],
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}
}

void TBStartObservingPreferences(void) {
    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBOnPreferencesChanged,
                                        (__bridge CFStringRef)TB_CHANGED,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}

    // 探针：所有进程都监听。真正回应的只有「既不是桌面也不是设置」的进程
    // （见 TBOnSafariProbe），所以桌面能干净地判断「有没有人回答」。
    TBAddDarwinObserver(TB_SAFARI_PROBE.UTF8String, TBOnSafariProbe);

    // 只有桌面需要替 Safari 记账（Safari 自己写不了盘）。
    if (TBIsSpringBoard()) {
        @try {
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            NULL,
                                            TBOnSafariHit,
                                            (__bridge CFStringRef)TB_SAFARI_HIT,
                                            NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);

            // 诊断名只有 (通道 × 开关) 这几种组合，全部预先注册。
            //
            // ★ 1.2.4 修正：这里原来只到 3（通道 0~3），而 1.2.3 新增的
            //   4（跨沙盒通知通道）和 5（沙盒兜底）恰好就是 Safari 真正会走的
            //   两条 —— 于是 1.2.3 里 Safari 报上来的诊断全被丢弃，状态文件里
            //   一直留着 1.2.2 时代的旧记录「通道 0 · 关」。诊断页因此显示
            //   「这一项不生效」，而实际上「已拦截 N 次」已经大于 0。
            //   注册必须覆盖 0~5，少一个通道就少一半真相。
            for (int channel = 0; channel <= 5; channel++) {
                for (int on = 0; on <= 1; on++) {
                    NSString *name = [NSString stringWithFormat:@"%@%d/%d", TB_SAFARI_DIAG_PREFIX, channel, on];
                    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                    NULL,
                                                    TBOnSafariDiag,
                                                    (__bridge CFStringRef)name,
                                                    NULL,
                                                    CFNotificationSuspensionBehaviorDeliverImmediately);
                }
            }

            // 探针回应 + 安装项数（0~40，逐个注册，解析时直接取数字）。
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                            NULL,
                                            TBOnSafariAlive,
                                            (__bridge CFStringRef)TB_SAFARI_ALIVE,
                                            NULL,
                                            CFNotificationSuspensionBehaviorDeliverImmediately);
            for (int n = 0; n <= 40; n++) {
                NSString *name = [NSString stringWithFormat:@"%@%d", TB_SAFARI_HOOKSP, n];
                CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                NULL,
                                                TBOnSafariHookCount,
                                                (__bridge CFStringRef)name,
                                                NULL,
                                                CFNotificationSuspensionBehaviorDeliverImmediately);
            }

            // 1.2.3：分层接管数。Safari 写不了盘，日志和 status.plist 都拿不到，
            // 所以「哪一层装到了多少」只能这样带出来：4 层 × 0~20 项。
            for (int layer = 0; layer <= 3; layer++) {
                for (int n = 0; n <= 20; n++) {
                    NSString *name = [NSString stringWithFormat:@"%@%d/%d", TB_SAFARI_LAYERP, layer, n];
                    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                    NULL,
                                                    TBOnSafariLayerCount,
                                                    (__bridge CFStringRef)name,
                                                    NULL,
                                                    CFNotificationSuspensionBehaviorDeliverImmediately);
                }
            }
        } @catch (__unused NSException *e) {}
    }

    // 1.2.3：开机后先发布一次状态，免得 Safari 在 tbnetd 第一轮心跳前启动时
    // 只能拿到兜底值。读不到 plist 的进程调用它是空操作。
    if (TBIsSpringBoard() || TBIsPreferences()) {
        @try { TBPublishState(); } @catch (__unused NSException *e) {}
    }
}

#pragma mark - 安全 hook（布尔 getter）

BOOL TBHookBOOLGetterEx(Class cls, const char *selName, BOOL asClassMethod, NSString *pref) {
    if (!cls || !selName) return NO;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return NO;

    Method method = class_getInstanceMethod(target, sel);
    if (!method) return NO;

    if (method_getNumberOfArguments(method) != 2) return NO;   // 只允许 self + _cmd

    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] == '\0') return NO;

    char ret = types[0];
    if (ret != 'c' && ret != 'B' && ret != 'b') return NO;     // BOOL / bool

    IMP originalIMP = class_getMethodImplementation(target, sel);
    if (!originalIMP) return NO;

    NSString *key = [pref copy];
    IMP newIMP = imp_implementationWithBlock(^BOOL(id _self) {
        if (key.length == 0) return NO;
        if (TBool(key)) return NO;
        return ((BOOL (*)(id, SEL))originalIMP)(_self, sel);
    });
    if (!newIMP) return NO;

    class_replaceMethod(target, sel, newIMP, types);
    return YES;
}

// 开关打开时强制返回 forced（可以是 YES，也可以是 NO）。
// 只接管「无参 + 返回布尔」的 getter，其它一律放过。
BOOL TBHookBoolGetterForced(Class cls, const char *selName, BOOL asClassMethod, BOOL forced, NSString *pref) {
    if (!cls || !selName) return NO;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return NO;

    Method method = class_getInstanceMethod(target, sel);
    if (!method) return NO;
    if (method_getNumberOfArguments(method) != 2) return NO;

    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] == '\0') return NO;

    char ret = types[0];
    if (ret != 'c' && ret != 'B' && ret != 'b') return NO;

    IMP originalIMP = class_getMethodImplementation(target, sel);
    if (!originalIMP) return NO;

    NSString *key = [pref copy];
    BOOL value = forced;
    IMP newIMP = imp_implementationWithBlock(^BOOL(id _self) {
        if (key.length && TBool(key)) return value;
        return ((BOOL (*)(id, SEL))originalIMP)(_self, sel);
    });
    if (!newIMP) return NO;

    class_replaceMethod(target, sel, newIMP, types);
    return YES;
}

// 开关打开时强制返回 forced 整数（温控等级 0 / 最近使用数量 2~3）。
// 只接管返回整数的无参 getter：按类型编码严格校验，避免把浮点/对象方法改坏。
BOOL TBHookIntegerGetterForced(Class cls, const char *selName, BOOL asClassMethod, NSInteger forced, NSString *pref) {
    if (!cls || !selName) return NO;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return NO;

    Method method = class_getInstanceMethod(target, sel);
    if (!method) return NO;
    if (method_getNumberOfArguments(method) != 2) return NO;

    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] == '\0') return NO;

    char ret = types[0];
    BOOL isInteger = (ret == 'q' || ret == 'Q' || ret == 'i' || ret == 'I' ||
                      ret == 'l' || ret == 'L' || ret == 's' || ret == 'S' ||
                      ret == 'c' || ret == 'C' || ret == 'B' || ret == 'b');
    if (!isInteger) return NO;

    IMP originalIMP = class_getMethodImplementation(target, sel);
    if (!originalIMP) return NO;

    NSString *key = [pref copy];
    long long value = (long long)forced;
    IMP newIMP = imp_implementationWithBlock(^long long(id _self) {
        if (key.length && TBool(key)) return value;
        return ((long long (*)(id, SEL))originalIMP)(_self, sel);
    });
    if (!newIMP) return NO;

    // 保留原方法的类型编码（可能是有符号/无符号/不同宽度），调用方按它取值。
    class_replaceMethod(target, sel, newIMP, types);
    return YES;
}

// 开关打开时返回「实时计算」的整数（每次调用都重新取，不固化安装时的值）。
// 与上面两个 Forced 版本的唯一区别：value 来自 provider()，而不是形参。
// 出于同一原因（重试时会把 block 层层包裹），这里自带一张去重表。
static Class gTBLiveClasses[32];
static SEL   gTBLiveSels[32];
static int   gTBLiveCount = 0;

BOOL TBHookIntegerGetterLive(Class cls, const char *selName, BOOL asClassMethod,
                             NSInteger (*provider)(void), NSString *pref) {
    if (!cls || !selName) return NO;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return NO;

    for (int i = 0; i < gTBLiveCount; i++) {
        if (gTBLiveClasses[i] == target && gTBLiveSels[i] == sel) return NO;   // 已包过，跳过
    }
    if (gTBLiveCount >= (int)(sizeof(gTBLiveSels) / sizeof(gTBLiveSels[0]))) return NO;

    Method method = class_getInstanceMethod(target, sel);
    if (!method) return NO;
    if (method_getNumberOfArguments(method) != 2) return NO;

    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] == '\0') return NO;

    char ret = types[0];
    BOOL isInteger = (ret == 'q' || ret == 'Q' || ret == 'i' || ret == 'I' ||
                      ret == 'l' || ret == 'L' || ret == 's' || ret == 'S' ||
                      ret == 'c' || ret == 'C' || ret == 'B' || ret == 'b');
    if (!isInteger) return NO;

    IMP originalIMP = class_getMethodImplementation(target, sel);
    if (!originalIMP) return NO;

    NSString *key = [pref copy];
    // ★ 1.2.5：读不到偏好时「沿用上一次的值」，不要瞬间打回系统默认。
    //
    // 旋转屏幕 / 从 App 回桌面的那一小段时间里，Dock 的这几个 getter 会被
    // 密集调用几十次。只要其中一次读偏好失败（落盘窗口、plist 正被改写、
    // cfprefsd 忙），TBool(key) 就会返回 NO —— 而这个 NO 会被 Dock 当成
    // 「用户把最近使用关了」，于是它按系统默认值重铺一遍图标；下一次读又成功，
    // 再铺回来。表现出来就是「先错位一下，然后才正确」。
    // 所以：只有「确实读到了值」时才相信这个 NO；读不到就沿用上次结果。
    __block long long lastValue = 0;
    __block BOOL seen = NO;
    IMP newIMP = imp_implementationWithBlock(^long long(id _self) {
        if (key.length == 0) return ((long long (*)(id, SEL))originalIMP)(_self, sel);
        if (TBGateValue(key)) {
            long long value = provider ? (long long)provider() : 0;
            lastValue = value;
            seen = YES;
            return value;
        }
        if (TBPreferencesChannel() != 0) {      // 读到了，就是「关」→ 用系统原值
            seen = YES;
            return ((long long (*)(id, SEL))originalIMP)(_self, sel);
        }
        // 读不到：沿用上一次成功时的值（从没成功过才退回系统原值）
        if (seen) return lastValue;
        return ((long long (*)(id, SEL))originalIMP)(_self, sel);
    });
    if (!newIMP) return NO;

    class_replaceMethod(target, sel, newIMP, types);
    gTBLiveClasses[gTBLiveCount] = target;
    gTBLiveSels[gTBLiveCount] = sel;
    gTBLiveCount++;
    return YES;
}

// 布尔版的「实时」getter。
// 与 TBHookBoolGetterForced 的区别只有一个：值每次调用现算。
// 必须有的原因：浮动 Dock 的 recentsEnabled 选「关闭」时要真的返回 NO，
// 而 Forced 版本在安装那一刻就把 YES 固化了。
static Class gTBLiveBoolClasses[32];
static SEL   gTBLiveBoolSels[32];
static int   gTBLiveBoolCount = 0;

BOOL TBHookBoolGetterLive(Class cls, const char *selName, BOOL asClassMethod,
                          BOOL (*provider)(void), NSString *pref) {
    if (!cls || !selName) return NO;

    SEL sel = sel_registerName(selName);
    Class target = asClassMethod ? object_getClass((id)cls) : cls;
    if (!target) return NO;

    for (int i = 0; i < gTBLiveBoolCount; i++) {
        if (gTBLiveBoolClasses[i] == target && gTBLiveBoolSels[i] == sel) return NO;
    }
    if (gTBLiveBoolCount >= (int)(sizeof(gTBLiveBoolSels) / sizeof(gTBLiveBoolSels[0]))) return NO;

    Method method = class_getInstanceMethod(target, sel);
    if (!method) return NO;
    if (method_getNumberOfArguments(method) != 2) return NO;

    const char *types = method_getTypeEncoding(method);
    if (!types || types[0] == '\0') return NO;

    char ret = types[0];
    if (ret != 'c' && ret != 'B' && ret != 'b') return NO;

    IMP originalIMP = class_getMethodImplementation(target, sel);
    if (!originalIMP) return NO;

    NSString *key = [pref copy];
    // 同 TBHookIntegerGetterLive：读不到就沿用上次的值，别把 Dock 打回原形。
    __block BOOL lastValue = NO;
    __block BOOL seen = NO;
    IMP newIMP = imp_implementationWithBlock(^BOOL(id _self) {
        if (key.length == 0) return ((BOOL (*)(id, SEL))originalIMP)(_self, sel);
        if (TBGateValue(key)) {
            BOOL value = provider ? provider() : NO;
            lastValue = value;
            seen = YES;
            return value;
        }
        if (TBPreferencesChannel() != 0) {
            seen = YES;
            return ((BOOL (*)(id, SEL))originalIMP)(_self, sel);
        }
        if (seen) return lastValue;
        return ((BOOL (*)(id, SEL))originalIMP)(_self, sel);
    });
    if (!newIMP) return NO;

    class_replaceMethod(target, sel, newIMP, types);
    gTBLiveBoolClasses[gTBLiveBoolCount] = target;
    gTBLiveBoolSels[gTBLiveBoolCount] = sel;
    gTBLiveBoolCount++;
    return YES;
}

#pragma mark - 控制中心：真实关闭 Wi-Fi / 蓝牙

// ConnectivityModule.bundle 里就是控制中心那颗 Wi-Fi / 蓝牙按钮的标题，
// 用系统的本地化字符串比对，中文 / 英文 / 其它语言都能命中。
static NSString *TBConnectivityLocalized(NSString *key) {
    static NSMutableDictionary *cache = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cache = [NSMutableDictionary dictionary];
    });

    @synchronized (cache) {
        id hit = cache[key];
        if (hit) return [hit isKindOfClass:[NSString class]] ? hit : nil;
    }

    NSString *value = nil;
    @try {
        NSArray *paths = @[
            @"/System/Library/ControlCenter/Bundles/ConnectivityModule.bundle",
            @"/System/Library/PrivateFrameworks/ControlCenterUIKit.framework"
        ];
        for (NSString *path in paths) {
            NSBundle *bundle = [NSBundle bundleWithPath:path];
            if (!bundle) continue;
            NSString *localized = [bundle localizedStringForKey:key value:nil table:@"Localizable"];
            if (localized.length && ![localized isEqualToString:key]) {
                value = localized;
                break;
            }
        }
    } @catch (__unused NSException *e) {
        value = nil;
    }

    @synchronized (cache) {
        // 只缓存成功结果：如果第一次查的时候 bundle 还没准备好，
        // 缓存「空」会让这次点击永久失效，宁可下次再查一遍。
        if (value.length) cache[key] = value;
    }
    return value;
}

static BOOL TBMsgSendBool(id obj, NSString *selName) {
    if (!obj) return NO;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(obj, sel);
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static void TBMsgSendSetBool(id obj, NSString *selName, BOOL value) {
    if (!obj) return;
    SEL sel = NSSelectorFromString(selName);
    if (![obj respondsToSelector:sel]) return;
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(obj, sel, value);
    } @catch (__unused NSException *e) {}
}

static id TBSharedInstance(NSString *className) {
    Class cls = objc_getClass(className.UTF8String);
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(@"sharedInstance");
    if (![cls respondsToSelector:sel]) return nil;
    @try {
        return ((id (*)(id, SEL))objc_msgSend)((id)cls, sel);
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static BOOL gTBRealToggleBusy = NO;
static NSTimeInterval gTBLastRealToggle = 0;

static BOOL TBResponds(id obj, NSString *selName) {
    if (!obj || selName.length == 0) return NO;
    @try {
        return [obj respondsToSelector:NSSelectorFromString(selName)];
    } @catch (__unused NSException *e) {
        return NO;
    }
}

// 0.6 秒后再确认一次：控制中心有可能在按钮回调之后，自己又按「逻辑状态」
// 把硬件开关同步回去。这里只做「幂等重设成目标值」，不会二次取反，
// 所以不会出现开关来回跳；最多一次，不循环。
static void TBReassertBool(NSString *className, NSString *getter, NSString *setter, BOOL target) {
    if (className.length == 0 || getter.length == 0 || setter.length == 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try {
            id manager = TBSharedInstance(className);
            if (!TBResponds(manager, getter) || !TBResponds(manager, setter)) return;
            if (TBMsgSendBool(manager, getter) != target) {
                TBMsgSendSetBool(manager, setter, target);
            }
        } @catch (__unused NSException *e) {}
    });
}

// Wi-Fi 真正断电走 SBWiFiManager（设置里的 Wi-Fi 开关就是这条路径），
// 控制中心那颗按钮默认只是「断开当前网络」，无线芯片仍在待机。
static void TBRealToggleWiFi(void) {
    if (gTBRealToggleBusy) return;
    gTBRealToggleBusy = YES;
    @try {
        id manager = TBSharedInstance(@"SBWiFiManager");
        // 拿不到 getter 或 setter 就什么都不做，避免「误开」。
        if (TBResponds(manager, @"wiFiEnabled") && TBResponds(manager, @"setWiFiEnabled:")) {
            BOOL target = !TBMsgSendBool(manager, @"wiFiEnabled");
            TBMsgSendSetBool(manager, @"setWiFiEnabled:", target);
            gTBLastRealToggle = [[NSDate date] timeIntervalSince1970];
            TBReassertBool(@"SBWiFiManager", @"wiFiEnabled", @"setWiFiEnabled:", target);
        }
    } @catch (__unused NSException *e) {}
    gTBRealToggleBusy = NO;
}

static void TBRealToggleBluetooth(void) {
    if (gTBRealToggleBusy) return;
    gTBRealToggleBusy = YES;
    @try {
        id manager = TBSharedInstance(@"BluetoothManager");
        BOOL canEnabled = TBResponds(manager, @"enabled") && TBResponds(manager, @"setEnabled:");
        BOOL canPowered = TBResponds(manager, @"powered") && TBResponds(manager, @"setPowered:");
        if (canEnabled || canPowered) {
            BOOL current = canEnabled ? TBMsgSendBool(manager, @"enabled")
                                      : TBMsgSendBool(manager, @"powered");
            BOOL target = !current;
            // 两个 setter 都设成同一个目标值（不是先后取反），谁存在就设谁。
            if (canEnabled) {
                TBMsgSendSetBool(manager, @"setEnabled:", target);
                TBReassertBool(@"BluetoothManager", @"enabled", @"setEnabled:", target);
            }
            if (canPowered) {
                TBMsgSendSetBool(manager, @"setPowered:", target);
                TBReassertBool(@"BluetoothManager", @"powered", @"setPowered:", target);
            }
            gTBLastRealToggle = [[NSDate date] timeIntervalSince1970];
        }
    } @catch (__unused NSException *e) {}
    gTBRealToggleBusy = NO;
}

void TBHandleConnectivityTap(id button, id fallbackTitle) {
    NSString *title = nil;
    @try {
        if ([fallbackTitle isKindOfClass:[NSString class]]) {
            title = fallbackTitle;
        } else if (button && [button respondsToSelector:NSSelectorFromString(@"title")]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(button, NSSelectorFromString(@"title"));
            if ([value isKindOfClass:[NSString class]]) title = value;
        }
    } @catch (__unused NSException *e) {
        title = nil;
    }

    // 识别办法分两层，任意一层命中就够：
    // ① 类名（控制中心的连接模块控制器类名里就带 WiFi / Bluetooth）；
    // ② 按钮标题（和 RealCC 一样，比对 ConnectivityModule 的本地化字符串）。
    // 只靠标题的话，一旦某个系统版本改了 title 的取法就完全失效。
    NSString *hint = nil;
    @try {
        NSMutableString *names = [NSMutableString string];
        Class cls = button ? object_getClass(button) : Nil;
        for (int i = 0; cls && i < 6; i++) {           // 最多往上找 6 层父类
            const char *name = class_getName(cls);
            if (name) [names appendFormat:@" %s", name];
            cls = class_getSuperclass(cls);
        }
        if (title.length) [names appendFormat:@" %@", title];
        hint = names.lowercaseString;
    } @catch (__unused NSException *e) {
        hint = title.lowercaseString;
    }
    if (hint.length == 0) return;

    BOOL looksWiFi = ([hint containsString:@"wifi"] || [hint containsString:@"wlan"]);
    BOOL looksBluetooth = [hint containsString:@"bluetooth"];

    // 标题匹配作为兜底（类名没命中时使用）
    if (!looksWiFi && title.length) {
        NSString *wifi = TBConnectivityLocalized(@"CONTROL_CENTER_STATUS_WIFI_NAME");
        NSString *wlan = TBConnectivityLocalized(@"CONTROL_CENTER_STATUS_WLAN_NAME");
        if ((wifi.length && [title isEqualToString:wifi]) ||
            (wlan.length && [title isEqualToString:wlan])) {
            looksWiFi = YES;
        }
    }
    if (!looksBluetooth && title.length) {
        NSString *bluetooth = TBConnectivityLocalized(@"CONTROL_CENTER_STATUS_BLUETOOTH_NAME");
        if (bluetooth.length && [title isEqualToString:bluetooth]) {
            looksBluetooth = YES;
        }
    }

    // 同一次点击可能被两套 hook 各触发一次：1 秒内只真正执行一次，
    // 避免同一个按钮被连续断电 / 上电。
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    BOOL allowAction = (now - gTBLastRealToggle) >= 1.0;

    if (looksWiFi && TBool(kRealWiFi)) {
        if (allowAction) TBRealToggleWiFi();
        return;
    }
    if (looksBluetooth && TBool(kRealBluetooth)) {
        if (allowAction) TBRealToggleBluetooth();
        return;
    }
}

#pragma mark - Dock

// 在某些子视图层级里找「背景」视图（只认类名里带 background 的，最多三层的浅查找）。
static UIView *TBFindBackgroundSubview(UIView *root, int depth) {
    if (!root || depth <= 0) return nil;
    for (UIView *sub in root.subviews) {
        NSString *cls = NSStringFromClass([sub class]).lowercaseString;
        if ([cls containsString:@"background"]) return sub;
    }
    if (depth <= 1) return nil;
    for (UIView *sub in root.subviews) {
        UIView *hit = TBFindBackgroundSubview(sub, depth - 1);
        if (hit) return hit;
    }
    return nil;
}

static UIView *TBDockBackgroundView(UIView *dockView) {
    UIView *view = nil;
    @try {
        SEL sel = NSSelectorFromString(@"backgroundView");
        if ([dockView respondsToSelector:sel]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(dockView, sel);
            if ([value isKindOfClass:[UIView class]]) view = value;
        }
        if (!view) {
            id value = [dockView valueForKey:@"_backgroundView"];
            if ([value isKindOfClass:[UIView class]]) view = value;
        }
        // 兜底：不同小版本 Dock 的背景视图层级会变，这里按类名浅查找。
        if (!view) view = TBFindBackgroundSubview(dockView, 3);
    } @catch (__unused NSException *e) {
        view = nil;
    }
    return view;
}

// 记录「被我们隐藏掉的视图」，关闭开关时只还原这些，绝不去动系统自己的显示状态。
static const void *kTBDockHiddenViewsKey = &kTBDockHiddenViewsKey;

void TBDockApplyStyle(UIView *dockView) {
    if (!dockView) return;

    BOOL transparent = TBool(kTransparentDock);

    @try {
        NSArray *hidden = objc_getAssociatedObject(dockView, kTBDockHiddenViewsKey);

        if (!transparent) {
            // 开关关闭：只还原我们改过的视图。没改过就什么都不做，
            // 否则会把系统在「文件夹 / Spotlight」等状态下本来隐藏的 Dock 背景强行显示出来。
            if ([hidden isKindOfClass:[NSArray class]] && hidden.count) {
                for (UIView *view in hidden) {
                    if (![view isKindOfClass:[UIView class]]) continue;
                    view.hidden = NO;
                    view.alpha = 1.0;
                }
                objc_setAssociatedObject(dockView, kTBDockHiddenViewsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            return;
        }

        if ([hidden isKindOfClass:[NSArray class]] && hidden.count) {
            // 已经处理过。系统在某些状态下会把背景重新显示出来（或换了一个新视图），
            // 这里做一次廉价校验：还在视图树里就重新设成隐藏，不在就重新找。
            BOOL stillValid = YES;
            for (UIView *view in hidden) {
                if (![view isKindOfClass:[UIView class]] || view.superview == nil) {
                    stillValid = NO;
                    break;
                }
                if (!view.hidden) {
                    view.hidden = YES;
                    view.alpha = 0.0;
                }
            }
            if (stillValid) return;
            objc_setAssociatedObject(dockView, kTBDockHiddenViewsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }

        NSMutableArray *targets = [NSMutableArray array];
        UIView *background = TBDockBackgroundView(dockView);
        if (background) [targets addObject:background];

        @try {
            id value = [dockView valueForKey:@"_highlightView"];
            if ([value isKindOfClass:[UIView class]] && value != background) [targets addObject:value];
        } @catch (__unused NSException *e) {}

        if (targets.count == 0) return;
        for (UIView *view in targets) {
            view.hidden = YES;
            view.alpha = 0.0;
        }
        objc_setAssociatedObject(dockView, kTBDockHiddenViewsKey, targets, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (__unused NSException *e) {}
}

#pragma mark - 诊断状态

NSString *TBHookStatusPath(void) {
    return @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.status.plist";
}

void TBWriteHookStatus(NSString *process, NSInteger attached, NSInteger total) {
    if (process.length == 0) return;
    @try {
        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        all[process] = @{
            @"attached": @(attached),
            @"total": @(total),
            @"time": @([[NSDate date] timeIntervalSince1970])
        };
        [all writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

// Safari 每次「掐掉一次补全请求」就记一次。
// 目的只有一个：让用户在设置页能亲眼确认 hook 真的在被系统调用
// （如果计数一直是 0，说明钩错了位置，或者 Safari 根本没被注入）。
//
// ★ 为什么要绕一圈 Darwin 通知：
//   MobileSafari 是沙盒进程，直接往 /var/mobile/Library/Preferences 写文件
//   会被沙盒拦掉 —— 这就是以前状态行里从来没有「Safari」这一项的原因。
//   桌面（SpringBoard）是常驻的、能写盘，所以让 Safari 每秒最多喊一声，
//   由桌面替它累计并写盘。
static int gTBSafariBlockedCount = 0;   // 本进程内计数（非 Safari 时直接写盘）
static int gTBSafariHitCount = 0;       // 桌面侧收到的「Safari 拦到了」次数

static void TBWriteSafariHitCount(int count) {
    @try {
        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        all[@"SafariBlocked"] = @{
            @"count": @(count),
            @"time": @([[NSDate date] timeIntervalSince1970])
        };
        [all writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

void TBNoteSafariBlocked(void) {
    TBNoteSafariBlockedNamed(nil);
}

void TBNoteSafariBlockedNamed(NSString *name) {
    // ① 日志：每个方法名单独节流（60 秒一次），第一次一定记下来。
    //    这一行是「到底哪个方法真的被系统调用了」的唯一证据：
    //    如果日志里一个 hit 都没有，说明钩的方法根本没被调用，换方法而不是换开关。
    if (name.length) {
        TBLogThrottled(@"safari", [@"hit:" stringByAppendingString:name], 60.0,
                       @"已接管并拦截 -%@", name);
    }

    // ② 计数上报：每秒最多一次，避免打字时刷屏。
    static CFAbsoluteTime lastPost = 0;
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - lastPost < 1.0) return;
    lastPost = now;

    if (TBIsSafari()) {
        @try {
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 (__bridge CFStringRef)TB_SAFARI_HIT,
                                                 NULL, NULL, true);
        } @catch (__unused NSException *e) {}
        return;
    }

    // 其它进程（目前只有维护脚本会用到）沿用直接写盘。
    int count = __sync_add_and_fetch(&gTBSafariBlockedCount, 1);
    TBWriteSafariHitCount(count);
}

// 桌面侧：收到 Safari 的自检结果 → 写进状态文件，设置页据此提示。
static void TBOnSafariDiag(CFNotificationCenterRef center, void *observer, CFStringRef name,
                           const void *object, CFDictionaryRef userInfo) {
    @try {
        NSString *full = (__bridge NSString *)name;
        // 1.2.1 这里用 lastPathComponent 再 split，只能拿到「1」，
        // parts.count 永远是 1 → 整段诊断被静默丢掉。改成先剥前缀再 split。
        if (full.length <= TB_SAFARI_DIAG_PREFIX.length) return;
        NSString *tail = [full substringFromIndex:TB_SAFARI_DIAG_PREFIX.length];
        NSArray *parts = [tail componentsSeparatedByString:@"/"];
        if (parts.count != 2) return;
        int channel = [parts[0] intValue];
        BOOL on = [parts[1] boolValue];

        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        // time 一定要写：没有时间戳的「通道 0」既可能是刚刚读到的，
        // 也可能是几天前留下的旧记录 —— 这两种情况结论完全相反。
        all[@"SafariPref"] = @{ @"on": @(on),
                                @"channel": @(channel),
                                @"time": @([[NSDate date] timeIntervalSince1970]) };
        [all writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

void TBNoteSafariPrefState(int channel, BOOL on) {
    @try {
        if (TBIsSafari()) {
            NSString *name = [NSString stringWithFormat:@"%@%d/%d", TB_SAFARI_DIAG_PREFIX,
                              channel, on ? 1 : 0];
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 (__bridge CFStringRef)name, NULL, NULL, true);
            return;
        }
        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        all[@"SafariPref"] = @{ @"on": @(on),
                                @"channel": @(channel),
                                @"time": @([[NSDate date] timeIntervalSince1970]) };
        [all writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

// 桌面侧：收到 Safari 的「拦到了」→ 累计 → 每 5 次落一次盘。
static void TBOnSafariHit(CFNotificationCenterRef center,
                          void *observer,
                          CFStringRef name,
                          const void *object,
                          CFDictionaryRef userInfo) {
    int count = __sync_add_and_fetch(&gTBSafariHitCount, 1);
    if (count != 1 && (count % 5) != 0) return;   // 第一次立刻落盘，之后每 5 次一次
    TBWriteSafariHitCount(count);
}

#pragma mark - Safari 探针

// 探针的「有没有人回答」要跨两个回调共享，所以放文件级静态变量。
static CFAbsoluteTime gTBProbeSentAt = 0;      // 桌面：最近一次发出探针的时间
static BOOL gTBProbeAnswered = NO;             // 桌面：这一轮有没有收到回应
static CFAbsoluteTime gTBLastAnswerAt = 0;     // 任意进程：上一次回应的时刻（去抖）

void TBPostSafariProbe(void) {
    // 1.2.3：先把当前开关状态推到通知通道，再发探针。
    // 这样点一次「Safari 探针」等于「刷新状态 + 确认 Safari 在不在」，
    // 不用等 tbnetd 的 30 秒心跳。
    @try { TBPublishState(); } @catch (__unused NSException *e) {}
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_SAFARI_PROBE,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

void TBAnswerSafariProbe(void) {
    // 同一轮里可能被多个通知重复触发，1 秒内只回一次。
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - gTBLastAnswerAt < 1.0) return;
    gTBLastAnswerAt = now;

    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_SAFARI_ALIVE,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

void TBNoteSafariHookCount(NSInteger count) {
    if (count < 0) count = 0;
    if (count > 40) count = 40;      // 超过 40 就按 40 报（只有「有没有装到东西」有意义）

    // 安装会重试很多轮，数值没变就不重复报，避免把桌面日志刷满。
    static NSInteger lastPosted = -1;
    if (count == lastPosted) return;
    lastPosted = count;

    @try {
        NSString *name = [NSString stringWithFormat:@"%@%ld", TB_SAFARI_HOOKSP, (long)count];
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)name, NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

// 任意进程：收到探针。桌面和设置不回（否则「有回应」就没有意义了）。
static void TBOnSafariProbe(CFNotificationCenterRef center, void *observer, CFStringRef name,
                            const void *object, CFDictionaryRef userInfo) {
    if (TBIsSpringBoard()) {
        // 桌面：记下「这一轮开始了」，3 秒后检查有没有人回答。
        gTBProbeSentAt = CFAbsoluteTimeGetCurrent();
        gTBProbeAnswered = NO;
        TBLog(@"probe", @"Safari 探针已发出，等待 3 秒……");
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            @try {
                if (gTBProbeAnswered) {
                    TBLog(@"probe", @"✔ Safari 探针有回应：Safari 进程确实加载了插件");
                } else {
                    TBLog(@"probe", @"✘ Safari 探针 %.1f 秒内没有回应：Safari 进程没有加载插件。"
                          @"两种可能：① Safari 根本没在运行 —— 先用 Safari 随便开一个网页，"
                          @"回到这里再点一次探针；② 在运行但没加载插件 —— 点「重启 Safari」，"
                          @"仍无回应就检查 Choicy / 越狱注入设置里有没有屏蔽 Safari",
                          CFAbsoluteTimeGetCurrent() - gTBProbeSentAt);
                }
            } @catch (__unused NSException *e) {}
        });
        return;
    }

    if (TBIsPreferences()) return;      // 设置进程自己不发回应

    // ★ 只有 Safari 才回应。
    //   插件也注入在 Battery / Thermal / SystemHealth 这些进程里，
    //   如果它们也回「alive」，那么「Safari 没加载插件」会被误判成「已加载」，
    //   探针就白做了。宁可只认 Safari 一个。
    if (!TBIsSafari()) return;

    TBLog(@"probe", @"收到探针，回应（进程 %@）", TBProcessName());

    // 1.2.3：顺手把「这个进程能不能读到开关、走的哪条通道、通知通道有没有就绪」
    // 一并报上去 —— 点一次探针就能刷新全部诊断，不用等重装或重启。
    @try {
        BOOL on = TBool(kDisableAutoFill);
        TBNoteSafariPrefState(TBPreferencesChannel(), on);
        if (TBStateChannelValid()) {
            TBLog(@"probe", @"状态通道已就绪（通知通道可用，开关=%@）", on ? @"开" : @"关");
        } else {
            TBLog(@"probe", @"状态通道未就绪：tbnetd / 桌面都还没发布过状态");
        }
    } @catch (__unused NSException *e) {}

    TBAnswerSafariProbe();
}

// 桌面：收到某进程的回应。
static void TBOnSafariAlive(CFNotificationCenterRef center, void *observer, CFStringRef name,
                            const void *object, CFDictionaryRef userInfo) {
    gTBProbeAnswered = YES;
    TBLog(@"probe", @"收到 Safari 进程回应（探针往返成功）");
    @try {
        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        // 保留已有的 hooks 数：这条回调只负责「有人回应」，
        // 不能把上一轮报上来的接管项数抹掉（1.2.2 就是这么把 20 抹成 0 的）。
        NSDictionary *old = [all[@"SafariAlive"] isKindOfClass:[NSDictionary class]] ? all[@"SafariAlive"] : nil;
        NSNumber *hooks = [old[@"hooks"] isKindOfClass:[NSNumber class]] ? old[@"hooks"] : @(0);
        all[@"SafariAlive"] = @{ @"time": @([[NSDate date] timeIntervalSince1970]),
                                 @"hooks": hooks };
        [all writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

// 桌面：Safari 报「这一轮装了几项 hook」。
static void TBOnSafariHookCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                const void *object, CFDictionaryRef userInfo) {
    @try {
        NSString *full = (__bridge NSString *)name;
        NSString *tail = [full substringFromIndex:
                          MIN((NSUInteger)TB_SAFARI_HOOKSP.length, full.length)];
        NSInteger count = [tail integerValue];
        if (count > 0) {
            // 有回应 + 有安装项 = 插件在 Safari 里活着，剩下的只是「钩的方法对不对」。
            gTBProbeAnswered = YES;
            TBLog(@"probe", @"Safari 报告已接管 %ld 项 hook", (long)count);
        } else {
            TBLog(@"probe", @"Safari 报告接管 0 项 —— 插件在，但一个类都没匹配上");
        }
        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];

        // 1.2.3：保留原来的「第一次有回应的时间」。1.2.2 里这里直接覆盖整条记录，
        // 而桌面的 alive 回调又会把 hooks 抹成 0 —— 诊断页于是显示
        // 「有过回应 · 接管 0 项」，和真实情况（20 项）正好相反。
        NSDictionary *old = [all[@"SafariAlive"] isKindOfClass:[NSDictionary class]] ? all[@"SafariAlive"] : nil;
        NSNumber *firstTime = [old[@"time"] isKindOfClass:[NSNumber class]] ? old[@"time"]
                                                                           : @([[NSDate date] timeIntervalSince1970]);
        all[@"SafariAlive"] = @{ @"time": firstTime,
                                 @"hooks": @(count),
                                 @"updated": @([[NSDate date] timeIntervalSince1970]) };
        [all writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

void TBNoteSafariLayerCount(int layer, NSInteger count) {
    if (layer < 0 || layer > 3) return;
    if (count < 0) count = 0;
    if (count > 20) count = 20;      // 只有「这一层有没有装到东西」有意义

    static NSInteger last[4] = { -1, -1, -1, -1 };
    if (last[layer] == count) return;      // 重试很多轮，数值没变就不重复发
    last[layer] = count;

    @try {
        NSString *name = [NSString stringWithFormat:@"%@%d/%ld", TB_SAFARI_LAYERP, layer, (long)count];
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)name, NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

// 桌面：Safari 报某一层装了多少项。
static void TBOnSafariLayerCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                 const void *object, CFDictionaryRef userInfo) {
    @try {
        NSString *full = (__bridge NSString *)name;
        if (full.length <= TB_SAFARI_LAYERP.length) return;
        NSString *tail = [full substringFromIndex:TB_SAFARI_LAYERP.length];
        NSArray *parts = [tail componentsSeparatedByString:@"/"];
        if (parts.count != 2) return;
        int layer = [parts[0] intValue];
        NSInteger count = [parts[1] integerValue];
        if (layer < 0 || layer > 3) return;

        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        NSMutableDictionary *layers = [all[@"SafariLayers"] isKindOfClass:[NSDictionary class]]
                                      ? [all[@"SafariLayers"] mutableCopy]
                                      : [NSMutableDictionary dictionary];
        layers[[NSString stringWithFormat:@"L%d", layer]] = @(count);
        all[@"SafariLayers"] = layers;
        [all writeToFile:path atomically:YES];

        TBLog(@"probe", @"Safari 第 %d 层接管 %ld 项", layer, (long)count);
    } @catch (__unused NSException *e) {}
}
