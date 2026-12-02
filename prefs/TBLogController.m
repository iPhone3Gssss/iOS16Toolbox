//
//  TBLogController.m
//
//  汇总四份诊断信息，拼成一段纯文本：
//    1. 主日志      —— 桌面 / 设置 / 后台服务写的（/var/mobile/Library/Preferences/...log）
//    2. Safari 日志 —— Safari 沙盒写不了主日志，先写自己 tmp，再由 tbnetd 转发到
//                      ...toolbox.safari.log。这一份是判断「Safari 到底有没有被注入」的关键。
//    3. hook 状态   —— 每个进程接管了多少项、具体接管了哪些方法（status.plist）
//    4. 后台服务状态 —— tbnetd 是否在跑（netd.plist）
//
//  1.2.1 针对「点复制直接闪退」做了三件事：
//    ① 复制不在按钮的点击回调里同步做，改到下一个主队列循环，并且整段 @try；
//    ② 复制的内容截断到 100 KB —— 一次性把几百 KB 字符串塞进粘贴板，
//       XPC 消息体过大时设置进程会被直接干掉，表现就是「闪退」；
//    ③ 每次打开/刷新都同时把报告写成一个 txt 文件，
//       复制/分享都不行时，用 Filza 也能把这个文件拿出来。
//

#import "TBLogController.h"
#import "Toolbox.h"

#import <sys/utsname.h>
#import <sys/stat.h>

#define TB_MAIN_LOG   @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.log"
#define TB_SAFARI_LOG @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.safari.log"
#define TB_STATUS_LOG @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.status.plist"
#define TB_NETD_LOG   @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.netd.plist"
#define TB_EXPORT     @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.diagnostics.txt"
#define TB_TRACE_LOG  @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.trace.log"

// 单份日志最多读这么多：日志是给人看的，读 10 MB 只会让设置卡住。
// 1.2.2 从 32 KB 降到 12 KB：报告的每一段都会被搬进 UITextView 和粘贴板，
// 总量越小，设置进程（内存上限很低）越不容易被系统杀掉。
static const NSUInteger kTBLogReadLimit = 12 * 1024;
// 复制到粘贴板的上限。1.2.1 是 100 KB —— 仍然会闪退，说明问题不在「多大」，
// 而在整条链路（拼报告 + 写文件 + 写粘贴板）都挤在一次点击里。现在拆干净：
// 复制只搬运一段已经准备好的小字符串。
static const NSUInteger kTBCopyLimit = 24 * 1024;

// 面包屑：每次点按钮先记一行「开始做 X」，做完再记「X 完成」。
// 万一还是闪退，下次打开这一页能直接看出是卡在哪一步 —— 而不是继续猜。
//
// 1.8.0：日志总开关关着时不再写。这里不能调主 dylib 的 TBLoggingEnabled()
//   （设置页这个 bundle 是独立编译的，不保证链到主 dylib 的符号），
//   所以自己读一次偏好。调用频率是「点一次按钮一次」，读 plist 的开销无所谓。
static BOOL TBTraceLoggingOn(void) {
    BOOL on = YES;      // 没设过 = 开，与 TBLoggingEnabled() 的缺省一致
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"];
        id value = [prefs isKindOfClass:[NSDictionary class]] ? prefs[@"EnableLogging"] : nil;
        if ([value isKindOfClass:[NSNumber class]]) on = [(NSNumber *)value boolValue];
    } @catch (__unused NSException *e) {}
    return on;
}

static void TBTrace(NSString *step) {
    if (step.length == 0) return;
    if (!TBTraceLoggingOn()) return;
    @try {
        static NSDateFormatter *formatter = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            formatter = [[NSDateFormatter alloc] init];
            formatter.dateFormat = @"HH:mm:ss.SSS";
        });
        NSString *line = [NSString stringWithFormat:@"%@ %@\n",
                          [formatter stringFromDate:[NSDate date]], step];
        NSData *data = [line dataUsingEncoding:NSUTF8StringEncoding];
        if (!data.length) return;

        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:TB_TRACE_LOG]) {
            [fm createFileAtPath:TB_TRACE_LOG contents:data
                      attributes:@{ NSFilePosixPermissions: @0644 }];
            return;
        }
        // 超过 64 KB 就重建：这份文件只给「上一步做到哪」用，不需要留历史。
        @try {
            NSDictionary *attr = [fm attributesOfItemAtPath:TB_TRACE_LOG error:nil];
            if ([attr fileSize] > 64 * 1024) [fm removeItemAtPath:TB_TRACE_LOG error:nil];
        } @catch (__unused NSException *e) {}
        if (![fm fileExistsAtPath:TB_TRACE_LOG]) {
            [fm createFileAtPath:TB_TRACE_LOG contents:data
                      attributes:@{ NSFilePosixPermissions: @0644 }];
            return;
        }
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:TB_TRACE_LOG];
        if (!handle) return;
        [handle seekToEndOfFile];
        [handle writeData:data];
        [handle closeFile];
    } @catch (__unused NSException *e) {}
}

@interface TBLogController ()
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, copy) NSString *cachedText;
@property (nonatomic, copy) NSString *exportPath;
@end

@implementation TBLogController

#pragma mark - 环境信息

static NSString *TBLogDeviceModel(void) {
    @try {
        struct utsname info;
        if (uname(&info) == 0) return [NSString stringWithUTF8String:info.machine];
    } @catch (__unused NSException *e) {}
    return @"unknown";
}

static NSString *TBLogChannelText(int channel) {
    switch (channel) {
        case 1:  return @"CFPreferences";
        case 2:  return @"任意用户域";
        case 3:  return @"直读 plist";
        case 4:  return @"跨沙盒通知通道 · 正常";
        case 5:  return @"沙盒兜底默认值（通道未就绪）";
        default: return @"读不到";
    }
}

static NSString *TBLogFileSummary(NSString *path) {
    @try {
        struct stat st;
        if (stat(path.UTF8String, &st) != 0) return @"不存在（这个进程可能没写过日志）";
        NSDate *date = [NSDate dateWithTimeIntervalSince1970:(NSTimeInterval)st.st_mtime];
        NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"MM-dd HH:mm:ss";
        return [NSString stringWithFormat:@"%.1f KB · 最后写入 %@",
                (double)st.st_size / 1024.0, [formatter stringFromDate:date]];
    } @catch (__unused NSException *e) {
        return @"读取失败";
    }
}

// ★ 1.2.6：把非法 UTF-8 字节换成 '?'，让后面的内容还能正常解码。
// 日志文件可能从「半个汉字」开始（轮转截断、或者刚好截在尾部 limit 上），
// 只要有一个这样的残缺字节，整份日志的 UTF-8 解码就会失败、退化成 Latin-1，
// 用户看到的就是满屏乱码。所以先修字节，再解码。
static NSData *TBSanitizeUTF8Data(NSData *data) {
    if (!data.length) return data;
    const uint8_t *p = (const uint8_t *)data.bytes;
    NSUInteger n = data.length;
    NSMutableData *out = [NSMutableData dataWithCapacity:n];
    NSUInteger i = 0;
    while (i < n) {
        uint8_t b = p[i];
        NSUInteger len = 0;
        if (b < 0x80) len = 1;
        else if ((b & 0xE0) == 0xC0) len = 2;
        else if ((b & 0xF0) == 0xE0) len = 3;
        else if ((b & 0xF8) == 0xF0) len = 4;

        BOOL ok = (len > 0 && i + len <= n);
        if (ok && len > 1) {
            for (NSUInteger k = 1; k < len; k++) {
                if ((p[i + k] & 0xC0) != 0x80) { ok = NO; break; }
            }
        }
        if (ok) {
            [out appendBytes:p + i length:len];
            i += len;
        } else {
            [out appendBytes:"?" length:1];   // 残缺字节 → '?'
            i += 1;
        }
    }
    return out;
}

// 只取尾部：日志超过上限时，前面的内容对定位问题没有价值。
static NSString *TBLogReadTail(NSString *path, NSUInteger limit) {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) return nil;

        BOOL cutHead = NO;
        if (data.length > limit) {
            data = [data subdataWithRange:NSMakeRange(data.length - limit, limit)];
            cutHead = YES;
        }

        NSString *text = [[NSString alloc] initWithData:TBSanitizeUTF8Data(data)
                                               encoding:NSUTF8StringEncoding];
        if (!text) {
            text = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
        }
        if (!text) return nil;

        // 截头时第一行必然是断的，从第一个换行之后开始，报告里不会出现半行乱码。
        if (cutHead) {
            NSRange nl = [text rangeOfString:@"\n"];
            if (nl.location != NSNotFound && nl.location + 1 < text.length) {
                text = [text substringFromIndex:nl.location + 1];
            }
        }
        return text;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (NSString *)tb_buildReport {
    NSMutableString *out = [NSMutableString string];

    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";

    [out appendString:@"=== iOS16 Toolbox 诊断日志 ===\n"];
    [out appendFormat:@"生成时间：%@\n", [formatter stringFromDate:[NSDate date]]];
    [out appendFormat:@"插件版本：%@\n", TB_VERSION_STRING];
    [out appendFormat:@"设备：%@ · iOS %@\n", TBLogDeviceModel(), [[UIDevice currentDevice] systemVersion]];
    [out appendFormat:@"导出文件：%@\n", TB_EXPORT];

    // 1.8.0：日志总开关关着时，下面这些内容都是**关闭之前**留下的旧记录。
    // 不说明的话，用户会以为「关了还在记」，或者拿旧内容当现在的状态。
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"];
        id logging = [prefs isKindOfClass:[NSDictionary class]] ? prefs[@"EnableLogging"] : nil;
        BOOL loggingOn = [logging isKindOfClass:[NSNumber class]] ? [logging boolValue] : YES;
        if (!loggingOn) {
            [out appendString:@"日志开关：关 —— 插件已经不再写新日志。\n"
                            @"  下面全是关闭之前的旧内容；想继续排查到设置里打开「启用日志」。\n"];
        }
    } @catch (__unused NSException *e) {}

    [out appendString:@"\n"];

    [out appendString:@"--- 日志文件 ---\n"];
    [out appendFormat:@"主日志：%@\n  %@\n", TB_MAIN_LOG, TBLogFileSummary(TB_MAIN_LOG)];
    [out appendFormat:@"Safari 日志：%@\n  %@\n", TB_SAFARI_LOG, TBLogFileSummary(TB_SAFARI_LOG)];
    [out appendString:@"（Safari 日志缺失 ≠ 没注入。Safari 是沙盒进程，只能写自己容器的 tmp，\n"
                      @"  再由 tbnetd 转发；转发服务看不到容器时这里就永远是空的。\n"
                      @"  判断有没有注入看下面「Safari 注入」一节。）\n\n"];

    [out appendString:@"--- hook 状态 ---\n"];
    @try {
        NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:TB_STATUS_LOG];
        if ([status isKindOfClass:[NSDictionary class]] && status.count) {
            [out appendFormat:@"%@\n", status];
        } else {
            [out appendString:@"还没有状态记录（插件可能刚装好，重启一次桌面或打开一次 Safari）\n"];
        }
    } @catch (__unused NSException *e) {
        [out appendString:@"状态读取失败\n"];
    }
    [out appendString:@"\n"];

    [out appendString:@"--- 后台服务 ---\n"];
    @try {
        NSDictionary *netd = [NSDictionary dictionaryWithContentsOfFile:TB_NETD_LOG];
        if ([netd isKindOfClass:[NSDictionary class]] && netd.count) {
            [out appendFormat:@"%@\n", netd];
        } else {
            [out appendString:@"没有运行记录\n"];
        }
    } @catch (__unused NSException *e) {
        [out appendString:@"读取失败\n"];
    }
    [out appendString:@"\n"];

    // -----------------------------------------------------------------
    // 悬浮 Dock（1.9.15）
    //
    // 这一节的理由和下面温控那一节一样：这个功能点一下看不出效果，
    // 而它的日志又完全受「启用日志」总开关控制。1.9.14 回传的日志里
    // dock 一行都没有，却看不出是「开关没开」「修法没跑」还是「导太早」——
    // 所以把三个开关的实际值和 SpringBoard 接管数直接摆在这里。
    // -----------------------------------------------------------------
    [out appendString:@"--- 悬浮 Dock ---\n"];
    @try {
        NSString *prefPath = @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist";
        NSDictionary *dockPrefs = [NSDictionary dictionaryWithContentsOfFile:prefPath];
        BOOL hasFile = [dockPrefs isKindOfClass:[NSDictionary class]];
        BOOL drawOn = hasFile ? [dockPrefs[@"FloatingDock"] boolValue] : NO;
        BOOL sysOn  = hasFile ? [dockPrefs[@"SystemFloatingDock"] boolValue] : NO;
        BOOL fixOn  = hasFile ? [dockPrefs[@"FixDockDeferShow"] boolValue] : NO;
        id logRaw = hasFile ? dockPrefs[@"EnableLogging"] : nil;
        BOOL logOn = [logRaw isKindOfClass:[NSNumber class]] ? [logRaw boolValue] : YES;

        if (hasFile) {
            [out appendFormat:@"配置文件：%@\n", prefPath];
        } else {
            [out appendString:@"配置文件：不存在 —— 所有开关都按代码默认（全关）。\n"
                            @"  到设置里重新打开需要的项即可，这不是故障。\n"];
        }
        [out appendFormat:@"自绘=%d · 系统版=%d · 侧边修法=%d\n",
         drawOn ? 1 : 0, sysOn ? 1 : 0, fixOn ? 1 : 0];
        [out appendFormat:@"日志总开关：%@\n", logOn
         ? @"开"
         : @"关 —— 主日志以及所有工作日志都会是空的，这是开关的效果，不是故障"];

        NSDictionary *dockStatus = [NSDictionary dictionaryWithContentsOfFile:TB_STATUS_LOG];
        NSDictionary *sb = [dockStatus isKindOfClass:[NSDictionary class]] ? dockStatus[@"SpringBoard"] : nil;
        if ([sb isKindOfClass:[NSDictionary class]]) {
            [out appendFormat:@"SpringBoard 接管：%ld / %ld 项\n",
             (long)[sb[@"attached"] integerValue], (long)[sb[@"total"] integerValue]];
        } else {
            [out appendString:@"SpringBoard 接管：还没有记录（重启桌面后再看）\n"];
        }

        if (!sysOn) {
            [out appendString:@"→ 系统版关着：侧边修法不会运行（它只借用系统版的闸门），\n"
                            @"  现在生效的是自绘 Dock 或系统原生 Dock。\n"];
        } else if (!fixOn) {
            [out appendString:@"→ 系统版开着、侧边修法关着：回桌面仍会出现「左侧竖排闪一下」。\n"
                            @"  要验证修法，请把侧边修法也打开，然后注销一次。\n"];
        } else {
            [out appendString:@"→ 两项都开着。注销一次后，横屏 App 回桌面复现，\n"
                            @"  再看下面「主日志」里有没有「侧边修法」开头的行：\n"
                            @"  有「上滑判定到达」= 闸门接上了；有「命中 …{115,844}」= 真的藏了。\n"];
        }
    } @catch (__unused NSException *e) {
        [out appendString:@"读取失败\n"];
    }
    [out appendString:@"\n"];

    // -----------------------------------------------------------------
    // 温控（1.7.0）
    //
    // 这一节存在的唯一理由是：这个功能平时看不出来（冬天不热，永远不会
    // 触发降频），用户没法用体感验证。所以必须有一个数字能自证「接管了」。
    // 数字来自温控服务里的 dylib：它装了几项 hook 就报几（走 Darwin 通知）。
    // -----------------------------------------------------------------
    [out appendString:@"--- 温控（发热降频 / 降亮度） ---\n"];
    @try {
        NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:
                               @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.plist"];
        BOOL on = [prefs isKindOfClass:[NSDictionary class]] ? [prefs[@"AntiThermalDim"] boolValue] : NO;
        [out appendFormat:@"开关：%@\n", on ? @"开" : @"关"];

        NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:TB_STATUS_LOG];
        NSDictionary *daemon = [status isKindOfClass:[NSDictionary class]] ? status[@"ThermalDaemon"] : nil;
        BOOL hasRecord = [daemon isKindOfClass:[NSDictionary class]];
        NSInteger mask = hasRecord ? [daemon[@"mask"] integerValue] : 0;
        NSInteger count = hasRecord ? [daemon[@"count"] integerValue] : 0;
        NSDictionary *netd = [NSDictionary dictionaryWithContentsOfFile:TB_NETD_LOG];
        NSDictionary *netdDict = [netd isKindOfClass:[NSDictionary class]] ? netd : nil;

        // 开关关着的时候不显示接管记录：那条记录是「上次开着时」的，
        // 摆在这里只会让人以为功能还在生效。开关关着 = 系统原样，一句话说完。
        if (!on) {
            [out appendString:@"温控服务（thermalmonitord）：未接管（开关关着）\n"
                            @"→ 系统温控完全原样，这是默认状态，不影响任何功能。\n"];
        } else {
            if (hasRecord) {
                NSDate *at = [NSDate dateWithTimeIntervalSince1970:[daemon[@"time"] doubleValue]];
                [out appendFormat:@"温控服务（thermalmonitord）：已接管 %ld 项 · %@\n",
                 (long)count, [formatter stringFromDate:at]];
                NSArray *items = [daemon[@"items"] isKindOfClass:[NSArray class]] ? daemon[@"items"] : nil;
                if (items.count) {
                    [out appendFormat:@"  接管内容：%@\n", [items componentsJoinedByString:@"、"]];
                }
                if ((mask & 0x03) != 0x03) {
                    // 位 0 = 背光表、位 1 = 模拟正常温度。这两条没有，功能就不完整。
                    [out appendString:@"  → 背光表或「模拟正常温度」没有接上，这个系统版本可能改了实现。\n"];
                }
            } else {
                [out appendString:@"温控服务（thermalmonitord）：还没有接管记录\n"];
            }

            NSNumber *kick = [netdDict[@"thermalKick"] isKindOfClass:[NSNumber class]] ? netdDict[@"thermalKick"] : nil;
            NSNumber *kickAt = [netdDict[@"thermalAt"] isKindOfClass:[NSNumber class]] ? netdDict[@"thermalAt"] : nil;
            if (kick && [kick integerValue] > 0) {
                [out appendString:@"后台服务重启温控服务："];
                [out appendFormat:@"%ld 次", (long)[kick integerValue]];
                if (kickAt && [kickAt doubleValue] > 0) {
                    // 1.7.0 写进来的是 CFAbsoluteTime（2001 纪元），换算成 Unix 会变成
                    // 1995 年。1.7.1 已改成写 Unix 时间；升级后旧状态文件里可能还残留
                    // 一个十几亿以下的怪值，直接当「时间未知」处理，不要把 1995 贴出来。
                    double stamp = [kickAt doubleValue];
                    if (stamp < 1500000000.0) {
                        [out appendString:@" · 最近一次时间未知"];
                    } else {
                        [out appendFormat:@" · 最近 %@", [formatter stringFromDate:
                                [NSDate dateWithTimeIntervalSince1970:stamp]]];
                    }
                }
                [out appendString:@"\n"];
            }

            if (count > 0) {
                // ★ 1.7.1：原来这里写「温度读数与温控服务本身都还在」——不准确。
                //   真实情况是：服务进程确实还在跑，但温度事件被挡在服务内部
                //   （handleTemperatureEvent 变空）、设备被置成 nominal，
                //   所以系统拿到的温度状态会一直是「正常」。必须如实写，
                //   否则用户会以为还能靠别处看到真实温度。
                [out appendString:@"→ 已经接管：发热时不会压屏幕亮度，也不会触发 CPU 过热降频。\n"
                                @"  温控服务进程本身仍在运行（不会缺服务），但它内部不再按真实温度\n"
                                @"  做决策，系统拿到的温度状态会一直是「正常」——也就是说这个功能\n"
                                @"  开着时，系统不会再因为热而降频、也不会提前提醒你过热。\n"
                                @"  极端高温下只剩芯片自己的硬件级保护，所以别长时间满负荷捂着用。\n"];
            } else if (hasRecord) {
                [out appendString:@"→ 温控服务报告 0 项：这个系统版本上类名/方法名对不上，"
                                @"功能没生效（但也不会影响任何现有功能）。\n"];
            } else {
                [out appendString:@"→ 开关是开的，但温控服务还没报过接管项。通常是它还没被重启：\n"
                                @"  到设置里把开关关一下、再打开（后台服务会重启温控服务，约 10 秒）；\n"
                                @"  若仍无记录，重启一次用户空间或设备即可。\n"];
            }
        }
    } @catch (__unused NSException *e) {
        [out appendString:@"读取失败\n"];
    }
    [out appendString:@"\n"];

    // Safari 注入情况：Safari 是沙盒进程写不了盘，它把「装了几项 hook」
    // 用 Darwin 通知报给桌面，由桌面记进状态文件。
    [out appendString:@"--- Safari 注入 ---\n"];
    @try {
        NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:TB_STATUS_LOG];
        if (![status isKindOfClass:[NSDictionary class]]) status = nil;
        NSDictionary *alive = status[@"SafariAlive"];
        if ([alive isKindOfClass:[NSDictionary class]]) {
            // ★ 1.7.1：原来这里读的是 time（**第一次**有回应的时间），
            //   于是「昨天 19:56 首次回应、今天 20:46 刚报过 34 项」会显示成
            //   「有过记录：昨天 19:56 · 接管 34 项」，看着像一天没更新。
            //   真正该看的是 updated（最后一次上报），没有它才退回 time。
            NSNumber *lastRaw = [alive[@"updated"] isKindOfClass:[NSNumber class]] ? alive[@"updated"] : nil;
            NSNumber *firstRaw = [alive[@"time"] isKindOfClass:[NSNumber class]] ? alive[@"time"] : nil;
            NSNumber *shown = lastRaw ?: firstRaw;
            NSInteger hooks = [alive[@"hooks"] integerValue];
            if (shown) {
                NSDate *when = [NSDate dateWithTimeIntervalSince1970:[shown doubleValue]];
                [out appendFormat:@"最后一次上报：%@ · 接管 %ld 项\n",
                 [formatter stringFromDate:when], (long)hooks];
                // 首次时间只在它和最后更新不是同一分钟时补一句，避免噪音。
                if (firstRaw && lastRaw &&
                    [lastRaw doubleValue] - [firstRaw doubleValue] > 60) {
                    NSDate *first = [NSDate dateWithTimeIntervalSince1970:[firstRaw doubleValue]];
                    [out appendFormat:@"  首次有回应：%@（Safari 每次重新打开都会再报一次，数字会变大）\n",
                     [formatter stringFromDate:first]];
                }
                if ([[NSDate date] timeIntervalSinceDate:when] > 1800) {
                    [out appendString:@"→ 超过 30 分钟没上报了。这不等于没注入：Safari 只在启动时报一次，\n"
                                    @"  一直没用过 Safari 就一直是旧时间。打开一次 Safari 再刷新。\n"];
                }
            } else {
                [out appendFormat:@"有过记录（没有时间戳）· 接管 %ld 项\n", (long)hooks];
            }
            if (hooks == 0) {
                [out appendString:@"→ 插件在 Safari 里活着，但一个补全类都没匹配上（类名不对）。\n"];
            }
        } else {
            [out appendString:@"还没有收到过 Safari 的注入记录。\n"
                            @"→ 打开一次 Safari，随便进一个网页，再刷新这一页。\n"];
        }

        // 1.2.3：Safari 读到的开关（这一段是 v1.2.3 之前一直为空白的真正原因）
        NSDictionary *prefState = status[@"SafariPref"];
        if ([prefState isKindOfClass:[NSDictionary class]]) {
            int channel = [prefState[@"channel"] intValue];
            BOOL on = [prefState[@"on"] boolValue];
            // 1.2.4：带上时间。没有时间的「通道 0 · 关」到底是刚刚读到的，
            // 还是上一版留下的旧记录，看这一行就分得清（1.2.3 就是栽在这上面）。
            NSNumber *rawTime = prefState[@"time"];
            if ([rawTime isKindOfClass:[NSNumber class]]) {
                NSDate *at = [NSDate dateWithTimeIntervalSince1970:[rawTime doubleValue]];
                [out appendFormat:@"Safari 读到的开关：%@ · 通道 %d（%@）· 读到于 %@\n",
                 on ? @"开" : @"关", channel, TBLogChannelText(channel),
                 [formatter stringFromDate:at]];
                // ★ 1.7.1：原来 5 分钟就报「可能不是本次运行的结果」，太敏感 ——
                //   Safari 只在启动、或开关变化时才报一次；只要 Safari 没重新启动过，
                //   这条时间就会一直停在上次，而功能其实完全正常（通道 4 + 开关开）。
                //   改成 30 分钟，并把话说明白：这是 Safari 的上报时间，不是心跳。
                if ([[NSDate date] timeIntervalSinceDate:at] > 1800) {
                    [out appendString:@"→ 这是 Safari 上次上报开关的时间，不是心跳：Safari 没重新启动过\n"
                                    @"  就会一直停在这里。通道是 4、开关是「开」就说明正常，不用管。\n"];
                }
            } else {
                [out appendFormat:@"Safari 读到的开关：%@ · 通道 %d（%@）· 无时间戳（旧版本记录）\n",
                 on ? @"开" : @"关", channel, TBLogChannelText(channel)];
            }

            if (channel == 0) {
                [out appendString:@"→ 通道 0 = 三条读偏好路径全被沙盒挡住，1.2.3 起应变成 4。\n"
                                @"  若仍是 0：tbnetd 没在跑（看「后台服务」），或状态通道被拦。\n"
                                @"  注意：1.2.3 有一处漏注册，通道 4/5 的记录送不到这里 ——\n"
                                @"  这一条如果是 1.2.3 留下的旧记录，装 1.2.4 后才会更新。\n"];
            } else if (channel == 5) {
                [out appendString:@"→ 通道 5 = 通知通道还没就绪，Safari 暂时按「开」兜底，\n"
                                @"  所以此刻拦截是生效的；但如果你把开关关掉，它要等状态通道\n"
                                @"  恢复才会跟着关。若一直是 5：确认 tbnetd 在运行（看「后台服务」）。\n"];
            } else if (on == NO) {
                [out appendString:@"→ 开关在 Safari 里是关的 —— 这一项本来就不该拦，属于正常。\n"
                                @"  想要拦截：到「Safari」分组把「禁用网址自动补全」打开。\n"];
            }
        } else {
            [out appendString:@"Safari 读到的开关：还没有记录\n"
                            @"→ 切到 Safari 用一下，再刷新这一页。\n"];
        }

        // 分层接管数（①~③-b）不再单独列出：那几个数字是「某一时刻的快照」，
        // 而它对用户的唯一意义是「钩子有没有装上」—— 下面「已拦截」的次数
        // 才是真凭据（拦到过就说明钩子一定装上了）。数字仍写在状态文件里。
        NSDictionary *blocked = [status[@"SafariBlocked"] isKindOfClass:[NSDictionary class]]
                                ? status[@"SafariBlocked"] : nil;
        NSInteger blockedCount = blocked ? [blocked[@"count"] integerValue] : 0;

        // 真的拦住过几次：这才是「功能有没有生效」的硬指标
        if (blocked) {
            [out appendFormat:@"已拦截网址补全：%ld 次", (long)blockedCount];
            NSDate *at = [NSDate dateWithTimeIntervalSince1970:[blocked[@"time"] doubleValue]];
            if (at) [out appendFormat:@"（最近 %@）", [formatter stringFromDate:at]];
            [out appendString:@"\n→ 在地址栏打字后这个数字应该变大；一直是 0 = 没有被系统调用过。\n"];
        } else {
            [out appendString:@"已拦截网址补全：0 次（还没记录）。在 Safari 地址栏输入几个字母再刷新这里。\n"];
        }
    } @catch (__unused NSException *e) {
        [out appendString:@"读取失败\n"];
    }
    [out appendString:@"\n"];

    // ---- 工作日（含调休）闹钟 ----
    //
    // 这一节只读桌面写下的结论文件，不自己算。目的很单一：一次就能看出
    // 「桌面到底跑到哪一步了」—— 开关没开、没有闹钟勾选、读不到闹钟列表、
    // 还是正常算完了。以前这些全都没有落点，只能靠猜。
    [out appendString:@"\n--- 工作日（含调休）闹钟 ---\n"];
    @try {
        NSDictionary *wd = [NSDictionary dictionaryWithContentsOfFile:
                            @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.workday.plist"];
        if ([wd isKindOfClass:[NSDictionary class]] && wd.count) {
            NSString *today = [wd[@"today"] isKindOfClass:[NSString class]] ? wd[@"today"] : @"-";
            NSString *target = [wd[@"target"] isKindOfClass:[NSString class]] ? wd[@"target"] : @"-";
            NSString *note = [wd[@"note"] isKindOfClass:[NSString class]] ? wd[@"note"] : nil;

            [out appendFormat:@"今天 %@：%@ · 明天 %@：%@\n",
             today, [wd[@"todayWorkday"] boolValue] ? @"上班" : @"休息",
             target, [wd[@"targetWorkday"] boolValue] ? @"上班" : @"休息"];
            [out appendFormat:@"明天闹钟%@ · 用这个选项的闹钟 %ld 个 · 上次改动 %ld 个\n",
             [wd[@"alarmOn"] boolValue] ? @"会响" : @"不响",
             (long)[wd[@"matched"] integerValue], (long)[wd[@"changed"] integerValue]];

            // 这一轮桌面到底看到了什么：有没有读到闹钟、标记位有没有留住。
            // 只在这几个数字不为 0 时输出，保持这一节简短。
            NSInteger alarmCount = [wd[@"alarmCount"] integerValue];
            NSInteger flagCount  = [wd[@"flagCount"] integerValue];
            if (alarmCount > 0) {
                NSNumber *maskNum = [wd[@"mask"] isKindOfClass:[NSNumber class]] ? wd[@"mask"] : nil;
                [out appendFormat:@"本机闹钟 %ld 个 · 带标记位 %ld 个",
                 (long)alarmCount, (long)flagCount];
                if (maskNum) [out appendFormat:@" · 写入掩码 0x%llx", [maskNum unsignedLongLongValue]];
                [out appendString:@"\n"];
                if (flagCount == 0) {
                    [out appendString:@"→ 标记位没留在闹钟上（iOS 保存时把第 20 位洗掉了）。\n"
                                    @"  这种情况靠「刚在时钟里保存过 + 掩码正好是周一至周五」认领，\n"
                                    @"  功能照样有效，不需要处理。\n"];
                }
            }

            NSInteger source = [wd[@"prefSource"] integerValue];
            if (source > 0) {
                NSString *sourceText = (source == 4) ? @"闹钟自身的标记位（正常）"
                                     : (source == 5) ? @"桌面名单（用户勾选时认下的，正常）"
                                     : (source == 1) ? @"cfprefsd（旧式 ID 列表）"
                                     : (source == 2) ? @"直读 plist 文件（旧式 ID 列表）"
                                     : @"两条旧路径都读不到";
                [out appendFormat:@"「哪些闹钟选了工作日」的来源：%@\n", sourceText];
            }

            if (note.length) [out appendFormat:@"桌面结论：%@\n", note];

            NSNumber *stamp = [wd[@"time"] isKindOfClass:[NSNumber class]] ? wd[@"time"] : nil;
            if (stamp) {
                NSDate *at = [NSDate dateWithTimeIntervalSince1970:stamp.doubleValue];
                [out appendFormat:@"上次状态变化：%@", [formatter stringFromDate:at]];
                if ([[NSDate date] timeIntervalSinceDate:at] > 3600) {
                    [out appendString:@"（超过 1 小时）\n"
                                    @"→ 结论没变时不会重复写盘，所以时间停在第一次算出这个结论的时候，属正常。\n"];
                } else {
                    [out appendString:@"\n"];
                }
            }
            if ([wd[@"matched"] integerValue] > 0 && ![wd[@"alarmOn"] boolValue] &&
                [wd[@"targetWorkday"] boolValue]) {
                // 明天是工作日、也确实勾了「工作日（含调休）」，却不会响 ——
                // 只剩一种解释：那条闹钟自己的开关被关掉了（插件不会替你打开）。
                [out appendString:@"→ 闹钟本身的开关是关着的（插件不会替你打开你手动关掉的闹钟）。\n"
                                @"  到时钟里把它右边的开关打开即可。\n"];
            }
            if ([wd[@"matched"] integerValue] == 0) {
                if (note.length && [note rangeOfString:@"闹钟列表"].location != NSNotFound) {
                    [out appendString:@"→ 桌面还没读到系统闹钟列表（与 mobiletimerd 的连接没建好），"
                                    @"它会自动重试；过一分钟再刷新这里。\n"];
                } else if (note.length && [note rangeOfString:@"标记位"].location != NSNotFound) {
                    [out appendString:@"→ 时钟里勾过了，但闹钟上没有标记位 —— 那次保存可能没成功。\n"
                                    @"  回时钟重新勾一次「工作日（含调休）」并点「存储」。\n"];
                } else {
                    [out appendString:@"→ 0 个 = 桌面没有找到任何勾选了「工作日（含调休）」的闹钟，"
                                    @"此时它不会改任何闹钟（也不会报错）。\n"
                                    @"  先去时钟里勾一次「工作日（含调休）」并点「存储」，再回来看这里。\n"];
                }
            }
        } else {
            [out appendString:@"桌面还没写下过计算结果。\n"
                            @"→ 装好插件后桌面启动约 25 秒会算一次；超过 1 分钟仍空白，"
                            @"说明这一步没跑起来（看主日志有没有「工作日闹钟：…」）。\n"];
        }
    } @catch (__unused NSException *e) {
        [out appendString:@"读取失败\n"];
    }
    [out appendString:@"\n"];

    NSString *mainLog = TBLogReadTail(TB_MAIN_LOG, kTBLogReadLimit);
    [out appendString:@"--- 主日志 ---\n"];
    [out appendString:mainLog.length ? mainLog : @"（空）\n"];
    [out appendString:@"\n"];

    NSString *safariLog = TBLogReadTail(TB_SAFARI_LOG, kTBLogReadLimit);
    [out appendString:@"--- Safari 日志 ---\n"];
    [out appendString:safariLog.length ? safariLog : @"（空）\n"];

    // 操作记录：这一页自己做过什么。如果点某个按钮还是会闪退，
    // 下一次进来就能看到它停在「开始写粘贴板」这种半截状态。
    NSString *trace = TBLogReadTail(TB_TRACE_LOG, 2048);
    [out appendString:@"\n--- 操作记录（最近几步）---\n"];
    [out appendString:trace.length ? trace : @"（暂无）\n"];

    return out;
}

#pragma mark - 界面

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"诊断日志";

    @try {
        self.view.backgroundColor = [UIColor systemBackgroundColor];
    } @catch (__unused NSException *e) {}

    // 文本区
    UITextView *textView = [[UITextView alloc] init];
    textView.translatesAutoresizingMaskIntoConstraints = NO;
    textView.editable = NO;
    textView.selectable = YES;
    textView.alwaysBounceVertical = YES;
    textView.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    textView.textContainerInset = UIEdgeInsetsMake(10, 10, 10, 10);
    textView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    textView.layer.cornerRadius = 10;
    textView.layer.masksToBounds = YES;
    [self.view addSubview:textView];
    self.textView = textView;

    // 底部工具条：复制 / 分享 / 刷新 / 清空
    UIStackView *bar = [[UIStackView alloc] init];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.axis = UILayoutConstraintAxisHorizontal;
    bar.distribution = UIStackViewDistributionFillEqually;
    bar.spacing = 8;

    NSArray *titles = @[ @"复制", @"分享", @"刷新", @"清空" ];
    // ★ 1.2.3：这里的 selector 必须带冒号。
    //   1.2.2 写的是 @"tb_copy"，而方法名是 tb_copy: —— addTarget 不做校验，
    //   点下去才 sendAction，于是「unrecognized selector sent to instance」
    //   直接把设置进程干掉。这正是「点复制日志还是闪退」的真正原因：
    //   面包屑里连一行「点击「复制」」都没有，因为崩在 UIKit 派发阶段，
    //   我们的代码一行都没跑到。
    NSArray *selectors = @[ NSStringFromSelector(@selector(tb_copy:)),
                            NSStringFromSelector(@selector(tb_share:)),
                            NSStringFromSelector(@selector(tb_refresh:)),
                            NSStringFromSelector(@selector(tb_clear:)) ];
    for (NSUInteger i = 0; i < titles.count && i < selectors.count; i++) {
        UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
        [button setTitle:titles[i] forState:UIControlStateNormal];
        button.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        button.backgroundColor = [UIColor tertiarySystemBackgroundColor];
        button.layer.cornerRadius = 9;
        button.layer.masksToBounds = YES;
        SEL action = NSSelectorFromString(selectors[i]);
        if (action && [self respondsToSelector:action]) {
            [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
        }
        [bar addArrangedSubview:button];
    }
    [self.view addSubview:bar];

    // 约束
    UILayoutGuide *guide = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [textView.topAnchor constraintEqualToAnchor:guide.topAnchor constant:8],
        [textView.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:12],
        [textView.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-12],
        [textView.bottomAnchor constraintEqualToAnchor:bar.topAnchor constant:-8],

        [bar.leadingAnchor constraintEqualToAnchor:guide.leadingAnchor constant:12],
        [bar.trailingAnchor constraintEqualToAnchor:guide.trailingAnchor constant:-12],
        [bar.bottomAnchor constraintEqualToAnchor:guide.bottomAnchor constant:-8],
        [bar.heightAnchor constraintEqualToConstant:42],
    ]];

    [self tb_refresh:nil];
}

- (void)tb_reloadText {
    TBTrace(@"刷新：开始生成报告");
    NSString *text = [self tb_buildReport];
    self.cachedText = text;
    TBTrace([NSString stringWithFormat:@"刷新：报告 %lu 字符，开始填文本框", (unsigned long)text.length]);
    @try {
        self.textView.text = text;
        self.textView.contentOffset = CGPointMake(0, 0);
    } @catch (__unused NSException *e) {}
    TBTrace(@"刷新：填完文本框，开始导出 txt");
    [self tb_exportFile];
    TBTrace(@"刷新：完成");
}

// 把报告落成一个 txt。写在偏好目录里：Filza / 文件 App 都能直接打开，
// 即使复制、分享两条路都失败，用户也拿得到内容。
- (NSString *)tb_exportFile {
    NSString *text = self.cachedText;
    if (!text.length) return nil;

    NSData *data = [text dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return nil;

    NSArray *candidates = @[ TB_EXPORT,
                             [NSTemporaryDirectory() stringByAppendingPathComponent:@"iOS16Toolbox-diagnostics.txt"] ];
    for (NSString *path in candidates) {
        @try {
            if ([data writeToFile:path atomically:YES]) {
                chmod(path.UTF8String, 0644);
                self.exportPath = path;
                return path;
            }
        } @catch (__unused NSException *e) {}
    }
    return nil;
}

- (void)tb_flash:(NSString *)message {
    @try {
        self.navigationItem.prompt = message;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            self.navigationItem.prompt = nil;
        });
    } @catch (__unused NSException *e) {}
}

- (void)tb_alert:(NSString *)message {
    @try {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"提示"
                                                                      message:message
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    } @catch (__unused NSException *e) {}
}

- (void)tb_refresh:(id)sender {
    [self tb_reloadText];
}

- (void)tb_copy:(id)sender {
    TBTrace(@"点击「复制」");

    if (!self.cachedText.length) [self tb_reloadText];
    NSString *text = self.cachedText ?: @"";
    if (!text.length) {
        [self tb_alert:@"日志还是空的，先点一次「刷新」。"];
        return;
    }

    // 只复制尾部：诊断最关心的「最后发生了什么」在末尾。
    if (text.length > kTBCopyLimit) {
        text = [text substringFromIndex:text.length - kTBCopyLimit];
    }

    // ★ 1.2.2：复制这条路径上**不做任何别的事**。
    //   1.2.1 是一次点击里干三件事：重建报告 → 写 100 KB 文件 → 写 300 KB 粘贴板。
    //   设置进程内存上限很低，任何一步都可能让系统直接杀掉它（表现就是闪退）。
    //   现在报告在页面打开/刷新时就已经生成并落盘，复制只搬运一段字符串。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.12 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        TBTrace(@"复制：开始写粘贴板");
        BOOL ok = NO;
        @try {
            UIPasteboard *board = [UIPasteboard generalPasteboard];
            if (board) {
                board.string = text;
                ok = YES;
            }
        } @catch (__unused NSException *e) {
            ok = NO;
        }
        TBTrace(ok ? @"复制：完成" : @"复制：粘贴板不可用");

        if (ok) {
            [self tb_flash:[NSString stringWithFormat:@"已复制 %lu 个字符",
                            (unsigned long)text.length]];
        } else {
            [self tb_alert:[NSString stringWithFormat:
                            @"复制不可用。报告已经存成文件，可以用「分享」发出来，或用文件 App 打开：\n%@",
                            self.exportPath.length ? self.exportPath : TB_EXPORT]];
        }
    });
}

- (void)tb_share:(id)sender {
    TBTrace(@"点击「分享」");
    if (!self.cachedText.length) [self tb_reloadText];

    NSString *path = [self tb_exportFile];
    if (!path.length) {
        [self tb_alert:@"导出失败，请改用「复制」。"];
        return;
    }
    TBTrace(@"分享：准备分享面板");

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSURL *url = [NSURL fileURLWithPath:path];
            UIActivityViewController *activity =
                [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                  applicationActivities:nil];
            // iPad / 分屏下必须给 popover 锚点，否则直接崩。
            activity.popoverPresentationController.sourceView = self.view;
            activity.popoverPresentationController.sourceRect =
                CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
            activity.popoverPresentationController.permittedArrowDirections = 0;
            [self presentViewController:activity animated:YES completion:nil];
        } @catch (__unused NSException *e) {
            [self tb_alert:[NSString stringWithFormat:@"分享不可用，日志已保存到：\n%@", path]];
        }
    });
}

- (void)tb_clear:(id)sender {
    TBTrace(@"点击「清空」");
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:TB_MAIN_LOG error:nil];
        [fm removeItemAtPath:TB_SAFARI_LOG error:nil];
        [fm removeItemAtPath:TB_STATUS_LOG error:nil];
        [fm removeItemAtPath:TB_TRACE_LOG error:nil];
    } @catch (__unused NSException *e) {}

    [self tb_reloadText];
    [self tb_flash:@"已清空，重启桌面 / 打开一次 Safari 会重新记录"];
}

@end
