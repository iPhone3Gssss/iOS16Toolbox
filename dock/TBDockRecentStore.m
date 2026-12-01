//
//  TBDockRecentStore.m
//

#import "TBDockRecentStore.h"
#import "TBDockRuntime.h"
#import "../Toolbox.h"
#import <time.h>

// 原始队列上限：比显示上限（3）多留几条，容量从 1 调回 3 时还能看到历史。
// 显示多少由 -recentIdentifiersExcluding: 按容量切片，队列本身只存 identifier。
static const NSUInteger kTBDockRecentRawLimit = 8;

#pragma mark - 系统查询（全部做过存在性校验）

static id TBDockApplicationProxy(NSString *bundleIdentifier) {
    @try {
        Class proxyClass = TBDockClass("LSApplicationProxy");
        if (!proxyClass || bundleIdentifier.length == 0) return nil;
        if (!TBDockMethodOK(proxyClass, "applicationProxyForIdentifier:", YES, 3, "@") ||
            !TBDockMethodArgumentOK(proxyClass, "applicationProxyForIdentifier:", YES, 2, "@")) return nil;
        SEL sel = sel_registerName("applicationProxyForIdentifier:");
        return ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, sel, bundleIdentifier);
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 返回 -1 表示「无法判断」，此时调用方应当保留该条目（宁可留着也不误删）。
static int TBDockProxyInstalled(id proxy) {
    if (!proxy) return -1;
    @try {
        Class cls = object_getClass(proxy);
        if (!cls) return -1;
        if (!TBDockMethodOK(cls, "isInstalled", NO, 2, "Bc")) return -1;
        SEL sel = sel_registerName("isInstalled");
        return ((BOOL (*)(id, SEL))objc_msgSend)(proxy, sel) ? 1 : 0;
    } @catch (__unused NSException *e) {
        return -1;
    }
}

static BOOL TBDockIdentifierLooksValid(NSString *identifier) {
    if (![identifier isKindOfClass:[NSString class]]) return NO;
    if (identifier.length < 3 || identifier.length > 200) return NO;
    if ([identifier rangeOfString:@"."].location == NSNotFound) return NO;
    if ([identifier rangeOfString:@" "].location != NSNotFound) return NO;

    // ★ 1.9.5：-runningApplications 会把系统界面进程也列进来（搜索、锁屏、通知中心），
    //   它们的图标放进 Dock 里既不和谐也没有意义。按名字挡掉，
    //   比逐条去查 LSApplicationProxy 便宜得多（后者在主线程上是多余的 XPC 往返）。
    //   注意这里只挡系统 UI，Safari（com.apple.mobilesafari）、设置这类真实应用要保留。
    if ([identifier rangeOfString:@"springboard" options:NSCaseInsensitiveSearch].location != NSNotFound) return NO;
    if ([identifier rangeOfString:@"spotlight" options:NSCaseInsensitiveSearch].location != NSNotFound) return NO;
    if ([identifier rangeOfString:@"lockScreen" options:NSCaseInsensitiveSearch].location != NSNotFound) return NO;
    if ([identifier isEqualToString:@"com.apple.SBUserNotification"]) return NO;
    if ([identifier isEqualToString:@"com.apple.IncomingCall"]) return NO;
    return YES;
}

#pragma mark - 系统「最近使用」兜底来源（1.9.4）

// 为什么加这一层：1.9.3 真机上三个 SBApplication*Notification 一个都没触发，
// 于是「最近使用」永远是 0 条 —— 胶囊里只剩固定 Dock 那几个图标。
// 这里补一条不依赖通知的只读来源：当前在运行的应用 + 各自最后一次激活时间。
// 全部走 KVC + 方法签名校验，任何一环取不到就返回 nil，功能自动退化成
// 「只记自己点过的」，绝不会因此不挂载或崩溃。

static NSString *TBDockApplicationIdentifier(id application) {
    if (!application) return nil;
    @try {
        for (NSString *key in @[ @"bundleIdentifier", @"applicationBundleIdentifier" ]) {
            id value = [application valueForKey:key];
            if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
                return (NSString *)value;
            }
        }
    } @catch (__unused NSException *e) {}
    @try {
        id info = [application valueForKey:@"info"];
        id value = [info valueForKey:@"bundleIdentifier"];
        if ([value isKindOfClass:[NSString class]] && [(NSString *)value length]) {
            return (NSString *)value;
        }
    } @catch (__unused NSException *e) {}
    return nil;
}

// 最后一次激活时间。不同系统版本可能是 NSDate 也可能是 NSNumber，
// 都没有就返回 0（表示「不知道」），调用方据此决定是否采用系统顺序。
static double TBDockApplicationLastActive(id application) {
    if (!application) return 0.0;
    NSArray<NSString *> *keys = @[ @"lastActivationDate", @"lastActivatedTime",
                                   @"lastActivationTime", @"lastLaunchDate", @"lastExitDate" ];
    for (NSString *key in keys) {
        @try {
            id value = [application valueForKey:key];
            if ([value isKindOfClass:[NSDate class]]) {
                return [(NSDate *)value timeIntervalSince1970];
            }
            if ([value isKindOfClass:[NSNumber class]]) {
                return [(NSNumber *)value doubleValue];
            }
        } @catch (__unused NSException *e) {}
    }
    return 0.0;
}

// 返回「按最后激活时间倒序」的 bundle identifier 列表。
// outHasStamp 置 NO 表示时间戳一个都没拿到，此时数组顺序只代表系统返回顺序，不可当排序依据。
static NSArray<NSString *> *TBDockRunningApplicationsInUseOrder(BOOL *outHasStamp) {
    if (outHasStamp) *outHasStamp = NO;
    @try {
        Class controllerClass = TBDockClass("SBApplicationController");
        if (!controllerClass) return nil;
        if (!TBDockMethodOK(controllerClass, "sharedInstance", YES, 2, "@")) return nil;
        id controller = ((id (*)(id, SEL))objc_msgSend)(controllerClass, sel_registerName("sharedInstance"));
        if (!controller) return nil;

        Class instanceClass = object_getClass(controller);
        const char *selectorName = "runningApplications";
        if (!TBDockMethodOK(instanceClass, selectorName, NO, 2, "@")) return nil;
        id list = ((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName(selectorName));
        if (![list isKindOfClass:[NSArray class]]) return nil;

        NSMutableArray<NSDictionary *> *entries = [NSMutableArray array];
        for (id application in (NSArray *)list) {
            NSString *identifier = TBDockApplicationIdentifier(application);
            if (!TBDockIdentifierLooksValid(identifier)) continue;
            [entries addObject:@{ @"id" : identifier,
                                  @"t" : @(TBDockApplicationLastActive(application)) }];
        }
        if (entries.count == 0) return nil;

        BOOL hasStamp = NO;
        for (NSDictionary *entry in entries) {
            if ([entry[@"t"] doubleValue] > 0.0) { hasStamp = YES; break; }
        }
        NSArray<NSDictionary *> *ordered = entries;
        if (hasStamp) {
            ordered = [entries sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                double ta = [a[@"t"] doubleValue];
                double tb = [b[@"t"] doubleValue];
                if (ta == tb) return NSOrderedSame;
                return (ta > tb) ? NSOrderedAscending : NSOrderedDescending;
            }];
        }

        NSMutableArray<NSString *> *out = [NSMutableArray array];
        for (NSDictionary *entry in ordered) {
            NSString *identifier = entry[@"id"];
            if ([out containsObject:identifier]) continue;
            [out addObject:identifier];
            if (out.count >= kTBDockRecentRawLimit) break;
        }
        if (outHasStamp) *outHasStamp = hasStamp;
        return out;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark -

@interface TBDockRecentStore ()
@property (nonatomic, strong) NSMutableArray<NSString *> *identifiers;
@property (nonatomic, assign) BOOL loaded;
// 上一次向系统要「运行中应用」的时间。20 秒节流，避免每次回桌面都问一遍。
@property (nonatomic, assign) NSTimeInterval lastSystemMerge;
@end

@implementation TBDockRecentStore

+ (instancetype)sharedStore {
    static TBDockRecentStore *store = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        store = [[TBDockRecentStore alloc] init];
    });
    return store;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _identifiers = [NSMutableArray array];
        _loaded = NO;
        _lastSystemMerge = 0;
    }
    return self;
}

- (void)loadIfNeeded {
    if (self.loaded) return;
    self.loaded = YES;
    @try {
        NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:TB_DOCK_RECENTS_PATH];
        if (![dict isKindOfClass:[NSDictionary class]]) return;
        id list = dict[@"recents"];
        if (![list isKindOfClass:[NSArray class]]) return;
        for (id item in (NSArray *)list) {
            if (![item isKindOfClass:[NSString class]]) continue;
            if (!TBDockIdentifierLooksValid(item)) continue;
            if ([self.identifiers containsObject:item]) continue;
            [self.identifiers addObject:item];
            if (self.identifiers.count >= kTBDockRecentRawLimit) break;
        }
    } @catch (__unused NSException *e) {}
}

- (void)save {
    @try {
        NSDictionary *dict = @{
            @"recents" : [self.identifiers copy] ?: @[],
            @"updated" : @((long long)time(NULL)),
            @"version" : @1,
        };
        [dict writeToFile:TB_DOCK_RECENTS_PATH atomically:YES];
    } @catch (__unused NSException *e) {}
}

- (void)recordForegroundApp:(NSString *)bundleIdentifier {
    @try {
        if (!TBDockIdentifierLooksValid(bundleIdentifier)) return;

        // 1.9.4：这里原来是「先查 LSApplicationProxy 确认装了没」，已删。
        // 原因：本方法跑在「切到前台」的通知回调（主线程）里，每切一次应用就多一次
        // LaunchServices 查询；而且调用方给的都是真实 bundle identifier，
        // 已卸载的应用由 -removeUninstalledApplications 在开机时统一清理。

        @synchronized (self) {
            [self loadIfNeeded];
            [self.identifiers removeObject:bundleIdentifier];
            [self.identifiers insertObject:bundleIdentifier atIndex:0];
            while (self.identifiers.count > kTBDockRecentRawLimit) {
                [self.identifiers removeLastObject];
            }
            [self save];
        }
    } @catch (__unused NSException *e) {}
}

// 把系统「当前在运行的应用」并进队列。20 秒节流；只看运行中的，不枚举全量应用表。
- (void)mergeSystemRecentsIfNeeded {
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (self.lastSystemMerge > 0 && now - self.lastSystemMerge < 20.0) return;
    self.lastSystemMerge = now;

    @try {
        BOOL hasStamp = NO;
        NSArray<NSString *> *system = TBDockRunningApplicationsInUseOrder(&hasStamp);
        if (system.count == 0) return;

        @synchronized (self) {
            [self loadIfNeeded];
            NSMutableArray<NSString *> *merged = [NSMutableArray array];

            if (hasStamp) {
                // 有真实激活时间：以系统顺序为准，它比我们自己的队列更接近事实。
                for (NSString *identifier in system) {
                    if ([merged containsObject:identifier]) continue;
                    [merged addObject:identifier];
                }
                for (NSString *identifier in self.identifiers) {
                    if ([merged containsObject:identifier]) continue;
                    [merged addObject:identifier];
                }
            } else {
                // 时间戳一个都没拿到：保留我们自己的顺序，把没见过的补在尾部。
                [merged addObjectsFromArray:self.identifiers];
                for (NSString *identifier in system) {
                    if ([merged containsObject:identifier]) continue;
                    [merged addObject:identifier];
                }
            }

            while (merged.count > kTBDockRecentRawLimit) [merged removeLastObject];
            BOOL changed = ![merged isEqualToArray:self.identifiers];
            self.identifiers = merged;
            if (changed) [self save];
        }
    } @catch (__unused NSException *e) {}
}

- (NSArray<NSString *> *)recentIdentifiersExcluding:(NSSet<NSString *> *)exclude {
    // 先补一次系统来源（内部 20 秒节流）。放在这里是因为所有展示路径都会经过它，
    // 包括「挂载」「回桌面」「点击图标后刷新」，不需要再额外挂定时器。
    [self mergeSystemRecentsIfNeeded];

    NSMutableArray *out = [NSMutableArray array];
    @try {
        NSInteger capacity = TBDockRecentCapacity();
        @synchronized (self) {
            [self loadIfNeeded];
            for (NSString *identifier in self.identifiers) {
                if (out.count >= (NSUInteger)capacity) break;
                if (exclude && [exclude containsObject:identifier]) continue;
                [out addObject:identifier];
            }
        }
    } @catch (__unused NSException *e) {}
    return out;
}

- (void)removeUninstalledApplications {
    @try {
        @synchronized (self) {
            [self loadIfNeeded];
            NSMutableArray *keep = [NSMutableArray array];
            for (NSString *identifier in self.identifiers) {
                id proxy = TBDockApplicationProxy(identifier);
                int installed = TBDockProxyInstalled(proxy);
                if (installed == 0) continue;   // 明确卸载了才剔除
                [keep addObject:identifier];
            }
            BOOL changed = (keep.count != self.identifiers.count);
            if (changed) {
                self.identifiers = keep;
                [self save];
            }
        }
    } @catch (__unused NSException *e) {}
}

- (void)removeAll {
    @try {
        @synchronized (self) {
            self.identifiers = [NSMutableArray array];
            self.loaded = YES;
            [self save];
        }
    } @catch (__unused NSException *e) {}
}

@end
