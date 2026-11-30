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
#include <dlfcn.h>
#include <sys/time.h>
#include <sys/stat.h>
#include <time.h>

// Safari 拦到一次补全时发给桌面的 Darwin 通知（见文件后部 TBNoteSafariBlocked）
#define TB_SAFARI_HIT @"com.zengyong.ios16toolbox/safarihit"
// Safari 把「能不能读到开关、走哪条通道」也通过通知名报给桌面（它写不了盘）
#define TB_SAFARI_DIAG_PREFIX @"com.zengyong.ios16toolbox/safaridiag/"
// Safari 装了几项 hook（0~40 按通知名编码）
#define TB_SAFARI_HOOKSP  @"com.zengyong.ios16toolbox/hooks/"
// 1.2.3：分层接管数（Safari 写不了盘，「哪一层装到了什么」只能靠通知带出来）
#define TB_SAFARI_LAYERP  @"com.zengyong.ios16toolbox/layer/"
// 1.7.0：温控服务（thermalmonitord）里的专用 dylib 报「装了几项」。
// 守护进程是 root，往 /var/mobile 写文件会把属主改成 root、反而弄坏别人的日志，
// 所以它一个字节都不写，只发这条通知，由桌面记进 status.plist。
#define TB_THERMAL_HOOKSP @"com.zengyong.ios16toolbox/thermal/"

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

// 时钟 App（com.apple.mobiletimer）。进程名是 MobileTimer，
// 不能用 bundle id 判定：注入的是 dylib，mainBundle 不一定还是宿主 App。
BOOL TBIsClockApp(void) {
    static int cached = -1;
    if (cached >= 0) return cached == 1;
    NSString *name = [[NSProcessInfo processInfo] processName];
    cached = [name isEqualToString:@"MobileTimer"] ? 1 : 0;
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
static const unsigned long long kTBLogLimit = 96 * 1024;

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

// ---------------------------------------------------------------------------
// 日志总开关（1.8.0）
//
// 用户要的是「真的能关掉」，不是占位开关。所以关闭之后：
//   · TBLog / TBLogThrottled 在第一行就返回，不格式化、不写盘、不抢锁；
//   · Safari 的探针上报（hook 数、分层数、拦截计数、通道诊断）也一并停掉 ——
//     那才是真正的开销来源：每开一次 Safari 要发几十条 Darwin 通知，
//     桌面每收到一条就要读一次 + 写一次 status.plist。
//
// 不关的东西：TBWriteHookStatus（进程启动时写一次「装了几项」）。
//   设置页那行「插件状态」完全靠它，用户明确要求保留；一次写盘可以忽略。
//
// 读值顺序：偏好文件 → 跨沙盒状态位。缓存进 gTBLogEnabled，
// 收到开关变更通知时由 TBLoggingInvalidate() 置 -1 重读 —— 切完立即生效。
// ---------------------------------------------------------------------------
static id TBReadPrefObjectForLog(NSString *key);
static NSNumber *TBStateValueForKeyForLog(NSString *key);

static int gTBLogEnabled = -1;             // -1 = 还没读过；0/1 = 已确定

BOOL TBLoggingEnabled(void) {
    int cached = gTBLogEnabled;
    if (cached >= 0) return cached == 1;

    // 缺省开：装过旧版本的人升级上来行为完全不变，新装的人也需要诊断能力。
    BOOL on = YES;
    @try {
        id value = TBReadPrefObjectForLog(kEnableLogging);
        if (!value) value = TBStateValueForKeyForLog(kEnableLogging);
        if ([value isKindOfClass:[NSNumber class]]) {
            on = [(NSNumber *)value boolValue];
        } else if ([value isKindOfClass:[NSString class]]) {
            NSString *s = [(NSString *)value lowercaseString];
            on = ([s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"]);
        }
    } @catch (__unused NSException *e) {
        on = YES;
    }

    gTBLogEnabled = on ? 1 : 0;
    return on;
}

void TBLoggingInvalidate(void) {
    gTBLogEnabled = -1;
}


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

// 磁盘上这份日志现在有多大。
// 1.6.6：以前 gTBLogBytes 只统计「本进程写进去的字节」，每个进程都从 0 起算，
// 几个进程（桌面 / 设置 / 时钟 / 后台服务）一起往同一个文件追加，
// 就永远碰不到上限 —— 真机上长到 109KB，比 96KB 的上限还大一截。
// 首次落盘时按真实文件大小起算，上限才是真的上限。
static unsigned long long TBLogFileSize(NSString *path) {
    NSDictionary *attr = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    id size = [attr isKindOfClass:[NSDictionary class]] ? attr[NSFileSize] : nil;
    return [size isKindOfClass:[NSNumber class]] ? [size unsignedLongLongValue] : 0;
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
    // 1.8.0：日志总开关关着时第一行就返回 —— 不格式化、不建锁、不碰磁盘。
    if (!TBLoggingEnabled()) return;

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
                // 按磁盘上的真实大小起算，往上加才可能触到上限。
                unsigned long long existing = TBLogFileSize(gTBLogActualPath);
                gTBLogBytes = existing ? existing : data.length;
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
                    unsigned long long existing = TBLogFileSize(gTBLogActualPath);
                    gTBLogBytes = existing ? existing : data.length;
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
    // 1.8.0：这里也先挡一道，省掉节流表的字典查找。
    if (!TBLoggingEnabled()) return;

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
    // 1.8.0：日志总开关也走这里。拨完开关下一次 TBLog 就会重读，
    // 不需要注销、不需要重启进程 —— 这是「真开关」的最低要求。
    TBLoggingInvalidate();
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
    return nil;
}

// 日志开关专用的两个读取包装。为什么不用现成的 TBReadPrefObject：
// 那个函数会把「走了哪条通道」写进 gTBPrefChannel，而那个值正是 Safari 诊断
// 里「通道 N」的来源。日志开关每读一次就把它改一次，会让通道诊断变成噪声。
static id TBReadPrefObjectForLog(NSString *key) {
    if (key.length == 0) return nil;
    return TBPrefFileDictionary()[key];
}

static NSNumber *TBStateValueForKeyForLog(NSString *key) {
    return TBStateValueForKey(key);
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

// ★ 1.4.0：删除了 1.2.6 引入的「开关判定 resolver」。
//   它只有一个使用者 —— 浮动 Dock 的 0.6 秒值快照；功能移除后没有调用方，
//   留着只是一层多余的函数指针判定。所有 getter 直接用 TBool()。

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
        // 工作日闹钟的开关可能刚被拨动：等 plist 落盘后重算一次。
        if (TBIsSpringBoard()) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                @try { TBWorkdayApplyNow(NO); } @catch (__unused NSException *e) {}
            });
        }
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
static void TBOnSafariHookCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                const void *object, CFDictionaryRef userInfo);
static void TBOnSafariLayerCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                 const void *object, CFDictionaryRef userInfo);
static void TBOnThermalDaemonCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                   const void *object, CFDictionaryRef userInfo);

void TBStartObservingPreferences(void) {
    @try {
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBOnPreferencesChanged,
                                        (__bridge CFStringRef)TB_CHANGED,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}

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

            // 安装项数（0~40，逐个注册，解析时直接取数字）。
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

            // 1.7.0：温控服务里的专用 dylib 报「接管了哪几项」（位掩码 0~63）。
            // 只有在开关打开、且温控服务被重启过之后才会有这条记录。
            for (int n = 0; n <= 63; n++) {
                NSString *name = [NSString stringWithFormat:@"%@%d", TB_THERMAL_HOOKSP, n];
                CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                                NULL,
                                                TBOnThermalDaemonCount,
                                                (__bridge CFStringRef)name,
                                                NULL,
                                                CFNotificationSuspensionBehaviorDeliverImmediately);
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

    // ★ 防重复（1.6.3）：同一个「类 + 方法 + 实例/类方法」只装一次。
    //
    //   这个安装器取原始实现用的是 class_getMethodImplementation —— 对同一个
    //   位置装第二次时，它拿到的「原始实现」就是我们上一次装进去的 block。
    //   而 block 的逻辑是「开关关着就转调原始实现」，于是开关一关就变成
    //   block 调自己 → 无限递归 → 栈溢出崩溃。这种崩法只在关掉开关那一刻
    //   发生，事后极难定位，所以在入口处彻底挡住。
    static NSMutableSet *hooked = nil;
    static dispatch_once_t hookedOnce;
    dispatch_once(&hookedOnce, ^{ hooked = [NSMutableSet set]; });
    NSString *token = [NSString stringWithFormat:@"%p/%s/%d",
                       (void *)cls, selName, asClassMethod ? 1 : 0];
    @synchronized (hooked) {
        if ([hooked containsObject:token]) return NO;
    }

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

    @synchronized (hooked) { [hooked addObject:token]; }   // 只有真装上了才登记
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

// ★ 1.4.0：删除了 TBHookIntegerGetterLive / TBHookBoolGetterLive。
//   它们是「值每次现算」的 getter 安装器，唯一使用者是浮动 Dock 的
//   recentsEnabled / maxSuggestions。功能移除后无人调用，一并删除，
//   避免留下两套并行的 hook 安装路径。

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
    //    1.8.0：日志总开关关着就不报。这个计数纯粹是给人看的，
    //    hook 本身照常拦截，功能一点都不受影响。
    if (!TBLoggingEnabled()) return;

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
    if (!TBLoggingEnabled()) return;   // 1.8.0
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
    // 1.8.0：日志关着就不报「Safari 走哪条通道」。这是纯诊断信息，
    // 不影响功能（开关值本身走的是另一条通道，照常工作）。
    if (!TBLoggingEnabled()) return;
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
    if (!TBLoggingEnabled()) return;   // 1.8.0：日志关着就不累计「拦截了几次」
    int count = __sync_add_and_fetch(&gTBSafariHitCount, 1);
    if (count != 1 && (count % 5) != 0) return;   // 第一次立刻落盘，之后每 5 次一次
    TBWriteSafariHitCount(count);
}

#pragma mark - Safari 诊断上报

void TBNoteSafariHookCount(NSInteger count) {
    // 1.8.0：日志总开关关着就整条链路静默 —— 这才是「日志探针」真正的开销：
    // 每开一次 Safari 要按 18→35 报十几条 Darwin 通知，桌面每条都要读+写一次状态文件。
    if (!TBLoggingEnabled()) return;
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

// 桌面：Safari 报「这一轮装了几项 hook」。
static void TBOnSafariHookCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                const void *object, CFDictionaryRef userInfo) {
    // 1.8.0：日志关着时，即使还有残留的旧 Safari 进程在发通知，也一律不记账、不写盘。
    if (!TBLoggingEnabled()) return;
    @try {
        NSString *full = (__bridge NSString *)name;
        NSString *tail = [full substringFromIndex:
                          MIN((NSUInteger)TB_SAFARI_HOOKSP.length, full.length)];
        NSInteger count = [tail integerValue];

        // 日志只写「装完之后」的那一个数字。
        // Safari 是按需分批装 hook 的：18→19→…→35，每装一批报一次，
        // 直接写就是十几行刷屏（1.6.5 每开一次 Safari 都刷一遍），
        // 而真正有意义的只有最后一个数字。
        // 防抖窗口给足 60 秒：Safari 的装配间隔实测 2~10 秒，窗口太短等于没防抖。
        // 期间又来了新数字就作废这一次，由最后一次自己写。
        // 状态文件仍然每次都写 —— 诊断页的「读到于」要准，不靠这行日志。
        static NSUInteger settleToken = 0;
        settleToken++;
        NSUInteger myToken = settleToken;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(60.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (myToken != settleToken) return;      // 又来新数字了，交给它写
            if (count > 0) {
                TBLog(@"safari", @"Safari 报告已接管 %ld 项 hook", (long)count);
            } else {
                TBLog(@"safari", @"Safari 报告接管 0 项 —— 插件在，但一个类都没匹配上");
            }
        });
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
    if (!TBLoggingEnabled()) return;   // 1.8.0：日志关着就不报分层数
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
    if (!TBLoggingEnabled()) return;   // 1.8.0：日志关着时不记账、不写盘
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
        // 不再往主日志里写一行：这四层每装一项就发一次通知，日志会被刷满。
        // 数值已经在上面的 SafariLayers 里，诊断页直接读它。
    } @catch (__unused NSException *e) {}
}

// 桌面：温控服务里的专用 dylib 报「接管了哪几项」。
//
// 这是唯一能证明「不降亮度 / 不降频」真的接管的凭据 —— 用户没有热到降频时
// 是看不出效果的。所以它报的是位掩码而不是个数：只装上「配置表」那一条时
// 个数也是 1，看上去像成功，实际上降频没关；分项列出来才分得清。
static NSString *TBThermalItemName(NSInteger bit) {
    switch (bit) {
        case 0:  return @"背光表（不再越热越暗）";
        case 1:  return @"温控决策（模拟正常温度）";
        case 2:  return @"温控决策（不执行降温动作）";
        case 3:  return @"温控决策（不模拟轻度过热）";
        case 4:  return @"温控决策（不上报功率遥测）";
        case 5:  return @"温度事件（不再交给上层）";
        default: return nil;
    }
}

static void TBOnThermalDaemonCount(CFNotificationCenterRef center, void *observer, CFStringRef name,
                                   const void *object, CFDictionaryRef userInfo) {
    @try {
        NSString *full = (__bridge NSString *)name;
        if (full.length <= TB_THERMAL_HOOKSP.length) return;
        NSInteger mask = [[full substringFromIndex:TB_THERMAL_HOOKSP.length] integerValue];
        if (mask < 0 || mask > 63) return;

        NSMutableArray *items = [NSMutableArray array];
        for (NSInteger bit = 0; bit < 6; bit++) {
            if ((mask & (1 << bit)) == 0) continue;
            NSString *text = TBThermalItemName(bit);
            if (text.length) [items addObject:text];
        }

        NSString *path = TBHookStatusPath();
        NSMutableDictionary *all = [NSMutableDictionary dictionaryWithContentsOfFile:path];
        if (!all) all = [NSMutableDictionary dictionary];
        all[@"ThermalDaemon"] = @{ @"mask": @(mask),
                                   @"count": @(items.count),
                                   @"items": items,
                                   @"time": @([[NSDate date] timeIntervalSince1970]) };
        [all writeToFile:path atomically:YES];

        // 每次温控服务重启才报一次，不会刷屏。
        TBLog(@"thermal", @"温控服务（thermalmonitord）已接管 %ld 项：%@",
              (long)items.count,
              items.count ? [items componentsJoinedByString:@"、"] : @"一项都没装上");
    } @catch (__unused NSException *e) {}
}

#pragma mark - 工作日（含调休）闹钟

// ─────────────────────────────────────────────────────────────────────────────
//  1.6.0 实现说明（改之前请先读完这一段）
//
//  repeatSchedule 是 7 个 weekday 位（**周一 = bit0 … 周日 = bit6**），系统每到
//  一个 weekday 就按「这一位是 1 吗」决定响不响。它表达不了「法定节假日」
//  这种按日期变化的东西。
//
//  ★ 1.6.2 修正：1.6.0/1.6.1 这里写成了「周日 = bit0」，整整错一位。
//    证据有两条，都指向「周一 = bit0」：
//      ① 时钟自己的重复页用 -maskForRow: 算勾选，
//         公式是 1 << ((row + firstWeekday + 5) % 7)；周一（firstWeekday=1 时
//         row=1）算出 1<<0，周日（row=0）算出 1<<6；
//      ② 1.6.1 实机现象：工作日（周一~周五）算出来的掩码 0x3E 被时钟显示成
//         「周二 周三 周四 周五 周六」，正好整体后移一天；同时周一 5:40 不响。
//         错一位 → 周一的结果被写进了周二的位，周一那位永远是 0。
//    现在的换算：周一(weekday=2) → bit0，周日(weekday=1) → bit6，
//    即 bit = (weekday + 5) % 7。
//
//  但未来 7 天恰好把 7 个 weekday 各覆盖一次，于是：
//        第 i 天要不要响  →  写进「第 i 天那个 weekday」的位
//  这样算出来的掩码能让接下来 7 天全部正确。每过一天窗口往前滑一天，
//  重算一次即可。任何时刻重算都是对的 —— 不依赖「闹钟响过之后」这个时间点，
//  也不依赖深夜定时器（设备睡着时定时器根本不走）。
//
//  好处：闹钟在时钟里永远是「开着」的，跟 iOS 27 原生的表现一致 ——
//  假期只是不响，并不是被关掉。1.5.x 那种偷偷关开关的做法会被用户看见，
//  也会跟手动操作打架，已经废弃。
//
//  唯一表达不了的是「未来 7 天全是休息日」（国庆 + 中秋可能连休 8 天）：
//  那时掩码是 0，而 0 = 不重复 = 一次性闹钟，语义会被改坏。
//  这种情况退回「周一至周五 + 临时静音」，并且只静音我们之前开着的那些，
//  用户在时钟里主动关掉的不会被我们打开。
//
//  两个进程的分工：
//    · 时钟 App 只负责「让用户选」和「记下 ID」（HooksClock.m），
//      不读节假日表、不算掩码 —— 它是沙盒进程，少碰一样东西少一份风险；
//    · 桌面负责算掩码、写回闹钟。
// ─────────────────────────────────────────────────────────────────────────────

// 固定按北京时间判定：节假日表本身就是按北京时间排的日期。
static NSCalendar *TBWorkdayCalendar(void) {
    static NSCalendar *cal = nil;
    if (cal) return cal;
    @try {
        cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        NSTimeZone *tz = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        if (tz) cal.timeZone = tz;
    } @catch (__unused NSException *e) {}
    return cal;
}

static NSString *TBWorkdayDateKey(NSDate *date) {
    NSCalendar *cal = TBWorkdayCalendar();
    if (!cal || !date) return nil;
    @try {
        NSDateComponents *c = [cal components:(NSCalendarUnitYear | NSCalendarUnitMonth |
                                               NSCalendarUnitDay)
                                      fromDate:date];
        return [NSString stringWithFormat:@"%04ld-%02ld-%02ld",
                (long)c.year, (long)c.month, (long)c.day];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 读 tbnetd 写下的节假日表。用文件修改时间做缓存：没更新就不重新解析。
static NSDictionary *TBHolidayDays(void) {
    static NSDictionary *cached = nil;
    static NSTimeInterval cachedMTime = 0;
    static CFAbsoluteTime cachedAt = 0;

    NSString *path = TB_HOLIDAY_PATH;
    NSTimeInterval mtime = 0;
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) == 0) mtime = (NSTimeInterval)st.st_mtimespec.tv_sec;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cached && mtime == cachedMTime && (now - cachedAt) < 600.0) return cached;

    cachedAt = now;
    cachedMTime = mtime;
    cached = nil;
    @try {
        NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:path];
        id days = [root isKindOfClass:[NSDictionary class]] ? root[@"days"] : nil;
        if ([days isKindOfClass:[NSDictionary class]]) cached = days;
    } @catch (__unused NSException *e) {}
    return cached;
}

// 有数据的日子以数据为准（1 = 放假，0 = 调休上班）；没有数据按周一到周五。
static BOOL TBWorkdayIsWorkday(NSDate *date, NSDictionary *days) {
    if (!date) return NO;

    NSString *key = TBWorkdayDateKey(date);
    id value = (key && days) ? days[key] : nil;
    if ([value isKindOfClass:[NSNumber class]]) return ![value boolValue];

    NSCalendar *cal = TBWorkdayCalendar();
    if (!cal) return NO;
    NSInteger weekday = [cal component:NSCalendarUnitWeekday fromDate:date];
    return (weekday >= 2 && weekday <= 6);
}

// NSCalendar 的 weekday：1 = 周日 … 7 = 周六。
// MTAlarmRepeatSchedule：**周一 = 1<<0 … 周日 = 1<<6**（见上面 1.6.2 的说明）。
static uint64_t TBWorkdayWeekdayBit(NSDate *date) {
    NSCalendar *cal = TBWorkdayCalendar();
    if (!cal || !date) return 0;
    NSInteger weekday = [cal component:NSCalendarUnitWeekday fromDate:date];
    if (weekday < 1 || weekday > 7) return 0;
    return (uint64_t)1 << ((weekday + 5) % 7);
}

// 「周一至周五」的掩码定义在 Toolbox.h（时钟进程也要用）。

uint64_t TBWorkdayMaskForNextSevenDays(void) {
    NSCalendar *cal = TBWorkdayCalendar();
    if (!cal) return TB_WORKDAY_MASK_WEEKDAYS;   // 日历都拿不到：按周一到周五
    NSDictionary *days = TBHolidayDays();
    NSDate *now = [NSDate date];

    uint64_t mask = 0;
    for (NSInteger i = 0; i < 7; i++) {
        NSDate *day = [cal dateByAddingUnit:NSCalendarUnitDay value:i toDate:now options:0];
        if (!day) continue;
        if (!TBWorkdayIsWorkday(day, days)) continue;
        mask |= TBWorkdayWeekdayBit(day);
    }
    return mask;
}

// ---------------------------------------------------------------------------
// 标记集合：走 cfprefsd，不直接开文件。
//
// 时钟 App 是沙盒进程，直接读写 /var/mobile/Library/Preferences 下的
// 别人的文件会被拒；cfprefsd 在沙盒外，代为读写就没有这个问题，
// 而且顺带解决了两个进程之间的缓存一致性。
// ---------------------------------------------------------------------------

// 上一次是从哪条路径读到的（写进状态文件，诊断页显示）。
//   0 = 还没读过   1 = cfprefsd   2 = 直读 plist 文件   3 = 两条都空
static int gTBWorkdayPrefSource = 0;

static id TBWorkdayPrefCopy(CFStringRef key) {
    if (!key) return nil;
    CFStringRef domain = (__bridge CFStringRef)TB_WORKDAY_DOMAIN;

    // 只有「哪些闹钟勾了工作日」这一项才值得记录读取路径：
    // 「muted」这个键本来就常常不存在（没有闹钟被临时静音时），
    // 把它也算进去会让诊断误报「两条路径都读不到」。
    BOOL tracking = CFEqual(key, CFSTR("ids"));

    id result = nil;
    @try {
        CFPreferencesAppSynchronize(domain);
        CFPropertyListRef value = CFPreferencesCopyAppValue(key, domain);
        if (value) result = (__bridge_transfer id)value;
    } @catch (__unused NSException *e) {}
    if (result) { if (tracking) gTBWorkdayPrefSource = 1; return result; }

    // ★ 1.6.3 兜底：直接读文件。
    //
    //   「哪些闹钟选了工作日（含调休）」是时钟进程写的、桌面进程读的 ——
    //   两个都是沙盒进程，中间只靠 cfprefsd 这一个自定义域传递。万一
    //   cfprefsd 只让写方那一侧看见（沙盒策略按 bundle 区分），桌面读到的
    //   就永远是空集合：功能一声不响地完全不生效，日志里也看不出异常。
    //
    //   桌面（SpringBoard）对 /var/mobile/Library/Preferences 有读权限，
    //   所以文件这一条是通的，从这里读到的值同样可信。
    @try {
        NSString *path = [NSString stringWithFormat:
                          @"/var/mobile/Library/Preferences/%@.plist", TB_WORKDAY_DOMAIN];
        NSDictionary *file = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([file isKindOfClass:[NSDictionary class]]) {
            id value = file[(__bridge NSString *)key];
            if (value) { if (tracking) gTBWorkdayPrefSource = 2; return value; }
        }
    } @catch (__unused NSException *e) {}

    if (tracking) gTBWorkdayPrefSource = 3;
    return nil;
}

static void TBWorkdayPrefSet(CFStringRef key, id value) {
    if (!key) return;
    CFStringRef domain = (__bridge CFStringRef)TB_WORKDAY_DOMAIN;
    @try {
        // CFPreferences 要的是不可变容器；传可变对象进去虽然能用，
        // 但语义上不可靠，统一 copy 一份再写。
        id safe = value;
        if ([value isKindOfClass:[NSMutableArray class]] ||
            [value isKindOfClass:[NSMutableDictionary class]]) {
            safe = [value copy];
        }
        if (safe) {
            CFPreferencesSetAppValue(key, (__bridge CFPropertyListRef)safe, domain);
        } else {
            CFPreferencesSetAppValue(key, NULL, domain);
        }
        CFPreferencesAppSynchronize(domain);
    } @catch (__unused NSException *e) {}
}

// 只保留字符串，避免历史数据里混进别的类型把后面搞崩。
static NSArray *TBWorkdayCleanArray(id value) {
    if (![value isKindOfClass:[NSArray class]]) return @[];
    NSMutableArray *out = [NSMutableArray array];
    for (id item in (NSArray *)value) {
        if ([item isKindOfClass:[NSString class]] && [(NSString *)item length]) {
            [out addObject:item];
        }
    }
    return out;
}

NSArray<NSString *> *TBWorkdayMarkedIDs(void) {
    return (NSArray<NSString *> *)TBWorkdayCleanArray(TBWorkdayPrefCopy(CFSTR("ids")));
}

static NSArray *TBWorkdayMutedIDs(void) {
    return TBWorkdayCleanArray(TBWorkdayPrefCopy(CFSTR("muted")));
}

static void TBWorkdaySetMutedIDs(NSArray *ids) {
    TBWorkdayPrefSet(CFSTR("muted"), ids ?: @[]);
}

BOOL TBWorkdayAlarmMarked(NSString *alarmID) {
    if (![alarmID isKindOfClass:[NSString class]] || !alarmID.length) return NO;
    return [TBWorkdayMarkedIDs() containsObject:alarmID];
}

void TBWorkdayMarkAlarm(NSString *alarmID, BOOL marked) {
    if (![alarmID isKindOfClass:[NSString class]] || !alarmID.length) return;

    NSMutableArray *ids = [TBWorkdayMarkedIDs() mutableCopy];
    BOOL has = [ids containsObject:alarmID];
    if (marked == has) return;

    if (marked) [ids addObject:alarmID];
    else        [ids removeObject:alarmID];
    // 只作 1.6.3 及以前的兜底：时钟是沙盒进程，这次写入很可能只落在自己的
    // 容器里，桌面读不到。1.6.4 起真正管用的是闹钟身上的标记位，这里写不进去
    // 也不影响功能，所以不再做「写完回读」的告警（只会误导）。
    TBWorkdayPrefSet(CFSTR("ids"), ids);

    // 立刻让桌面重算：用户点完就在等效果，不能等 30 分钟心跳。
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_NOTIFY_WORKDAY_CHANGED,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

BOOL TBWorkdayFeatureEnabled(void) {
    // 这个函数会在时钟的 cellForRow 里被一行一行地问，读偏好的开销
    // （两趟 XPC）不能每次都付，所以缓存 2 秒。
    // 拨完开关两秒内打开时钟看不到变化的概率极低，真遇到再刷新一次即可。
    static int cached = -1;
    static CFAbsoluteTime cachedAt = 0;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (cached >= 0 && (now - cachedAt) < 2.0) return (cached == 1);

    int value = 1;          // 读不到偏好时按「开」处理
    @try {
        if (TBPreferencesChannel() != 0) value = TBool(kWorkdayAlarm) ? 1 : 0;
    } @catch (__unused NSException *e) {
        value = 1;
    }

    cached = value;
    cachedAt = now;
    return (value == 1);
}

// ---------------------------------------------------------------------------
// MobileTimer 访问
// ---------------------------------------------------------------------------

static id TBAlarmManagerInstance(void) {
    static id mgr = nil;
    static CFAbsoluteTime lastTry = 0;

    if (mgr) return mgr;

    // 失败绝不能被永久记住：桌面刚起来时 MobileTimer 可能还没 dlopen 进来，
    // 那次取到的 nil 只是「暂时没有」。允许重试，但 120 秒内只试一次。
    CFAbsoluteTime nowTime = CFAbsoluteTimeGetCurrent();
    if (lastTry > 0 && (nowTime - lastTry) < 120.0) return nil;
    lastTry = nowTime;

    @try {
        if (!NSClassFromString(@"MTAlarmManager")) {
            dlopen("/System/Library/PrivateFrameworks/MobileTimer.framework/MobileTimer", RTLD_LAZY);
        }
        Class cls = NSClassFromString(@"MTAlarmManager");
        if (!cls) return nil;

        SEL shared = NSSelectorFromString(@"sharedManager");
        if ([cls respondsToSelector:shared]) {
            mgr = ((id (*)(id, SEL))objc_msgSend)(cls, shared);
        }
        if (!mgr) mgr = [[cls alloc] init];
    } @catch (__unused NSException *e) {
        mgr = nil;
    }
    return mgr;
}

// 取「全部闹钟」（**包括已经被关掉的那些**）。
//
// ★ 绝对不能用 nextAlarmsForDateSync: 一族接口枚举：它们只返回启用中的闹钟，
//   被关掉的那个会从列表里消失，于是永远也开不回来（静默失败）。
//   -alarms 返回全部闹钟，只认这一族；拿不到就让功能不生效，绝不猜。
static NSArray *TBAlarmArray(id mgr, BOOL *available) {
    if (available) *available = NO;
    if (!mgr) return nil;

    NSArray *propertyNames = @[ @"alarms", @"cachedAlarms", @"allAlarms" ];
    for (NSString *name in propertyNames) {
        SEL sel = NSSelectorFromString(name);
        if (![mgr respondsToSelector:sel]) continue;
        @try {
            id value = ((id (*)(id, SEL))objc_msgSend)(mgr, sel);
            if ([value isKindOfClass:[NSArray class]]) {
                if (available) *available = YES;
                return value;      // 空数组也是有效结果，不再往下猜
            }
        } @catch (__unused NSException *e) {}
    }

    SEL syncSel = NSSelectorFromString(@"alarmsSyncIncludingSleepAlarm:");
    if ([mgr respondsToSelector:syncSel]) {
        @try {
            NSMethodSignature *sig = [mgr methodSignatureForSelector:syncSel];
            if (sig && sig.numberOfArguments == 3) {
                const char *type = [sig getArgumentTypeAtIndex:2];
                if (type && (type[0] == 'B' || type[0] == 'c')) {
                    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
                    inv.target = mgr;
                    inv.selector = syncSel;
                    BOOL includeSleep = NO;
                    [inv setArgument:&includeSleep atIndex:2];
                    [inv invoke];
                    __unsafe_unretained id value = nil;
                    [inv getReturnValue:&value];
                    if ([value isKindOfClass:[NSArray class]]) {
                        if (available) *available = YES;
                        return value;
                    }
                }
            }
        } @catch (__unused NSException *e) {}
    }

    return nil;
}

// 第一次读可能还是空缓存：让 manager 去拉一次，稍后重试。
static BOOL TBAlarmKickLoad(id mgr) {
    if (!mgr) return NO;
    NSArray *names = @[ @"loadAlarms", @"refreshAlarmsIfNeeded", @"refreshAlarms" ];
    for (NSString *name in names) {
        SEL sel = NSSelectorFromString(name);
        if (![mgr respondsToSelector:sel]) continue;
        @try {
            NSMethodSignature *sig = [mgr methodSignatureForSelector:sel];
            if (!sig || sig.numberOfArguments != 2) continue;   // 只要无参的
            ((void (*)(id, SEL))objc_msgSend)(mgr, sel);
            return YES;
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

static NSString *TBAlarmID(id alarm) {
    if (!alarm) return nil;
    SEL sel = NSSelectorFromString(@"alarmIDString");
    if (![alarm respondsToSelector:sel]) return nil;
    @try {
        id value = ((id (*)(id, SEL))objc_msgSend)(alarm, sel);
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}

static BOOL TBAlarmIsEnabled(id alarm) {
    if (!alarm) return NO;
    SEL sel = NSSelectorFromString(@"isEnabled");
    if (![alarm respondsToSelector:sel]) return NO;
    @try {
        return ((BOOL (*)(id, SEL))objc_msgSend)(alarm, sel);
    } @catch (__unused NSException *e) {
        return NO;
    }
}

static uint64_t TBAlarmRepeatSchedule(id alarm) {
    if (!alarm) return 0;
    SEL sel = NSSelectorFromString(@"repeatSchedule");
    if (![alarm respondsToSelector:sel]) return 0;
    @try {
        return ((uint64_t (*)(id, SEL))objc_msgSend)(alarm, sel);
    } @catch (__unused NSException *e) {
        return 0;
    }
}

static void TBSetRepeatMaskOn(id mutable, uint64_t mask) {
    SEL sel = NSSelectorFromString(@"setRepeatSchedule:");
    if (![mutable respondsToSelector:sel]) return;
    @try {
        ((void (*)(id, SEL, uint64_t))objc_msgSend)(mutable, sel, mask);
    } @catch (__unused NSException *e) {}
}

static void TBSetEnabledOn(id mutable, BOOL enabled) {
    SEL sel = NSSelectorFromString(@"setEnabled:");
    if (![mutable respondsToSelector:sel]) return;
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(mutable, sel, enabled);
    } @catch (__unused NSException *e) {}
}

// mutableCopy → 改字段 → 交给 mobiletimerd。
//
// ★ 一次 XPC 里把要改的字段全改掉：updateAlarm 是异步的，如果分两次发，
//   第二次是基于旧快照的 mutableCopy，会把第一次的改动覆盖回去。
//
// 参数按方法签名逐个填：
//   · 第 2 个参数必须是对象（闹钟本身），否则这个方法不能用；
//   · block 参数（类型编码 @?）填一个空 block —— 有的版本内部会无条件调用它，
//     传 nil 会在 mobiletimerd 里崩；
//   · 其它对象参数填 nil，非对象参数（source 这类枚举）填全 0。
static BOOL TBAlarmApply(id mgr, id alarm, void (^mutate)(id mutable)) {
    if (!mgr || !alarm || !mutate) return NO;

    id mutable = nil;
    @try {
        if ([alarm respondsToSelector:@selector(mutableCopy)]) mutable = [alarm mutableCopy];
    } @catch (__unused NSException *e) {}
    if (!mutable) return NO;

    @try {
        mutate(mutable);
    } @catch (__unused NSException *e) {
        return NO;
    }

    NSArray *names = @[ @"updateAlarm:",
                        @"updateAlarm:withCompletion:",
                        @"updateAlarm:completion:",
                        @"updateAlarm:withCompletion:source:" ];
    for (NSString *name in names) {
        SEL sel = NSSelectorFromString(name);
        if (![mgr respondsToSelector:sel]) continue;
        @try {
            NSMethodSignature *sig = [mgr methodSignatureForSelector:sel];
            if (!sig || sig.numberOfArguments < 3) continue;

            const char *firstType = [sig getArgumentTypeAtIndex:2];
            if (!firstType || firstType[0] != '@') continue;      // 第一个参数不是闹钟对象

            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            inv.target = mgr;
            inv.selector = sel;
            id argument = mutable;
            [inv setArgument:&argument atIndex:2];

            for (NSUInteger i = 3; i < sig.numberOfArguments; i++) {
                const char *type = [sig getArgumentTypeAtIndex:i];
                if (type && type[0] == '@' && type[1] == '?') {
                    id completion = ^(id unused) {};
                    [inv setArgument:&completion atIndex:i];
                } else if (type && (type[0] == '@' || type[0] == '#')) {
                    id nilArgument = nil;
                    [inv setArgument:&nilArgument atIndex:i];
                } else {
                    unsigned long long zero = 0;
                    [inv setArgument:&zero atIndex:i];
                }
            }
            [inv invoke];
            return YES;
        } @catch (__unused NSException *e) {}
    }
    return NO;
}

static NSDictionary *TBWorkdayAlarmMap(NSArray *alarms) {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    if (![alarms isKindOfClass:[NSArray class]]) return map;
    for (id alarm in alarms) {
        NSString *aid = TBAlarmID(alarm);
        if (aid.length) map[aid] = alarm;
    }
    return map;
}

// ---------------------------------------------------------------------------
// 状态文件（设置页读它显示「今天/明天」和「识别到几个」）
// ---------------------------------------------------------------------------

// 诊断用：这一轮读到几个闹钟、其中几个带标记位、最后写进去的掩码是什么。
// 只写进状态文件，稳态不重复落盘，不产生日志噪音。
static NSInteger gTBWorkdayAlarmCount = 0;
static NSInteger gTBWorkdayFlagCount = 0;
static NSInteger gTBWorkdayAdopted = 0;
static uint64_t  gTBWorkdayWrittenMask = 0;

// 上一轮看到的各闹钟掩码（认领时当基线）。每轮开头先把上一轮的取出来，
// 再把这一轮观察到的存盘 —— 顺序反了就等于「跟本轮自己比」，永远看不出变化。
static NSDictionary *gTBWorkdaySnapPrev = nil;

void TBWorkdayRecordStatus(NSString *todayKey, BOOL todayWorkday,
                           NSString *targetKey, BOOL targetWorkday,
                           BOOL alarmOn, NSInteger matched,
                           NSInteger changed, NSString *note) {
    @try {
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        if ([todayKey isKindOfClass:[NSString class]]) info[@"today"] = todayKey;
        info[@"todayWorkday"] = @(todayWorkday);
        if ([targetKey isKindOfClass:[NSString class]]) info[@"target"] = targetKey;
        info[@"targetWorkday"] = @(targetWorkday);
        info[@"alarmOn"] = @(alarmOn);
        info[@"matched"] = @(matched);
        info[@"changed"] = @(changed);
        info[@"prefSource"] = @(gTBWorkdayPrefSource);
        // 这一轮到底看到了什么：闹钟总数 / 带标记位的个数 / 刚认领的个数 /
        // 实际写下去的掩码。诊断页靠这几个数字判断「标记位留没留住」。
        info[@"alarmCount"] = @(gTBWorkdayAlarmCount);
        info[@"flagCount"] = @(gTBWorkdayFlagCount);
        info[@"adopted"] = @(gTBWorkdayAdopted);
        if (gTBWorkdayWrittenMask) info[@"mask"] = @(gTBWorkdayWrittenMask);
        info[@"time"] = @([[NSDate date] timeIntervalSince1970]);
        if ([note isKindOfClass:[NSString class]] && note.length) info[@"note"] = note;

        NSString *path = TB_WORKDAY_STATUS_PATH;
        // 稳态（结论没变）就不写盘：这个函数每 30 分钟会被调一次，
        // 不比较就会变成一天 48 次无意义的写入。
        NSDictionary *old = [NSDictionary dictionaryWithContentsOfFile:path];
        if ([old isKindOfClass:[NSDictionary class]] && old.count) {
            BOOL same = (old.count == info.count);
            if (same) {
                for (NSString *key in info) {
                    if ([key isEqualToString:@"time"]) continue;
                    if (![old[key] isEqual:info[key]]) { same = NO; break; }
                }
            }
            if (same) {
                for (NSString *key in old) {
                    if ([key isEqualToString:@"time"]) continue;
                    if (!info[key]) { same = NO; break; }
                }
            }
            if (same) return;
        }

        if ([info writeToFile:path atomically:YES]) chmod(path.UTF8String, 0644);
    } @catch (__unused NSException *e) {}
}

// ---------------------------------------------------------------------------
// 主应用逻辑
// ---------------------------------------------------------------------------

static BOOL gTBWorkdayApplying = NO;

// 列表里找不到的 ID 不能马上删：刚标记的闹钟可能还没落进 mobiletimerd
// （标记是保存后 0.6 秒才写的，这一轮可能正好卡在中间）。
// 连续两轮（≈ 1 小时）都找不到，才当作用户真的删掉了。
static NSMutableDictionary *gTBWorkdayMiss = nil;

// 时钟最近一次报「我勾了某个闹钟」的时间点（0 = 没报过）。
// 刚报完桌面却一个带标记的闹钟都找不到 → 问题在「标记没落进闹钟」，
// 而不是「桌面没跑」，这句话能直接省掉一轮排查。
static CFAbsoluteTime gTBWorkdayMarkAnnouncedAt = 0;

// 三种「提前返回」每 30 分钟都会被走到一次，每轮都写就成了噪音；
// 但完全不写，出问题时又没法判断卡在哪一步。折中：结论变了才写一行。
static void TBWorkdayLogState(NSString *state) {
    static NSString *last = nil;
    if (state.length == 0) {          // 传 nil = 这一轮正常跑通了，忘掉上次的结论
        last = nil;
        return;
    }
    if (last && [last isEqualToString:state]) return;
    last = state;
    TBLog(@"workday", @"%@", state);
}

static BOOL TBWorkdayShouldDropID(NSString *alarmID) {
    if (![alarmID isKindOfClass:[NSString class]] || !alarmID.length) return YES;
    if (!gTBWorkdayMiss) gTBWorkdayMiss = [NSMutableDictionary dictionary];
    NSInteger miss = [gTBWorkdayMiss[alarmID] integerValue] + 1;
    gTBWorkdayMiss[alarmID] = @(miss);
    return miss >= 2;
}

// ---- 桌面自己维护的「受管闹钟」名单（普通文件，最稳）----
//
// 时钟那边仍然会往自己的偏好域里写一份（它自己读得回来，用来画勾），
// 但桌面**不再依赖**那份数据：沙盒进程之间读不到对方的自定义偏好域，
// 这一点 1.6.3 已经在真机上证实过了。
static NSArray<NSString *> *TBWorkdayDesktopIDs(void) {
    @try {
        id raw = [NSArray arrayWithContentsOfFile:TB_WORKDAY_IDS_PATH];
        if ([raw isKindOfClass:[NSArray class]]) return (NSArray<NSString *> *)raw;

        // 第一次用这个版本：把旧式偏好域里的名单搬过来（可能本来就是空的）。
        NSArray *legacy = TBWorkdayMarkedIDs();
        if (legacy.count) {
            [legacy writeToFile:TB_WORKDAY_IDS_PATH atomically:YES];
            chmod(TB_WORKDAY_IDS_PATH.UTF8String, 0644);
            return legacy;
        }
    } @catch (__unused NSException *e) {}
    return @[];
}

static void TBWorkdaySetDesktopIDs(NSArray *ids) {
    @try {
        NSArray *safe = [ids isKindOfClass:[NSArray class]] ? ids : @[];
        if ([safe writeToFile:TB_WORKDAY_IDS_PATH atomically:YES]) {
            chmod(TB_WORKDAY_IDS_PATH.UTF8String, 0644);
        }
    } @catch (__unused NSException *e) {}
}

// ---- 掩码快照：只用来判断「这个闹钟的掩码是不是刚刚变了」----
static NSDictionary *TBWorkdayMasksRead(void) {
    @try {
        id raw = [NSDictionary dictionaryWithContentsOfFile:TB_WORKDAY_MASKS_PATH];
        if ([raw isKindOfClass:[NSDictionary class]]) return raw;
    } @catch (__unused NSException *e) {}
    return nil;
}

// 只在真的变了才写盘（稳态零写入）。
static void TBWorkdayMasksSave(NSDictionary *masks) {
    if (![masks isKindOfClass:[NSDictionary class]] || masks.count == 0) return;
    @try {
        if ([TBWorkdayMasksRead() isEqualToDictionary:masks]) return;
        if ([masks writeToFile:TB_WORKDAY_MASKS_PATH atomically:YES]) {
            chmod(TB_WORKDAY_MASKS_PATH.UTF8String, 0644);
        }
    } @catch (__unused NSException *e) {}
}

// 多条候选时用「最后修改时间」挑最近的那一条（MTAlarm 上一般都有）。
// 拿不到这个字段就返回 nil —— 宁可不动，也不要随便挑一条去改。
static id TBWorkdayNewestAlarm(NSArray *alarms) {
    id best = nil;
    NSTimeInterval bestTime = -1;
    SEL sel = NSSelectorFromString(@"lastModifiedDate");
    for (id alarm in alarms) {
        @try {
            if (![alarm respondsToSelector:sel]) return nil;
            id value = ((id (*)(id, SEL))objc_msgSend)(alarm, sel);
            if (![value isKindOfClass:[NSDate class]]) return nil;
            NSTimeInterval t = [(NSDate *)value timeIntervalSince1970];
            if (t > bestTime) { bestTime = t; best = alarm; }
        } @catch (__unused NSException *e) {
            return nil;
        }
    }
    return best;
}

// 「标记位被系统洗掉」时的兜底识别（1.6.5）。
//
// 1.6.3 的真机证据说明了一件事：时钟把「周一至周五」（0x1F）写进闹钟**是能**
// 落进 mobiletimerd 的 —— 那时列表里那条闹钟就显示成「每个工作日」。所以即使
// iOS 在保存时把第 20 位的标记位洗掉，低 7 位仍然原样在。
//
// 于是换个认法：时钟刚报过「我保存了一次」，就去闹钟列表里找那条**正好是
// 周一至周五**的，把它记进桌面自己的名单（普通文件，桌面写得进去），
// 此后每轮按名单办事，不再依赖第 20 位。
//
// 反向：名单里的闹钟掩码变成 0 = 用户在时钟里取消了勾选 → 从名单里删掉。
//
// 认领必须卡在「刚保存过」的窗口里，否则会把用户自己设的「周一至周五」吃掉；
// 有多条说不清时，用最后修改时间挑最近的那一条，拿不到就干脆不认。
static NSInteger TBWorkdayAdoptByCommit(NSArray *alarms) {
    if (![alarms isKindOfClass:[NSArray class]] || !alarms.count) return 0;

    NSArray *before = TBWorkdayDesktopIDs();
    NSMutableArray *ids = [before mutableCopy];
    NSDictionary *snap = gTBWorkdaySnapPrev;
    NSInteger adopted = 0;

    BOOL fresh = (gTBWorkdayMarkAnnouncedAt > 0 &&
                  (CFAbsoluteTimeGetCurrent() - gTBWorkdayMarkAnnouncedAt) < 900.0);
    if (!fresh) return 0;      // 没刚保存过：一律不认领

    NSMutableArray *changedList = [NSMutableArray array];   // 刚变成 0x1F 的
    NSMutableArray *weekdayList = [NSMutableArray array];   // 所有 0x1F 的（含本来就是）

    for (id alarm in alarms) {
        NSString *aid = TBAlarmID(alarm);
        if (!aid.length) continue;
        uint64_t mask = TBAlarmRepeatSchedule(alarm) & TB_WORKDAY_MASK_ALL;
        BOOL listed = [ids containsObject:aid];

        if (listed && mask == 0) {
            [ids removeObject:aid];                              // 取消勾选
            continue;
        }
        if (listed || mask != TB_WORKDAY_MASK_WEEKDAYS) continue;

        [weekdayList addObject:alarm];
        NSNumber *old = snap[aid];
        if (snap && old && ([old unsignedLongLongValue] & TB_WORKDAY_MASK_ALL) == mask) {
            continue;                 // 上一轮就是这个值 → 不是刚改的
        }
        [changedList addObject:alarm];
    }

    NSArray *picked = changedList;
    if (picked.count == 0) picked = weekdayList;

    if (picked.count > 1) {
        id newest = TBWorkdayNewestAlarm(picked);
        if (newest) {
            picked = @[ newest ];
        } else {
            TBLogThrottled(@"workday", @"adopt-ambiguous", 600.0,
                           @"工作日闹钟：刚保存时有多条「每个工作日」，认不出是哪一条（本轮未处理）");
            picked = @[];
        }
    }

    for (id alarm in picked) {
        NSString *aid = TBAlarmID(alarm);
        if (!aid.length || [ids containsObject:aid]) continue;
        [ids addObject:aid];
        adopted++;
    }

    if (adopted > 0 || ids.count != before.count) {
        TBWorkdaySetDesktopIDs(ids);
    }
    return adopted;
}

void TBWorkdayApplyNow(BOOL force) {
    if (!TBIsSpringBoard()) return;
    if (gTBWorkdayApplying) return;         // Darwin 通知与定时器可能撞在一起
    gTBWorkdayApplying = YES;

    @try {
        BOOL on = TBWorkdayFeatureEnabled();

        NSCalendar *cal = TBWorkdayCalendar();
        NSDate *now = [NSDate date];
        NSString *todayKey = TBWorkdayDateKey(now);
        NSDictionary *days = TBHolidayDays();
        BOOL todayWorkday = TBWorkdayIsWorkday(now, days);

        id mgr = TBAlarmManagerInstance();
        BOOL available = NO;
        NSArray *alarms = mgr ? TBAlarmArray(mgr, &available) : nil;
        BOOL haveAlarms = (available && [alarms isKindOfClass:[NSArray class]]);

        // 诊断用的计数每轮重置，别把上一轮的结论带过来。
        gTBWorkdayAlarmCount   = haveAlarms ? (NSInteger)alarms.count : 0;
        gTBWorkdayFlagCount    = 0;
        gTBWorkdayAdopted      = 0;
        gTBWorkdayWrittenMask  = 0;

        // 掩码快照：先取上一轮的当基线，再把这一轮观察到的存下去。
        // 写盘只在真的变了的时候发生（稳态零写入）。
        gTBWorkdaySnapPrev = TBWorkdayMasksRead();
        if (haveAlarms && alarms.count) {
            NSMutableDictionary *now = [NSMutableDictionary dictionary];
            for (id alarm in alarms) {
                NSString *aid = TBAlarmID(alarm);
                if (!aid.length) continue;
                now[aid] = @(TBAlarmRepeatSchedule(alarm) & TB_WORKDAY_MASK_ALL);
            }
            TBWorkdayMasksSave(now);
        }

        // ---- 挑出目标闹钟 ----
        //
        // ★ 1.6.4 的主通道：读**闹钟自己**的标记位（repeatSchedule 第 20 位）。
        //   时钟勾选时就把这一位写进闹钟，跟着闹钟一起存进 mobiletimerd，
        //   桌面这边读到的就是同一份数据 —— 不再有「两个沙盒进程怎么传值」的问题。
        NSMutableArray *targets = [NSMutableArray array];     // 闹钟对象
        NSMutableArray *targetIDs = [NSMutableArray array];   // 对应的 ID（可能为空串）

        if (haveAlarms) {
            for (id alarm in alarms) {
                if (!TBWorkdayHasFlag(TBAlarmRepeatSchedule(alarm))) continue;
                gTBWorkdayFlagCount++;
                [targets addObject:alarm];
                [targetIDs addObject:(TBAlarmID(alarm) ?: @"")];
            }
            if (targets.count) gTBWorkdayPrefSource = 4;

            // 一个带标记位的都没有：要么用户真没勾，要么 iOS 保存时把第 20 位
            // 洗掉了。后者靠「刚保存过 + 掩码正好变成周一至周五」认回来。
            if (targets.count == 0) {
                gTBWorkdayAdopted = TBWorkdayAdoptByCommit(alarms);
            }
        }

        // ---- 名单通道：桌面自己维护的那份（普通文件，不经过 cfprefsd）----
        if (targets.count == 0 && haveAlarms) {
            NSArray<NSString *> *ids = TBWorkdayDesktopIDs();
            if (ids.count) {
                NSDictionary *byID = TBWorkdayAlarmMap(alarms);
                NSMutableArray *live = [NSMutableArray array];
                for (NSString *aid in ids) {
                    id alarm = byID[aid];
                    if (!alarm) {
                        // 找不到：还不一定是被删了，见 TBWorkdayShouldDropID 的注释
                        if (!TBWorkdayShouldDropID(aid)) [live addObject:aid];
                        continue;
                    }
                    if (gTBWorkdayMiss) [gTBWorkdayMiss removeObjectForKey:aid];
                    [targets addObject:alarm];
                    [targetIDs addObject:aid];
                    [live addObject:aid];
                }
                if (live.count != ids.count) TBWorkdaySetDesktopIDs(live);
            }
        }

        // 来源只能有一个说法，放在解析完之后定：4 = 闹钟自带标记位（最稳），
        // 5 = 桌面名单（按用户勾选时认下来的）。
        if (targets.count > 0) {
            gTBWorkdayPrefSource = (gTBWorkdayFlagCount > 0) ? 4 : 5;
        }

        // ---- 列表为空 / 读不到：可能只是 mobiletimerd 的缓存还没建好 ----
        //
        // 标记现在就在闹钟身上，所以「拿不到列表」等于「什么都判断不了」，
        // 必须真的去重试，不能当成「没有闹钟勾选」直接返回。
        // 另外桌面刚起来时 -alarms 可能先返回一个**空数组**（缓存还没填充），
        // 这时如果直接按「没有闹钟勾选」收工，就要再等 30 分钟才回来 ——
        // 所以空列表也有界重试三次（2 秒 / 8 秒 / 20 秒），之后按真实结果走。
        static int coldTries = 0;
        if (haveAlarms && alarms.count > 0) coldTries = 0;
        if ((!haveAlarms || (alarms.count == 0 && targets.count == 0)) && coldTries < 3) {
            coldTries++;
            if (mgr) TBAlarmKickLoad(mgr);
            int64_t delay = (coldTries == 1) ? 2 : ((coldTries == 2) ? 8 : 20);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, delay * NSEC_PER_SEC),
                           dispatch_get_main_queue(), ^{
                @try { TBWorkdayApplyNow(YES); } @catch (__unused NSException *e) {}
            });
        }
        if (!haveAlarms) {
            TBWorkdayRecordStatus(todayKey, todayWorkday, nil, NO, NO, 0, 0,
                                  @"还没读到闹钟列表（会自动重试）");
            TBWorkdayLogState([NSString stringWithFormat:
                               @"读不到闹钟列表（manager=%@ · 可读=%@）",
                               mgr ? @"有" : @"无", available ? @"是" : @"否"]);
            return;
        }

        // ---- 开关关掉：把掩码归一成周一至周五，并恢复我们静音过的 ----
        // 标记本身保留，这样用户再打开开关时立刻恢复自动，不用重选一遍。
        if (!on) {
            // 标记位只在「系统确实留得住它」时才带：留不住还硬写，会变成
            // 每一轮都判定「变了」→ 每 30 分钟白写一次闹钟。
            uint64_t flagBit = (gTBWorkdayFlagCount > 0) ? TB_WORKDAY_FLAG : 0;
            uint64_t want = TB_WORKDAY_MASK_WEEKDAYS | flagBit;
            NSMutableArray *muted = [TBWorkdayMutedIDs() mutableCopy];
            for (NSUInteger i = 0; i < targets.count; i++) {
                id alarm = targets[i];
                NSString *aid = targetIDs[i];
                BOOL isMuted = (aid.length && [muted containsObject:aid]);
                BOOL enabled = TBAlarmIsEnabled(alarm);
                if ((TBAlarmRepeatSchedule(alarm) & TB_WORKDAY_MASK_ALL) ==
                    (want & TB_WORKDAY_MASK_ALL) && enabled && !isMuted) continue;
                __block BOOL restoreOn = isMuted;
                if (TBAlarmApply(mgr, alarm, ^(id m) {
                        TBSetRepeatMaskOn(m, want);
                        if (restoreOn) TBSetEnabledOn(m, YES);
                    })) {
                    if (aid.length) [muted removeObject:aid];
                }
            }
            TBWorkdaySetMutedIDs(muted);
            TBWorkdayRecordStatus(todayKey, todayWorkday, nil, NO, NO, targets.count, 0,
                                  @"开关已关闭，闹钟按周一至周五");
            TBWorkdayLogState(@"开关未打开：不做自动调整");
            return;
        }

        if (targets.count == 0) {
            // 时钟刚报过保存，这一轮却还没有目标 → 很可能只是 mobiletimerd
            // 还没把新掩码吐回来（updateAlarm 是异步的）。
            // 3 秒后重试，最多 3 次：有界、不常驻、不轮询，错过就算了，
            // 30 分钟后的心跳还会再来一次。
            BOOL freshCommit = (gTBWorkdayMarkAnnouncedAt > 0 &&
                                (CFAbsoluteTimeGetCurrent() - gTBWorkdayMarkAnnouncedAt) < 120.0);
            if (freshCommit) {
                static CFAbsoluteTime retryFor = 0;
                static int retryCount = 0;
                if (retryFor != gTBWorkdayMarkAnnouncedAt) {
                    retryFor = gTBWorkdayMarkAnnouncedAt;
                    retryCount = 0;
                }
                if (retryCount < 3) {
                    retryCount++;
                    // 顺手催一下 manager 重新拉一次列表：桌面这份 -alarms 是
                    // 客户端缓存，时钟刚改完的那一条可能还没同步回来。
                    if (mgr) TBAlarmKickLoad(mgr);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                                   dispatch_get_main_queue(), ^{
                        @try { TBWorkdayApplyNow(YES); } @catch (__unused NSException *e) {}
                    });
                }
            }

            BOOL justAnnounced = (gTBWorkdayMarkAnnouncedAt > 0 &&
                                  (CFAbsoluteTimeGetCurrent() - gTBWorkdayMarkAnnouncedAt) < 600.0);
            NSString *note = justAnnounced
                ? @"时钟报过勾选，但闹钟上没有标记位（这次保存没带上）"
                : @"还没有闹钟选择「工作日（含调休）」";
            TBWorkdayRecordStatus(todayKey, todayWorkday, nil, NO, NO, 0, 0, note);
            TBWorkdayLogState(justAnnounced
                              ? @"时钟报过勾选，但闹钟上没有标记位（这次保存没带上）"
                              : @"没有闹钟勾选「工作日（含调休）」：无需调整");
            return;
        }

        uint64_t window = TBWorkdayMaskForNextSevenDays();
        BOOL allOff = (window == 0);          // 未来 7 天全休（最长假期）
        // 假期里窗口是 0，0 = 不重复 = 一次性闹钟，语义会被改坏，
        // 所以退回「周一至周五」只用于显示，实际靠临时静音。
        // 标记位只在系统留得住的时候才带（见上面 flagBit 的说明）。
        uint64_t flagBit = (gTBWorkdayFlagCount > 0) ? TB_WORKDAY_FLAG : 0;
        uint64_t mask = (allOff ? TB_WORKDAY_MASK_WEEKDAYS : window) | flagBit;
        gTBWorkdayWrittenMask = mask;

        NSMutableArray *muted = [TBWorkdayMutedIDs() mutableCopy];
        NSInteger matched = (NSInteger)targets.count, changed = 0;
        // 勾了「工作日」还不够：闹钟自己的开关是关的，它一样不会响。
        // 诊断里「明天会不会响」必须把这一点算进去，否则会给出错误的安心感。
        BOOL anyEnabled = NO;

        for (NSUInteger i = 0; i < targets.count; i++) {
            id alarm = targets[i];
            NSString *aid = targetIDs[i];
            if (!aid.length) aid = TBAlarmID(alarm);

            BOOL isMuted = (aid.length && [muted containsObject:aid]);
            BOOL enabled = TBAlarmIsEnabled(alarm);
            uint64_t current = TBAlarmRepeatSchedule(alarm);

            // 假期里：临时静音；假期外：把「我们静音过的」恢复回来，
            // 但用户自己关掉的（不在 muted 里）保持关闭。
            BOOL wantEnabled = allOff ? NO : (isMuted ? YES : enabled);
            BOOL needEnabled = (wantEnabled != enabled);
            // 只比低 7 位：留不住的标记位不该让它每轮都「变了」。
            BOOL needMask = ((current & TB_WORKDAY_MASK_ALL) != (mask & TB_WORKDAY_MASK_ALL));
            // 这一轮结束后它到底开没开（用户自己关掉的，我们不去动）
            if (needEnabled ? wantEnabled : enabled) anyEnabled = YES;
            if (!needEnabled && !needMask) continue;

            __block uint64_t maskCopy = mask;
            __block BOOL wantEnabledCopy = wantEnabled;
            __block BOOL needMaskCopy = needMask;
            __block BOOL needEnabledCopy = needEnabled;

            if (TBAlarmApply(mgr, alarm, ^(id m) {
                    if (needMaskCopy) TBSetRepeatMaskOn(m, maskCopy);
                    if (needEnabledCopy) TBSetEnabledOn(m, wantEnabledCopy);
                })) {
                changed++;
                if (!aid.length) continue;
                if (allOff) {
                    if (!isMuted) [muted addObject:aid];
                } else if (isMuted) {
                    [muted removeObject:aid];
                }
            }
        }

        TBWorkdaySetMutedIDs(muted);

        NSDate *next = [cal dateByAddingUnit:NSCalendarUnitDay value:1 toDate:now options:0];
        NSString *nextKey = TBWorkdayDateKey(next);
        BOOL nextWorkday = TBWorkdayIsWorkday(next, days);
        // 「明天到底会不会响」= 明天那个 weekday 的位是 1（假期里一律不响），
        // 并且这条闹钟自己的开关是打开的 —— 位对了但开关关着，一样不响。
        BOOL tomorrowWillRing = !allOff && anyEnabled &&
                                ((window & TBWorkdayWeekdayBit(next)) != 0);

        NSString *note;
        if (allOff) {
            note = @"假期中：未来 7 天都不响，已临时静音";
        } else if (!anyEnabled) {
            note = @"勾了「工作日（含调休）」，但闹钟开关是关的（不会响）";
        } else if (changed > 0) {
            note = [NSString stringWithFormat:@"已按节假日调整 %ld 个闹钟", (long)changed];
        } else {
            note = @"状态已是最新";
        }

        TBWorkdayRecordStatus(todayKey, todayWorkday, nextKey, nextWorkday,
                              tomorrowWillRing, matched, changed, note);

        TBWorkdayLogState(nil);   // 正常跑通：清掉上一次的提前返回结论
        TBLogThrottled(@"workday", @"apply", 120.0,
                       @"工作日闹钟：今天 %@(%@) · 明天 %@(%@) · 掩码 0x%llx · 匹配 %ld · 改动 %ld",
                       todayKey, todayWorkday ? @"班" : @"休",
                       nextKey, nextWorkday ? @"班" : @"休",
                       (unsigned long long)mask, (long)matched, (long)changed);
    } @catch (__unused NSException *e) {
        TBLogThrottled(@"workday", @"exception", 3600.0, @"工作日闹钟：执行时抛出异常（已忽略）");
    } @finally {
        gTBWorkdayApplying = NO;
    }
}

static void TBOnWorkdaySync(CFNotificationCenterRef center, void *observer, CFStringRef name,
                            const void *object, CFDictionaryRef userInfo) {
    // 时钟刚说过「我把某个闹钟勾成工作日了」。标记现在写在闹钟自己身上，
    // 所以「刚报了勾选、桌面却一个带标记的闹钟都找不到」只剩一种解释：
    // 那一次保存没把标记位带进 mobiletimerd（或者用户点完就点了取消）。
    // 记一笔，诊断里就能看出「勾了但不生效」不是桌面没跑，而是标记没落进去。
    @try {
        NSString *notification = (__bridge NSString *)name;
        if (notification.length &&
            [notification isEqualToString:TB_NOTIFY_WORKDAY_CHANGED]) {
            gTBWorkdayMarkAnnouncedAt = CFAbsoluteTimeGetCurrent();
        }
    } @catch (__unused NSException *e) {}

    // 统一回主线程：这是 notifyd 的回调线程，桌面里的闹钟接口与状态写入
    // 都按主线程跑，避免拿到半截列表或和定时器撞在一起。
    dispatch_async(dispatch_get_main_queue(), ^{
        @try { TBWorkdayApplyNow(YES); } @catch (__unused NSException *e) {}
    });
}

void TBWorkdayStart(void) {
    if (!TBIsSpringBoard()) return;

    static BOOL started = NO;
    if (started) return;
    started = YES;

    @try {
        // 设置页取到新数据 / 时钟里刚点了「工作日（含调休）」
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBOnWorkdaySync,
                                        (__bridge CFStringRef)TB_NOTIFY_WORKDAY_SYNC,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        // 时钟里刚点了「工作日（含调休）」
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        TBOnWorkdaySync,
                                        (__bridge CFStringRef)TB_NOTIFY_WORKDAY_CHANGED,
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
    } @catch (__unused NSException *e) {}

    TBLog(@"workday", @"工作日闹钟：25 秒后首次计算，之后每 30 分钟一次");

    // 首次稍等：桌面刚起来时与 mobiletimerd 的连接还没建好，
    // tbnetd 也可能才刚开始下载节假日数据。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(25.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try { TBWorkdayApplyNow(NO); } @catch (__unused NSException *e) {}
    });

    // 半小时一次。开销是「stat 一个文件 + 算 7 个日期」；
    // 只有掩码真的要变时才发 XPC，所以不构成负担。
    // 这个功能的最小粒度是「天」，不需要更密。
    // 必须挂主 run loop：构造器不一定在主线程上。
    @try {
        CFRunLoopTimerRef timer = CFRunLoopTimerCreateWithHandler(
            kCFAllocatorDefault,
            CFAbsoluteTimeGetCurrent() + 30.0 * 60.0,
            30.0 * 60.0,
            0, 0,
            ^(CFRunLoopTimerRef t) {
                @try { TBWorkdayApplyNow(NO); } @catch (__unused NSException *e) {}
            });
        if (timer) CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopDefaultMode);
    } @catch (__unused NSException *e) {}
}
