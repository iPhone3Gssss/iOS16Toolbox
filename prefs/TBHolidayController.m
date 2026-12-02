//
//  TBHolidayController.m
//
//  「节假日数据」页 + 节假日数据的联网获取（1.6.1）
//
//  这一页只做四件事，全部围绕「一眼看懂」：
//    1. 上面写清楚现在用的是哪一年的数据、什么时候更新的、从哪个源来的；
//    2. 一个「立即联网获取」按钮，点完几秒内就有成功 / 失败的结果；
//    3. 数据源可选（4 个预置镜像 + 自定义地址），选中的那一行前面打勾；
//    4. 下面列出未来 7 天「上不上班 / 闹钟响不响」，直接和国务院放假安排对照。
//
//  渲染路径与主页完全相同（代码构建 specifier + viewDidLoad 里 setSpecifiers:），
//  那是本工程唯一被真机反复验证过能稳定显示的路径，不要在这里试新写法。
//
//  安全边界：
//    · 不 hook 任何系统方法，只读偏好、写偏好、下载一个 JSON；
//    · 下载在后台队列，主线程只负责弹提示和重画；
//    · 任何一步失败都只显示失败原因，绝不影响时钟里的重复选项，也不会崩设置。
//

#import "TBHolidayController.h"

#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#include <sys/stat.h>       // chmod：写缓存后把权限改成 0644，桌面（mobile）才读得到

#define TB_DOMAIN       @"com.zengyong.ios16toolbox"
#define TB_CHANGED      @"com.zengyong.ios16toolbox/changed"
#define TB_SYNC_NOTIFY  @"com.zengyong.ios16toolbox/workdaysync"

#define TB_HOLIDAY_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.holidays.plist"
#define kHolidaySource     @"HolidaySource"
#define kHolidayCustomURL  @"HolidayCustomURL"

// 行标识：靠它认行，和界面文案完全解耦（改文案也不会点错行）
static NSString *const kTBRowHolidayFetch = @"tb_holiday_fetch";
static NSString *const kTBRowHolidaySrc   = @"tb_holiday_src_";

typedef NS_ENUM(NSInteger, TBHCellType) {
    TBHCellGroup  = 0,
    TBHCellButton = 2,
    TBHCellStatic = 3,      // 纯文本行（没有控件、不参与交互），7 天清单用它
};

// ---------------------------------------------------------------------------
#pragma mark - 数据源（预置 4 个镜像 + 自定义）
//
// 全部指向同一份公开数据（NateScarlet/holiday-cn，每年国务院公告后更新，
// 含调休补班日），只是 CDN 不同。国内可达性：jsDelivr 最稳，GitHub 原始地址最差。
// 想换成自己的接口就选「自定义地址」，模板里的 {year} 会替换成当年年份。
// ---------------------------------------------------------------------------

static NSArray *TBHolidaySourceList(void) {
    static NSArray *list = nil;
    if (list) return list;
    @try {
        list = @[
            @{ @"id": @"jsdelivr", @"title": @"jsDelivr 镜像（推荐）",
               @"tpl": @"https://cdn.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%ld.json" },
            @{ @"id": @"fastly",   @"title": @"Fastly 镜像",
               @"tpl": @"https://fastly.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%ld.json" },
            @{ @"id": @"gcore",    @"title": @"Gcore 镜像",
               @"tpl": @"https://gcore.jsdelivr.net/gh/NateScarlet/holiday-cn@master/%ld.json" },
            @{ @"id": @"github",   @"title": @"GitHub 原始地址（较慢）",
               @"tpl": @"https://raw.githubusercontent.com/NateScarlet/holiday-cn/master/%ld.json" },
            @{ @"id": @"custom",   @"title": @"自定义地址…", @"tpl": @"" },
        ];
    } @catch (__unused NSException *e) {
        list = @[];
    }
    return list;
}

static NSString *TBHolidaySourceTemplate(NSString *source) {
    if (![source isKindOfClass:[NSString class]] || source.length == 0) return nil;
    for (NSDictionary *item in TBHolidaySourceList()) {
        NSString *ident = item[@"id"];
        if ([ident isKindOfClass:[NSString class]] && [ident isEqualToString:source]) {
            id tpl = item[@"tpl"];
            return [tpl isKindOfClass:[NSString class]] ? tpl : nil;
        }
    }
    return nil;
}

static NSString *TBHolidaySourceName(NSString *source) {
    for (NSDictionary *item in TBHolidaySourceList()) {
        NSString *ident = item[@"id"];
        if ([ident isKindOfClass:[NSString class]] && [ident isEqualToString:source]) {
            id title = item[@"title"];
            return [title isKindOfClass:[NSString class]] ? title : source;
        }
    }
    return source.length ? source : @"未设置";
}

// ---------------------------------------------------------------------------
#pragma mark - 偏好读写
//
// 和主页一样「双写」：CFPreferences 一份（对系统可见）+ plist 文件一份
// （tbnetd 是 root 进程，直读文件最稳）。读的时候先读文件，再退回 CFPreferences。
// ---------------------------------------------------------------------------

static NSString *TBHolidayPrefsPath(void) {
    return [@"/var/mobile/Library/Preferences"
            stringByAppendingPathComponent:[TB_DOMAIN stringByAppendingString:@".plist"]];
}

static NSString *TBHolidayPrefString(NSString *key) {
    if (key.length == 0) return nil;
    @try {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:TBHolidayPrefsPath()];
        id value = [dict isKindOfClass:[NSDictionary class]] ? dict[key] : nil;
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) return value;
    } @catch (__unused NSException *e) {}

    @try {
        CFStringRef domain = (__bridge CFStringRef)TB_DOMAIN;
        CFPreferencesAppSynchronize(domain);
        CFPropertyListRef raw = CFPreferencesCopyAppValue((__bridge CFStringRef)key, domain);
        if (raw) {
            id value = (__bridge_transfer id)raw;
            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) return value;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

static void TBHolidayPrefWrite(NSString *key, NSString *value) {
    if (key.length == 0) return;
    @try {
        CFStringRef domain = (__bridge CFStringRef)TB_DOMAIN;
        if (value.length) {
            CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                     (__bridge CFPropertyListRef)value, domain);
        } else {
            CFPreferencesSetAppValue((__bridge CFStringRef)key, NULL, domain);
        }
        CFPreferencesAppSynchronize(domain);
    } @catch (__unused NSException *e) {}

    @try {
        NSString *path = TBHolidayPrefsPath();
        NSDictionary *existing = [NSDictionary dictionaryWithContentsOfFile:path];
        NSMutableDictionary *dict = [existing isKindOfClass:[NSDictionary class]]
            ? [existing mutableCopy] : [NSMutableDictionary dictionary];
        if (value.length) dict[key] = value;
        else [dict removeObjectForKey:key];
        if ([dict writeToFile:path atomically:YES]) chmod(path.UTF8String, 0644);
    } @catch (__unused NSException *e) {}
}

NSString *TBHolidaySourceKey(void) {
    NSString *value = TBHolidayPrefString(kHolidaySource);
    if (TBHolidaySourceTemplate(value)) return value;
    return @"jsdelivr";          // 没选过 / 存的值已经不认识：按默认镜像
}

NSString *TBHolidayCustomURL(void) {
    NSString *value = TBHolidayPrefString(kHolidayCustomURL);
    return [value isKindOfClass:[NSString class]] ? value : nil;
}

NSString *TBHolidaySourceTitle(void) {
    return TBHolidaySourceName(TBHolidaySourceKey());
}

// ---------------------------------------------------------------------------
#pragma mark - 日历 / 判定（与 Toolbox.m 里的实现逐字一致，别在这里「优化」）
//
// 桌面用的是同一套规则：有数据的日子以数据为准（1 放假 / 0 调休上班），
// 没有数据的日子按周一到周五。两边不一致的话，这一页显示「会响」而闹钟不响。
// ---------------------------------------------------------------------------

static NSCalendar *TBHolidayCalendar(void) {
    static NSCalendar *cal = nil;
    if (cal) return cal;
    @try {
        cal = [[NSCalendar alloc] initWithCalendarIdentifier:NSCalendarIdentifierGregorian];
        NSTimeZone *tz = [NSTimeZone timeZoneWithName:@"Asia/Shanghai"];
        if (tz) cal.timeZone = tz;
    } @catch (__unused NSException *e) {}
    return cal;
}

static NSString *TBHolidayDateKey(NSDate *date) {
    NSCalendar *cal = TBHolidayCalendar();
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

static NSString *TBHolidayWeekdayName(NSDate *date) {
    static NSArray *names = nil;
    if (!names) names = @[ @"周日", @"周一", @"周二", @"周三", @"周四", @"周五", @"周六" ];
    NSCalendar *cal = TBHolidayCalendar();
    if (!cal || !date) return @"";
    NSInteger weekday = [cal component:NSCalendarUnitWeekday fromDate:date];
    if (weekday < 1 || weekday > 7) return @"";
    return names[weekday - 1];
}

static BOOL TBHolidayIsWorkday(NSDate *date, NSDictionary *days) {
    if (!date) return NO;
    NSString *key = TBHolidayDateKey(date);
    id value = (key && [days isKindOfClass:[NSDictionary class]]) ? days[key] : nil;
    if ([value isKindOfClass:[NSNumber class]]) return ![value boolValue];

    NSCalendar *cal = TBHolidayCalendar();
    if (!cal) return NO;
    NSInteger weekday = [cal component:NSCalendarUnitWeekday fromDate:date];
    return (weekday >= 2 && weekday <= 6);
}

static NSInteger TBHolidayCurrentYear(void) {
    NSCalendar *cal = TBHolidayCalendar();
    return cal ? [cal component:NSCalendarUnitYear fromDate:[NSDate date]] : 0;
}

static NSInteger TBHolidayCurrentMonth(void) {
    NSCalendar *cal = TBHolidayCalendar();
    return cal ? [cal component:NSCalendarUnitMonth fromDate:[NSDate date]] : 0;
}

// ---------------------------------------------------------------------------
#pragma mark - 缓存文件
// ---------------------------------------------------------------------------

static NSDictionary *TBHolidayTable(void) {
    // 设置页不在热路径上（一次页面生命周期只构建几次 specifier），
    // 直接读文件，永远拿到最新的一份，不做缓存。
    @try {
        NSDictionary *root = [NSDictionary dictionaryWithContentsOfFile:TB_HOLIDAY_PATH];
        if ([root isKindOfClass:[NSDictionary class]]) return root;
    } @catch (__unused NSException *e) {}
    return nil;
}
NSDictionary *TBHolidayDayMap(void) {
    id days = TBHolidayTable()[@"days"];
    return [days isKindOfClass:[NSDictionary class]] ? days : @{};
}

static NSDictionary *TBHolidayNameMap(void) {
    id names = TBHolidayTable()[@"names"];
    return [names isKindOfClass:[NSDictionary class]] ? names : @{};
}

static NSString *TBHolidayUpdatedText(void) {
    id stamp = TBHolidayTable()[@"updated"];
    double seconds = [stamp isKindOfClass:[NSNumber class]] ? [stamp doubleValue] : 0;
    if (seconds <= 0) return nil;
    @try {
        static NSDateFormatter *formatter = nil;
        if (!formatter) {
            formatter = [[NSDateFormatter alloc] init];
            formatter.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
            formatter.dateFormat = @"MM-dd HH:mm";
        }
        return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:seconds]];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 按年份统计：「2026 年 39 天 · 2027 年 5 天」（最多列两年，够用又不啰嗦）
static NSString *TBHolidayYearSummary(NSDictionary *days) {
    if (![days isKindOfClass:[NSDictionary class]] || days.count == 0) return nil;
    NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
    for (id key in days) {
        if (![key isKindOfClass:[NSString class]] || [(NSString *)key length] < 4) continue;
        NSString *year = [(NSString *)key substringToIndex:4];
        counts[year] = @([counts[year] integerValue] + 1);
    }
    if (counts.count == 0) return nil;

    NSArray *years = [counts.allKeys sortedArrayUsingSelector:@selector(compare:)];
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *year in years) {
        if (parts.count >= 2) break;
        [parts addObject:[NSString stringWithFormat:@"%@ 年 %ld 天", year,
                          (long)[counts[year] integerValue]]];
    }
    return [parts componentsJoinedByString:@" · "];
}

NSString *TBHolidayDataLine(void) {
    NSDictionary *days = TBHolidayDayMap();
    NSString *summary = TBHolidayYearSummary(days);
    if (!summary.length) return @"还没有数据";
    NSString *updated = TBHolidayUpdatedText();
    if (updated.length) return [NSString stringWithFormat:@"%@ · %@ 更新", summary, updated];
    return summary;
}

// 主页靠这个指纹判断「刚从数据页回来，内容变了没有」
NSString *TBHolidaySignature(void) {
    NSDictionary *table = TBHolidayTable();
    id updated = table[@"updated"];
    id count = table[@"count"];
    return [NSString stringWithFormat:@"%@|%@|%@|%@",
            [updated isKindOfClass:[NSNumber class]] ? updated : @0,
            [count isKindOfClass:[NSNumber class]] ? count : @0,
            TBHolidaySourceKey(), TBHolidayCustomURL() ?: @""];
}

static BOOL TBHolidaySaveData(NSDictionary *days, NSDictionary *names, NSInteger year) {
    if (![days isKindOfClass:[NSDictionary class]] || days.count == 0) return NO;
    @try {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        out[@"year"] = @(year);
        out[@"updated"] = @([[NSDate date] timeIntervalSince1970]);
        out[@"count"] = @(days.count);
        out[@"days"] = days;
        if ([names isKindOfClass:[NSDictionary class]] && names.count) out[@"names"] = names;

        BOOL ok = [out writeToFile:TB_HOLIDAY_PATH atomically:YES];
        if (ok) chmod(TB_HOLIDAY_PATH.UTF8String, 0644);
        return ok;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

// ---------------------------------------------------------------------------
#pragma mark - 联网获取
// ---------------------------------------------------------------------------

static BOOL gTBHolidayFetching = NO;

static NSString *TBHolidayURLFor(NSString *source, NSString *custom, NSInteger year) {
    NSString *tpl = nil;
    if ([source isEqualToString:@"custom"]) {
        tpl = [custom isKindOfClass:[NSString class]] ? custom : nil;
        // 自定义地址支持 {year} 占位符；没写占位符就原样请求（有些接口按年分文件，
        // 有些直接给全部年份，两种都兼容）。
        if ([tpl containsString:@"{year}"]) {
            tpl = [tpl stringByReplacingOccurrencesOfString:@"{year}"
                                                 withString:[NSString stringWithFormat:@"%ld", (long)year]];
        }
        return tpl.length ? [tpl stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]] : nil;
    }

    tpl = TBHolidaySourceTemplate(source);
    if (!tpl.length) tpl = TBHolidaySourceTemplate(@"jsdelivr");
    if (!tpl.length) return nil;
    // 预置模板统一是 ".../2026.json" 形式，用 %ld 拼年份。
    @try {
        return [NSString stringWithFormat:tpl, (long)year];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 同步 GET（调用方必须在后台线程）。超时自己控制，不依赖默认的 60 秒。
static NSData *TBHolidayHTTPGet(NSString *urlString, NSTimeInterval timeout) {
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) return nil;

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.timeoutInterval = timeout;
    request.cachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    [request setValue:@"iOS16Toolbox" forHTTPHeaderField:@"User-Agent"];

    __block NSData *result = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    @try {
        NSURLSessionDataTask *task = [[NSURLSession sharedSession]
            dataTaskWithRequest:request
            completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                if ([data isKindOfClass:[NSData class]] && data.length > 0) result = data;
                dispatch_semaphore_signal(sem);
            }];
        [task resume];
    } @catch (__unused NSException *e) {
        return nil;
    }
    dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                               (int64_t)((timeout + 5.0) * NSEC_PER_SEC)));
    return result;
}

// 解析。兼容两种常见写法：
//   { "year": 2026, "days": [ {"date":"2026-01-01","isOffDay":true}, … ] }   ← holiday-cn
//   { "days": { "2026-01-01": true, … } }                                     ← 手写的接口
// 任何一步不符合预期就返回 nil，绝不写入半份数据。
static NSDictionary *TBHolidayParse(NSData *data, NSInteger fallbackYear) {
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
                if ([offDay isKindOfClass:[NSNumber class]]) map[key] = [offDay boolValue] ? @1 : @0;
            }
        }
    }

    if (map.count == 0) return nil;

    // 只认「像节假日表」的数据：至少有一天日期落在我们要的年份上。
    BOOL matched = NO;
    NSString *prefix = [NSString stringWithFormat:@"%04ld-", (long)fallbackYear];
    for (NSString *key in map) {
        if ([key hasPrefix:prefix]) { matched = YES; break; }
    }
    if (!matched) return nil;

    return @{ @"days": map, @"names": names };
}

static void TBHolidayNotifySpringBoard(void) {
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_SYNC_NOTIFY,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

// 让 tbnetd 立刻再取一次（它会顺带刷新桌面）。
static void TBHolidayAskDaemon(void) {
    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_CHANGED,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

// 设置自己取不到时，给后台服务留 3 次机会（每 6 秒看一次文件）。
static void TBHolidayWaitDaemon(double before, NSInteger left, NSString *problem,
                                void (^completion)(BOOL, NSString *)) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(6.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @autoreleasepool {
            id stamp = TBHolidayTable()[@"updated"];
            double after = [stamp isKindOfClass:[NSNumber class]] ? [stamp doubleValue] : 0;
            if (after > before + 0.5 && TBHolidayDayMap().count > 0) {
                gTBHolidayFetching = NO;
                TBHolidayNotifySpringBoard();
                if (completion) {
                    completion(YES, [NSString stringWithFormat:@"后台服务已代为更新：%@",
                                     TBHolidayDataLine()]);
                }
                return;
            }
            if (left > 1) {
                TBHolidayWaitDaemon(before, left - 1, problem, completion);
                return;
            }
            gTBHolidayFetching = NO;
            NSString *text = problem ?: @"获取失败，稍后再试或换一个数据源。";
            if (completion) {
                completion(NO, [text stringByAppendingString:
                                @"\n已交给后台服务继续重试，过一会儿再进来看看。"]);
            }
        }
    });
}

void TBHolidayFetchNow(void (^completion)(BOOL ok, NSString *message)) {
    if (gTBHolidayFetching) {
        if (completion) completion(NO, @"正在获取，请稍候…");
        return;
    }
    gTBHolidayFetching = YES;

    NSInteger year = TBHolidayCurrentYear();
    NSInteger month = TBHolidayCurrentMonth();
    NSString *source = TBHolidaySourceKey();
    NSString *custom = TBHolidayCustomURL();

    id stamp = TBHolidayTable()[@"updated"];
    double before = [stamp isKindOfClass:[NSNumber class]] ? [stamp doubleValue] : 0;

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            // 先把已有的表整份带过来：不同年份、以及某一年取失败时，
            // 都不会把上一份好数据冲掉（合并写回）。
            NSMutableDictionary *days = [TBHolidayDayMap() mutableCopy] ?: [NSMutableDictionary dictionary];
            NSMutableDictionary *names = [TBHolidayNameMap() mutableCopy] ?: [NSMutableDictionary dictionary];

            NSString *problem = nil;
            BOOL primaryOK = NO;

            // 11、12 月顺便取一次明年的：未来 7 天的窗口会跨年，
            // 元旦那几天没有明年的数据就会被当成普通工作日。
            NSMutableArray *years = [NSMutableArray arrayWithObject:@(year)];
            if (month >= 11) [years addObject:@(year + 1)];

            for (NSNumber *item in years) {
                NSInteger y = [item integerValue];
                BOOL primary = (y == year);

                NSString *url = TBHolidayURLFor(source, custom, y);
                if (!url.length) {
                    if (primary) problem = @"还没有填写自定义地址 —— 请先点下面的「自定义地址」填一个。";
                    continue;
                }

                NSData *data = TBHolidayHTTPGet(url, 15.0);
                if (!data) {
                    if (primary) problem = @"下载失败 —— 检查网络，或换一个数据源再试。";
                    continue;
                }

                NSDictionary *parsed = TBHolidayParse(data, y);
                if (!parsed) {
                    if (primary) problem = @"这个地址返回的内容不是节假日数据。";
                    continue;
                }

                [days addEntriesFromDictionary:parsed[@"days"]];
                [names addEntriesFromDictionary:parsed[@"names"]];
                if (primary) primaryOK = YES;
            }

            if (primaryOK) {
                BOOL saved = TBHolidaySaveData(days, names, year);
                dispatch_async(dispatch_get_main_queue(), ^{
                    gTBHolidayFetching = NO;
                    if (saved) {
                        TBHolidayNotifySpringBoard();
                        if (completion) {
                            completion(YES, [NSString stringWithFormat:@"已更新：%@\n来源：%@",
                                             TBHolidayDataLine(), TBHolidaySourceTitle()]);
                        }
                    } else if (completion) {
                        completion(NO, @"数据下载成功，但写入缓存失败（存储空间或权限问题）。");
                    }
                });
                return;
            }

            // 设置进程取不到（个别系统会限制设置联网）：转交后台服务。
            TBHolidayAskDaemon();
            dispatch_async(dispatch_get_main_queue(), ^{
                TBHolidayWaitDaemon(before, 3, problem, completion);
            });
        }
    });
}

// ---------------------------------------------------------------------------
#pragma mark - 文字摘要
// ---------------------------------------------------------------------------

// 未来 7 天，一行一天。主页只取前两行（今天 / 明天），数据页把 7 行全列出来。
static NSArray<NSString *> *TBHolidayWeekLines(void) {
    NSCalendar *cal = TBHolidayCalendar();
    if (!cal) return @[ @"读不到日历，无法列出未来 7 天。" ];

    NSDictionary *days = TBHolidayDayMap();
    NSDictionary *names = TBHolidayNameMap();
    NSDate *now = [NSDate date];

    NSMutableArray *lines = [NSMutableArray array];
    for (NSInteger i = 0; i < 7; i++) {
        @autoreleasepool {
            NSDate *day = [cal dateByAddingUnit:NSCalendarUnitDay value:i toDate:now options:0];
            if (!day) continue;

            NSString *key = TBHolidayDateKey(day);
            NSString *weekday = TBHolidayWeekdayName(day);
            BOOL work = TBHolidayIsWorkday(day, days);
            id raw = key ? days[key] : nil;
            NSString *holidayName = key ? names[key] : nil;

            NSString *state = nil;
            if ([raw isKindOfClass:[NSNumber class]] && ![raw boolValue]) {
                state = @"上班（调休）";
            } else if ([raw isKindOfClass:[NSNumber class]] && [raw boolValue]) {
                state = holidayName.length ? [NSString stringWithFormat:@"休息（%@）", holidayName]
                                           : @"休息（法定假日）";
            } else if (work) {
                state = @"上班";
            } else {
                state = @"休息（周末）";
            }

            NSString *prefix = (i == 0) ? @"今天" : ((i == 1) ? @"明天" : @"");
            NSString *date = (key.length >= 10) ? [key substringFromIndex:5] : @"--";
            NSString *head = prefix.length ? [NSString stringWithFormat:@"%@ %@", prefix, date] : date;
            [lines addObject:[NSString stringWithFormat:@"%@ %@ · %@ · %@",
                              head, weekday, state, work ? @"响铃" : @"不响铃"]];
        }
    }
    return lines;
}

NSString *TBHolidayWeekTable(void) {
    return [TBHolidayWeekLines() componentsJoinedByString:@"\n"];
}

// ---------------------------------------------------------------------------
#pragma mark - 控制器
// ---------------------------------------------------------------------------

@interface TBHolidayController ()
- (NSArray *)tb_buildSpecifiers;
- (void)tb_applyBuiltSpecifiers;
- (void)tb_refreshRows;
- (void)tb_toast:(NSString *)message;
- (PSSpecifier *)tb_group:(NSString *)title footer:(NSString *)footer;
- (PSSpecifier *)tb_button:(NSString *)title identifier:(NSString *)identifier;
- (PSSpecifier *)tb_static:(NSString *)title identifier:(NSString *)identifier;
- (NSString *)tb_identifierAtIndexPath:(NSIndexPath *)indexPath;
- (void)tb_fetchNow;
- (void)tb_pickSource:(NSString *)source;
- (void)tb_editCustomURL;
@end

@implementation TBHolidayController {
    NSArray *_tbBuilt;
    BOOL _tbReloading;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    @try { self.title = @"节假日数据"; } @catch (__unused NSException *e) {}
    [self tb_applyBuiltSpecifiers];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 只有「一行都没有」时才重建（系统从后台回来可能把 _specifiers 清空）。
    BOOL needsRebuild = YES;
    @try {
        if ([self.view isKindOfClass:[UITableView class]]) {
            UITableView *table = (UITableView *)self.view;
            NSInteger rows = 0;
            for (NSInteger s = 0; s < (NSInteger)table.numberOfSections; s++) {
                rows += [table numberOfRowsInSection:s];
            }
            needsRebuild = (rows == 0);
        }
    } @catch (__unused NSException *e) {}
    if (needsRebuild) [self tb_applyBuiltSpecifiers];
}

- (NSArray *)specifiers {
    NSArray *list = _tbBuilt;
    if (![list isKindOfClass:[NSArray class]] || list.count == 0) {
        list = [self tb_buildSpecifiers];
        if ([list isKindOfClass:[NSArray class]] && list.count) _tbBuilt = list;
    }
    return list;
}

- (void)reloadSpecifiers {
    if (_tbReloading) return;
    _tbReloading = YES;
    @try { [super reloadSpecifiers]; } @catch (__unused NSException *e) {}
    _tbReloading = NO;
    [self tb_applyBuiltSpecifiers];
}

- (void)tb_applyBuiltSpecifiers {
    NSArray *built = [self tb_buildSpecifiers];
    if (![built isKindOfClass:[NSArray class]] || built.count == 0) return;
    _tbBuilt = built;

    @try {
        SEL setSel = NSSelectorFromString(@"setSpecifiers:");
        if ([self respondsToSelector:setSel]) {
            ((void (*)(id, SEL, id))objc_msgSend)(self, setSel, built);
        }
    } @catch (__unused NSException *e) {}

    @try {
        if ([self.view isKindOfClass:[UITableView class]]) {
            [(UITableView *)self.view reloadData];
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark 构建

- (PSSpecifier *)tb_group:(NSString *)title footer:(NSString *)footer {
    @try {
        PSSpecifier *group = [PSSpecifier preferenceSpecifierNamed:title ?: @""
                                                            target:nil
                                                               set:NULL
                                                               get:NULL
                                                            detail:nil
                                                              cell:TBHCellGroup
                                                              edit:nil];
        if (!group) return nil;
        if (footer.length) [group setProperty:footer forKey:@"footerText"];
        return group;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (PSSpecifier *)tb_button:(NSString *)title identifier:(NSString *)identifier {
    @try {
        PSSpecifier *specifier = [PSSpecifier preferenceSpecifierNamed:title
                                                                target:self
                                                                   set:NULL
                                                                   get:NULL
                                                                detail:nil
                                                                  cell:TBHCellButton
                                                                  edit:nil];
        if (!specifier) return nil;
        [specifier setTarget:self];
        [specifier setProperty:@YES forKey:@"enabled"];
        if (identifier.length) [specifier setProperty:identifier forKey:@"id"];
        return specifier;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static void TBHAppend(NSMutableArray *array, id object) {
    if (array && object) [array addObject:object];
}

// 纯展示行：没有控件、点不动（点了也会在 didSelect 里立刻取消选中）。
// target 仍然给 self：Preferences 对「没有 target」的 cell 有额外的灰化逻辑，
// 给上 target 才能保证文字是正常颜色。
- (PSSpecifier *)tb_static:(NSString *)title identifier:(NSString *)identifier {
    @try {
        PSSpecifier *specifier = [PSSpecifier preferenceSpecifierNamed:title
                                                                target:self
                                                                   set:NULL
                                                                   get:NULL
                                                                detail:nil
                                                                  cell:TBHCellStatic
                                                                  edit:nil];
        if (!specifier) return nil;
        if (identifier.length) [specifier setProperty:identifier forKey:@"id"];
        return specifier;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (NSArray *)tb_buildSpecifiers {
    NSMutableArray *list = [NSMutableArray array];

    NSDictionary *days = TBHolidayDayMap();
    NSString *source = TBHolidaySourceKey();
    NSString *custom = TBHolidayCustomURL();
    NSString *yearSummary = TBHolidayYearSummary(days);
    NSString *updated = TBHolidayUpdatedText();

    // ---------- 1. 当前数据 ----------
    NSMutableString *current = [NSMutableString string];
    if (yearSummary.length) {
        [current appendFormat:@"数据覆盖：%@\n", yearSummary];
        [current appendFormat:@"最后更新：%@\n", updated.length ? updated : @"未知"];
        [current appendFormat:@"数据来源：%@", TBHolidaySourceName(source)];
    } else {
        [current appendString:@"本地还没有节假日数据。\n"
                            @"点下面的「立即联网获取」，几秒钟就能取回今年的安排。\n"
                            @"没有数据时只能按「周一到周五」判断，法定假日和调休会判错。"];
    }
    TBHAppend(list, [self tb_group:@"当前数据" footer:current]);
    TBHAppend(list, [self tb_button:(gTBHolidayFetching ? @"正在获取…" : @"立即联网获取")
                         identifier:kTBRowHolidayFetch]);

    // ---------- 2. 数据源 ----------
    NSMutableString *sourceFooter = [NSMutableString string];
    [sourceFooter appendString:@"同一份公开的国内法定节假日表（含调休补班日），只是镜像不同。\n"
                              @"哪个快用哪个；「自定义」可以填自己的接口地址，"];
    [sourceFooter appendString:@"地址里的 {year} 会替换成当年年份，不写也可以。"];
    if ([source isEqualToString:@"custom"]) {
        [sourceFooter appendFormat:@"\n\n当前自定义地址：\n%@",
         custom.length ? custom : @"（还没填，点上面的「自定义地址…」填写）"];
    }

    TBHAppend(list, [self tb_group:@"数据源" footer:sourceFooter]);
    for (NSDictionary *item in TBHolidaySourceList()) {
        NSString *ident = item[@"id"];
        NSString *title = item[@"title"];
        if (![ident isKindOfClass:[NSString class]] || ![title isKindOfClass:[NSString class]]) continue;

        NSString *label = [ident isEqualToString:source]
            ? [NSString stringWithFormat:@"✓ %@", title]
            : title;
        TBHAppend(list, [self tb_button:label
                             identifier:[kTBRowHolidaySrc stringByAppendingString:ident]]);
    }

    // ---------- 3. 未来 7 天 ----------
    // 用静态行（不是按钮）逐天列出来：一眼就能和国务院放假安排对上。
    TBHAppend(list, [self tb_group:@"未来 7 天"
                            footer:@"法定节假日与周末「不响」，调休上班日「会响」。\n"
                                   @"闹钟本身一直是「开着」的，假期只是不响。"]);
    NSArray<NSString *> *week = TBHolidayWeekLines();
    for (NSUInteger i = 0; i < week.count; i++) {
        NSString *identifier = [NSString stringWithFormat:@"tb_holiday_day_%lu", (unsigned long)i];
        TBHAppend(list, [self tb_static:week[i] identifier:identifier]);
    }

    return list;
}

#pragma mark 行点击

- (NSString *)tb_identifierAtIndexPath:(NSIndexPath *)indexPath {
    NSArray *list = _tbBuilt;
    if (![list isKindOfClass:[NSArray class]] || !indexPath) return nil;

    NSInteger targetSection = indexPath.section;
    NSInteger targetRow = indexPath.row;
    NSInteger section = -1;
    NSInteger row = 0;

    for (PSSpecifier *specifier in list) {
        if (![specifier isKindOfClass:[PSSpecifier class]]) continue;

        BOOL isGroup = NO;
        @try {
            isGroup = ([specifier propertyForKey:@"key"] == nil &&
                       [specifier propertyForKey:@"id"] == nil);
        } @catch (__unused NSException *e) {
            isGroup = NO;
        }

        if (isGroup) {
            section++;
            row = 0;
            if (section > targetSection) break;
            continue;
        }
        if (section == targetSection) {
            if (row == targetRow) {
                @try {
                    id value = [specifier propertyForKey:@"id"];
                    if ([value isKindOfClass:[NSString class]]) return value;
                } @catch (__unused NSException *e) {}
                return nil;
            }
            row++;
        }
    }
    return nil;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *identifier = [self tb_identifierAtIndexPath:indexPath];

    if (identifier.length) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];

        if ([identifier isEqualToString:kTBRowHolidayFetch]) {
            [self tb_fetchNow];
            return;
        }
        if ([identifier hasPrefix:kTBRowHolidaySrc]) {
            [self tb_pickSource:[identifier substringFromIndex:kTBRowHolidaySrc.length]];
            return;
        }
        if ([identifier hasPrefix:@"tb_holiday_day_"]) return;   // 纯展示行：点一下什么都不做
    }

    @try {
        SEL sel = @selector(tableView:didSelectRowAtIndexPath:);
        Class superClass = class_getSuperclass([self class]);
        if (superClass && class_getInstanceMethod(superClass, sel)) {
            IMP superIMP = class_getMethodImplementation(superClass, sel);
            if (superIMP) {
                ((void (*)(id, SEL, UITableView *, NSIndexPath *))superIMP)(self, sel, tableView, indexPath);
            }
        }
    } @catch (__unused NSException *e) {}
}

#pragma mark 动作

- (void)tb_fetchNow {
    if (gTBHolidayFetching) {
        [self tb_toast:@"正在获取，请稍候…"];
        return;
    }

    // 先发起（它会把 gTBHolidayFetching 置成 YES），再重画 ——
    // 这样按钮标题才真的是「正在获取…」。
    __weak TBHolidayController *weakSelf = self;
    TBHolidayFetchNow(^(BOOL ok, NSString *message) {
        TBHolidayController *strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf tb_refreshRows];
        [strongSelf tb_toast:message ?: (ok ? @"已更新" : @"获取失败")];
    });
    [self tb_refreshRows];
}

- (void)tb_pickSource:(NSString *)source {
    if (![source isKindOfClass:[NSString class]] || source.length == 0) return;

    // 「自定义」这一行有两种含义，按状态区分：
    //   · 还没填过地址 / 已经在用自定义 → 打开编辑框（保存即切换，顺便能改地址）
    //   · 别的源在用、地址已经填过      → 只切过去
    if ([source isEqualToString:@"custom"]) {
        BOOL usingCustom = [TBHolidaySourceKey() isEqualToString:@"custom"];
        if (usingCustom || [TBHolidayCustomURL() length] == 0) {
            [self tb_editCustomURL];
            return;
        }
    }

    TBHolidayPrefWrite(kHolidaySource, source);
    [self tb_refreshRows];
    [self tb_toast:[NSString stringWithFormat:@"已切换到：%@\n点「立即联网获取」用新地址取一次。",
                    TBHolidaySourceName(source)]];
}

- (void)tb_editCustomURL {
    NSString *current = TBHolidayCustomURL();
    @try {
        UIAlertController *alert = [UIAlertController
            alertControllerWithTitle:@"自定义数据源"
                             message:@"填一个返回节假日 JSON 的地址。\n"
                                     @"地址里的 {year} 会替换成当年年份，例如：\n"
                                     @"https://example.com/holiday/{year}.json"
                      preferredStyle:UIAlertControllerStyleAlert];

        [alert addTextFieldWithConfigurationHandler:^(UITextField *field) {
            field.placeholder = @"https://…";
            field.text = current;
            field.keyboardType = UIKeyboardTypeURL;
            field.autocapitalizationType = UITextAutocapitalizationTypeNone;
            field.autocorrectionType = UITextAutocorrectionTypeNo;
            field.clearButtonMode = UITextFieldViewModeWhileEditing;
        }];

        __weak TBHolidayController *weakSelf = self;
        __weak UIAlertController *weakAlert = alert;
        [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        [alert addAction:[UIAlertAction actionWithTitle:@"保存并使用" style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
            TBHolidayController *strongSelf = weakSelf;
            NSString *text = weakAlert.textFields.firstObject.text;
            text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (text.length == 0) {
                [strongSelf tb_toast:@"地址是空的，没有保存。"];
                return;
            }
            TBHolidayPrefWrite(kHolidayCustomURL, text);
            TBHolidayPrefWrite(kHolidaySource, @"custom");
            [strongSelf tb_refreshRows];
            [strongSelf tb_toast:@"已保存自定义地址。\n点「立即联网获取」试一下能不能取到数据。"];
        }]];

        [self presentViewController:alert animated:YES completion:nil];
    } @catch (__unused NSException *e) {}
}

- (void)tb_refreshRows {
    @try {
        [self tb_applyBuiltSpecifiers];
    } @catch (__unused NSException *e) {}
}

- (void)tb_toast:(NSString *)message {
    if (message.length == 0) return;
    @try {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"节假日数据"
                                                                      message:message
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    } @catch (__unused NSException *e) {}
}

@end
