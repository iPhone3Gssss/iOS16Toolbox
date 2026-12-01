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
    // 桌面自身不该出现在「最近使用」里
    if ([identifier isEqualToString:@"com.apple.springboard"]) return NO;
    return YES;
}

#pragma mark -

@interface TBDockRecentStore ()
@property (nonatomic, strong) NSMutableArray<NSString *> *identifiers;
@property (nonatomic, assign) BOOL loaded;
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

        // 存在性未知时不能凭猜测入列：能查到代理就查一次，查不到（接口不可用）才放行。
        id proxy = TBDockApplicationProxy(bundleIdentifier);
        if (proxy) {
            int installed = TBDockProxyInstalled(proxy);
            if (installed == 0) return;               // 明确没装 → 不记录
        }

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

- (NSArray<NSString *> *)recentIdentifiersExcluding:(NSSet<NSString *> *)exclude {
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
