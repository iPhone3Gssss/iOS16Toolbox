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
static void TBTrace(NSString *step) {
    if (step.length == 0) return;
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
    [out appendString:@"\n"];

    [out appendString:@"--- 日志文件 ---\n"];
    [out appendFormat:@"主日志：%@\n  %@\n", TB_MAIN_LOG, TBLogFileSummary(TB_MAIN_LOG)];
    [out appendFormat:@"Safari 日志：%@\n  %@\n", TB_SAFARI_LOG, TBLogFileSummary(TB_SAFARI_LOG)];
    [out appendString:@"（Safari 日志缺失 ≠ 没注入。Safari 是沙盒进程，只能写自己容器的 tmp，\n"
                      @"  再由 tbnetd 转发；转发服务看不到容器时这里就永远是空的。\n"
                      @"  判断有没有注入只看下面「Safari 探针」一节。）\n\n"];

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

    // Safari 探针：这一段是 1.2.2 的核心诊断。
    // 之前只能靠「Safari 日志文件在不在」判断注入，而 Safari 写不写得了盘本身
    // 就不确定 —— 于是「没注入」和「注入了但写不进去」长得一模一样。
    [out appendString:@"--- Safari 探针 ---\n"];
    @try {
        NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:TB_STATUS_LOG];
        if (![status isKindOfClass:[NSDictionary class]]) status = nil;
        NSDictionary *alive = status[@"SafariAlive"];
        if ([alive isKindOfClass:[NSDictionary class]]) {
            NSDate *when = [NSDate dateWithTimeIntervalSince1970:[alive[@"time"] doubleValue]];
            NSInteger hooks = [alive[@"hooks"] integerValue];
            [out appendFormat:@"有过回应：%@ · 接管 %ld 项\n", [formatter stringFromDate:when], (long)hooks];
            if (hooks == 0) {
                [out appendString:@"→ 插件在 Safari 里活着，但一个补全类都没匹配上（类名不对）。\n"];
            }
        } else {
            [out appendString:@"还没有收到过 Safari 的回应。\n"
                            @"→ 到「Safari」分组点一次「Safari 探针」，3 秒后再刷新这一页。\n"
                            @"→ 仍然没有 = Safari 进程没加载插件：先点「重启 Safari」。\n"];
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
                if ([[NSDate date] timeIntervalSinceDate:at] > 300) {
                    [out appendString:@"→ 这条记录已经超过 5 分钟没更新了，可能不是本次运行的结果：\n"
                                    @"  到「Safari」分组点一次「Safari 探针」，再刷新这一页。\n"];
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
                            @"→ 点一次「Safari 探针」，3 秒后刷新这一页。\n"];
        }

        // 1.2.3：分层接管数（原来只存在于 Safari 自己的日志里，拿不出来）
        // 1.2.4：改成累计值 —— 之前报的是「本轮新增」，第二轮全是 0，
        //        把第一轮的 5/4/3/5 覆盖成了 0/0/0/0。
        // 1.2.6：先算出「真的拦截过几次」再决定怎么解读这四个数字。
        NSDictionary *blocked = [status[@"SafariBlocked"] isKindOfClass:[NSDictionary class]]
                                ? status[@"SafariBlocked"] : nil;
        NSInteger blockedCount = blocked ? [blocked[@"count"] integerValue] : 0;

        NSDictionary *layers = status[@"SafariLayers"];
        if ([layers isKindOfClass:[NSDictionary class]] && layers.count) {
            NSInteger l0 = [layers[@"L0"] integerValue];
            NSInteger l1 = [layers[@"L1"] integerValue];
            NSInteger l2 = [layers[@"L2"] integerValue];
            NSInteger l3 = [layers[@"L3"] integerValue];
            [out appendFormat:@"分层接管（累计）：① 取数据出口 %ld · ② 地址栏反射 %ld · "
                                @"③ proxy %ld · ③-b 关键字扫描 %ld\n",
             (long)l0, (long)l1, (long)l2, (long)l3];
            if (l0 == 0 && l3 == 0) {
                if (blockedCount > 0) {
                    // 1.2.6：有拦截记录就说明钩是装上了的，别拿旧快照吓人。
                    [out appendString:@"→ 这四个数字只是「某一时刻的快照」：Safari 是沙盒进程，\n"
                                    @"  分层数量只能靠通知带出来，桌面重启过或漏收一次就会停在旧值。\n"
                                    @"  已经拦截到补全，说明钩装上了 —— 这里的 0 不代表没钩到。\n"];
                } else {
                    [out appendString:@"→ ①和③-b 都是 0：一个补全类都没匹配上，钩的位置不对，\n"
                                    @"  不是开关的问题（此时「已拦截」也会是 0）。\n"];
                }
            }
        }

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
