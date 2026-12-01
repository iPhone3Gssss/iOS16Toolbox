//
//  TBDockIconProvider.m
//

#import "TBDockIconProvider.h"
#import "TBDockRuntime.h"
#import "../Toolbox.h"

static NSString *const kTBIconSelector = @"_applicationIconImageForBundleIdentifier:format:scale:";

#pragma mark - 系统查询（都先校验再调用）

static id TBDockBundleURLForIdentifier(NSString *bundleIdentifier) {
    @try {
        Class proxyClass = TBDockClass("LSApplicationProxy");
        if (!proxyClass) return nil;
        if (!TBDockMethodOK(proxyClass, "applicationProxyForIdentifier:", YES, 3, "@") ||
            !TBDockMethodArgumentOK(proxyClass, "applicationProxyForIdentifier:", YES, 2, "@")) return nil;
        SEL sel = sel_registerName("applicationProxyForIdentifier:");
        id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass, sel, bundleIdentifier);
        if (!proxy) return nil;
        if (!TBDockMethodOK(object_getClass(proxy), "bundleURL", NO, 2, "@")) return nil;
        return ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("bundleURL"));
    } @catch (__unused NSException *e) {
        return nil;
    }
}

static NSString *TBDockLocalizedNameForIdentifier(NSString *bundleIdentifier) {
    @try {
        Class proxyClass = TBDockClass("LSApplicationProxy");
        if (!proxyClass) return nil;
        if (!TBDockMethodOK(proxyClass, "applicationProxyForIdentifier:", YES, 3, "@") ||
            !TBDockMethodArgumentOK(proxyClass, "applicationProxyForIdentifier:", YES, 2, "@")) return nil;
        id proxy = ((id (*)(id, SEL, id))objc_msgSend)(proxyClass,
                                                      sel_registerName("applicationProxyForIdentifier:"),
                                                      bundleIdentifier);
        if (!proxy) return nil;
        if (!TBDockMethodOK(object_getClass(proxy), "localizedName", NO, 2, "@")) return nil;
        id name = ((id (*)(id, SEL))objc_msgSend)(proxy, sel_registerName("localizedName"));
        if ([name isKindOfClass:[NSString class]] && [(NSString *)name length]) return name;
        return nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark -

@interface TBDockIconProvider ()
@property (nonatomic, strong) NSCache<NSString *, UIImage *> *cache;
// 显示名也缓存：以前每次 reloadContent 都对每个图标查一次 LSApplicationProxy，
// 4 个图标就是 8 次 LaunchServices 查询 —— 全在主线程上。
@property (nonatomic, strong) NSCache<NSString *, NSString *> *nameCache;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *launchStamps;
@property (nonatomic, assign) NSInteger iconCapability;   // -1 未探明 0 无 1 有
@property (nonatomic, assign) NSInteger lastSource;
@property (nonatomic, assign) NSInteger lastLaunchChannel; // -1 未派发 0 系统图标入口 1 LS 后台
@end

@implementation TBDockIconProvider

+ (instancetype)sharedProvider {
    static TBDockIconProvider *provider = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        provider = [[TBDockIconProvider alloc] init];
    });
    return provider;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _cache = [[NSCache alloc] init];
        _cache.countLimit = 48;
        _nameCache = [[NSCache alloc] init];
        _nameCache.countLimit = 64;
        _launchStamps = [NSMutableDictionary dictionary];
        _iconCapability = -1;
        _lastSource = 2;
        _lastLaunchChannel = -1;
    }
    return self;
}

#pragma mark 图标

- (NSInteger)lastIconSource {
    return _lastSource;
}

- (UIImage *)iconForBundleIdentifier:(NSString *)bundleIdentifier size:(CGSize)size {
    if (![bundleIdentifier isKindOfClass:[NSString class]] || bundleIdentifier.length == 0) {
        return [self placeholderForIdentifier:nil size:size];
    }

    NSString *key = [NSString stringWithFormat:@"%@|%.0f", bundleIdentifier, size.width];
    UIImage *cached = [self.cache objectForKey:key];
    if (cached) return cached;

    UIImage *image = nil;

    // 1) 系统图标接口（存在性 + 参数个数 + 返回类型已在上层校验过）
    image = [self systemIconForBundleIdentifier:bundleIdentifier];
    if (image) {
        _lastSource = 0;
    } else {
        // 2) bundle 里的 PNG（老应用仍然有效；新应用多半在 Assets.car 里，取不到也正常）
        image = [self bundleIconForBundleIdentifier:bundleIdentifier];
        if (image) {
            _lastSource = 1;
        } else {
            // 3) 占位
            image = [self placeholderForIdentifier:bundleIdentifier size:size];
            _lastSource = 2;
        }
    }

    if (image) [self.cache setObject:image forKey:key];
    return image ?: [self placeholderForIdentifier:bundleIdentifier size:size];
}

- (UIImage *)systemIconForBundleIdentifier:(NSString *)bundleIdentifier {
    if (self.iconCapability == 0) return nil;
    @try {
        Class imageClass = TBDockClass("UIImage");
        if (!imageClass) { self.iconCapability = 0; return nil; }

        // 只接受「类方法」形态：实例方法形态需要先造一个 UIImage 实例，
        // 对着空实例调图标的私有方法没有任何保证，宁可退到 PNG。
        BOOL ok = TBDockMethodOK(imageClass, kTBIconSelector.UTF8String, YES, 5, "@") &&
                  TBDockMethodArgumentOK(imageClass, kTBIconSelector.UTF8String, YES, 2, "@") &&
                  TBDockMethodArgumentOK(imageClass, kTBIconSelector.UTF8String, YES, 3, "iq") &&
                  TBDockMethodArgumentOK(imageClass, kTBIconSelector.UTF8String, YES, 4, "d");
        if (!ok) {
            if (self.iconCapability < 0) {
                self.iconCapability = 0;
                TBLog(@"dock", @"图标：系统接口不可用，退到 bundle PNG / 占位");
            }
            return nil;
        }
        self.iconCapability = 1;

        SEL sel = sel_registerName(kTBIconSelector.UTF8String);
        CGFloat scale = 3.0;
        @try { scale = [UIScreen mainScreen].scale; } @catch (__unused NSException *e) {}
        if (scale < 1.0) scale = 3.0;

        id result = ((id (*)(id, SEL, id, NSInteger, CGFloat))objc_msgSend)(imageClass, sel,
                                                                           bundleIdentifier, 0, scale);
        if (![result isKindOfClass:[UIImage class]]) return nil;
        UIImage *image = (UIImage *)result;
        if (image.size.width < 1.0 || image.size.height < 1.0) return nil;
        return image;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (UIImage *)bundleIconForBundleIdentifier:(NSString *)bundleIdentifier {
    @try {
        id urlObject = TBDockBundleURLForIdentifier(bundleIdentifier);
        if (![urlObject isKindOfClass:[NSURL class]]) return nil;
        NSString *bundlePath = [(NSURL *)urlObject path];
        if (bundlePath.length == 0) return nil;

        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                              [bundlePath stringByAppendingPathComponent:@"Info.plist"]];
        if (![info isKindOfClass:[NSDictionary class]]) info = nil;

        NSMutableArray<NSString *> *names = [NSMutableArray array];
        @try {
            id icons = info[@"CFBundleIcons"];
            if ([icons isKindOfClass:[NSDictionary class]]) {
                id primary = ((NSDictionary *)icons)[@"CFBundlePrimaryIcon"];
                if ([primary isKindOfClass:[NSDictionary class]]) {
                    id files = ((NSDictionary *)primary)[@"CFBundleIconFiles"];
                    if ([files isKindOfClass:[NSArray class]]) [names addObjectsFromArray:files];
                    id file = ((NSDictionary *)primary)[@"CFBundleIconFile"];
                    if ([file isKindOfClass:[NSString class]]) [names addObject:file];
                }
            }
            id flat = info[@"CFBundleIconFiles"];
            if ([flat isKindOfClass:[NSArray class]]) [names addObjectsFromArray:flat];
            id single = info[@"CFBundleIconFile"];
            if ([single isKindOfClass:[NSString class]]) [names addObject:single];
        } @catch (__unused NSException *e) {}

        // 从后往前试：Info.plist 里越靠后的通常是越大的图
        NSMutableArray<NSString *> *candidates = [NSMutableArray array];
        for (NSString *name in [names reverseObjectEnumerator]) {
            if (![name isKindOfClass:[NSString class]] || name.length == 0) continue;
            if ([name hasSuffix:@".png"]) {
                [candidates addObject:name];
            } else {
                [candidates addObject:[name stringByAppendingString:@"@3x.png"]];
                [candidates addObject:[name stringByAppendingString:@"@2x.png"]];
                [candidates addObject:[name stringByAppendingString:@".png"]];
            }
            if (candidates.count > 12) break;
        }
        if (candidates.count == 0) {
            [candidates addObjectsFromArray:@[ @"AppIcon60x60@3x.png", @"AppIcon60x60@2x.png",
                                               @"Icon-60@3x.png", @"Icon@3x.png", @"Icon.png" ]];
        }

        NSString *container = [bundlePath lastPathComponent];
        for (NSString *name in candidates) {
            NSArray<NSString *> *paths = @[
                [bundlePath stringByAppendingPathComponent:name],
                [[bundlePath stringByAppendingPathComponent:container] stringByAppendingPathComponent:name],
            ];
            for (NSString *path in paths) {
                UIImage *image = [UIImage imageWithContentsOfFile:path];
                if (image && image.size.width >= 1.0) return image;
            }
        }
        return nil;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

// 占位图：圆角方块 + 首字母。绝不返回 nil —— 界面不允许出现空槽位。
- (UIImage *)placeholderForIdentifier:(NSString *)bundleIdentifier size:(CGSize)size {
    CGFloat side = 60.0;
    if (size.width >= 1.0) side = MIN(MAX(size.width, 16.0), 160.0);
    CGSize canvas = CGSizeMake(side, side);
    @try {
        UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
        format.opaque = NO;
        UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:canvas format:format];

        // 颜色由 identifier 决定，稳定不跳变
        NSUInteger hash = bundleIdentifier.length ? [bundleIdentifier hash] : 0;
        CGFloat hue = (CGFloat)(hash % 360) / 360.0;
        UIColor *fill = [UIColor colorWithHue:hue saturation:0.45 brightness:0.78 alpha:1.0];

        NSString *letter = @"?";
        NSString *name = [self displayNameForBundleIdentifier:bundleIdentifier];
        if (name.length) letter = [[name substringToIndex:1] uppercaseString];

        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
            UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, canvas.width, canvas.height)
                                                               cornerRadius:canvas.width * 0.2237];
            [fill setFill];
            [path fill];

            NSDictionary *attrs = @{
                NSFontAttributeName : [UIFont systemFontOfSize:canvas.width * 0.46 weight:UIFontWeightSemibold],
                NSForegroundColorAttributeName : [UIColor whiteColor],
            };
            CGSize textSize = [letter sizeWithAttributes:attrs];
            [letter drawAtPoint:CGPointMake((canvas.width - textSize.width) / 2.0,
                                            (canvas.height - textSize.height) / 2.0)
                 withAttributes:attrs];
        }];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

#pragma mark 名称

- (NSString *)displayNameForBundleIdentifier:(NSString *)bundleIdentifier {
    if (![bundleIdentifier isKindOfClass:[NSString class]] || bundleIdentifier.length == 0) return @"";

    NSString *cached = [self.nameCache objectForKey:bundleIdentifier];
    if (cached.length) return cached;

    NSString *resolved = TBDockLocalizedNameForIdentifier(bundleIdentifier);
    if (!resolved.length) {
        // 退一步读 bundle 的 Info.plist
        @try {
            id urlObject = TBDockBundleURLForIdentifier(bundleIdentifier);
            if ([urlObject isKindOfClass:[NSURL class]]) {
                NSString *path = [[(NSURL *)urlObject path] stringByAppendingPathComponent:@"Info.plist"];
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:path];
                if ([info isKindOfClass:[NSDictionary class]]) {
                    id display = info[@"CFBundleDisplayName"];
                    if ([display isKindOfClass:[NSString class]] && [(NSString *)display length]) {
                        resolved = display;
                    } else {
                        id bundleName = info[@"CFBundleName"];
                        if ([bundleName isKindOfClass:[NSString class]] && [(NSString *)bundleName length]) {
                            resolved = bundleName;
                        }
                    }
                }
            }
        } @catch (__unused NSException *e) {}
    }

    if (!resolved.length) {
        NSArray *parts = [bundleIdentifier componentsSeparatedByString:@"."];
        NSString *tail = parts.lastObject;
        resolved = tail.length ? tail : bundleIdentifier;
    }

    if (resolved.length) [self.nameCache setObject:resolved forKey:bundleIdentifier];
    return resolved ?: @"";
}

#pragma mark 启动

// ★ 1.9.4 重写。1.9.3 真机日志（iOS 16.6.1 / iPhone14,2）暴露了两件事：
//   ① 点击图标后桌面冻结十几秒 —— 主线程上同步调 -openApplicationWithBundleID:，
//      走的是 LaunchServices 的同步 XPC，SpringBoard 会被它整个卡住；
//   ② 卡完返回 NO，应用根本没起来 —— SpringBoard 不是普通用户进程，
//      这个接口在这里被限流/拒绝。
//   结论：主线程绝不碰 LS；启动必须走 SpringBoard 自己的图标点击入口。

// 兜底通道专用后台队列。串行，避免连点时同时压进来一堆 LS 调用。
static dispatch_queue_t TBDockLaunchQueue(void) {
    static dispatch_queue_t queue = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("com.zengyong.ios16toolbox.dock.launch", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

// 把图标交给 SBIconController 的「点击入口」。
//   -iconTapped: 是 SBIconView 的 tap 手势最终落到的方法；
//   个别系统版本上这个入口叫 -launchIcon:，两个都试，签名不对就跳过。
// 两个都只接受 void / BOOL 返回；其它形态一律不调用。
static BOOL TBDockDispatchIconToController(id controller, id icon) {
    Class cls = object_getClass(controller);
    const char *selectors[] = { "iconTapped:", "launchIcon:" };
    for (size_t i = 0; i < sizeof(selectors) / sizeof(selectors[0]); i++) {
        const char *name = selectors[i];
        if (!TBDockMethodOK(cls, name, NO, 3, "vBc")) continue;
        if (!TBDockMethodArgumentOK(cls, name, NO, 2, "@")) continue;

        // 绝不从一个不确定的寄存器里读垃圾当作成功/失败。
        NSString *encoding = TBDockTypeEncoding(cls, name, NO);
        char ret = encoding.length ? [encoding characterAtIndex:0] : 'v';
        SEL sel = sel_registerName(name);
        if (ret == 'B' || ret == 'c') {
            ((BOOL (*)(id, SEL, id))objc_msgSend)(controller, sel, icon);
            return YES;
        }
        if (ret == 'v') {
            ((void (*)(id, SEL, id))objc_msgSend)(controller, sel, icon);
            return YES;
        }
    }
    return NO;
}

// 从图标模型里取某个应用的 SBIcon。两种常见签名都试，取不到就不启动。
static id TBDockApplicationIconForIdentifier(id model, NSString *bundleIdentifier) {
    Class cls = object_getClass(model);
    const char *plain = "applicationIconForBundleIdentifier:";
    if (TBDockMethodOK(cls, plain, NO, 3, "@") &&
        TBDockMethodArgumentOK(cls, plain, NO, 2, "@")) {
        id icon = ((id (*)(id, SEL, id))objc_msgSend)(model, sel_registerName(plain), bundleIdentifier);
        if (icon) return icon;
    }
    const char *withFlag = "applicationIconForBundleIdentifier:createIfNecessary:";
    if (TBDockMethodOK(cls, withFlag, NO, 4, "@") &&
        TBDockMethodArgumentOK(cls, withFlag, NO, 2, "@") &&
        TBDockMethodArgumentOK(cls, withFlag, NO, 3, "Bc")) {
        id icon = ((id (*)(id, SEL, id, BOOL))objc_msgSend)(model, sel_registerName(withFlag),
                                                           bundleIdentifier, YES);
        if (icon) return icon;
    }
    return nil;
}

// 一次性探测：把 SBIconController 上和「启动」相关的方法名写进日志。
// 只在原生启动入口不可用时记一次，用于下一轮精确修正方法名。
// 注意：这里列举的是**单个类**的方法表，不是全类表扫描，且整进程只做一次。
static void TBDockLogLaunchCandidates(void) {
    static BOOL logged = NO;
    if (logged) return;
    logged = YES;
    @try {
        Class cls = TBDockClass("SBIconController");
        if (!cls) {
            TBLog(@"dock", @"启动探测：SBIconController 不存在，只能用后台 LaunchServices");
            return;
        }
        unsigned int count = 0;
        Method *methods = class_copyMethodList(cls, &count);
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (unsigned int i = 0; methods && i < count && names.count < 40; i++) {
            NSString *name = NSStringFromSelector(method_getName(methods[i]));
            if (!name.length) continue;
            if ([name rangeOfString:@"aunch"].location == NSNotFound &&
                [name rangeOfString:@"apped"].location == NSNotFound &&
                [name rangeOfString:@"pen"].location == NSNotFound) continue;
            [names addObject:name];
        }
        if (methods) free(methods);
        TBLog(@"dock", @"启动探测：SBIconController 含 launch/tapped/open 的方法 %lu 个：%@",
              (unsigned long)names.count, [names componentsJoinedByString:@", "]);
    } @catch (__unused NSException *e) {}
}

// 路径①：系统自己的图标点击入口。
//   SBIconController +sharedInstance → -iconModel → -applicationIconForBundleIdentifier:
//   → -iconTapped:（SBIconView 的 tap 手势最终就落到这里）
// 全程本地对象调用，不含同步 XPC，所以既快又不会卡桌面。
static BOOL TBDockLaunchViaIconController(NSString *bundleIdentifier) {
    @try {
        Class controllerClass = TBDockClass("SBIconController");
        if (!controllerClass) return NO;
        if (!TBDockMethodOK(controllerClass, "sharedInstance", YES, 2, "@")) return NO;
        id controller = ((id (*)(id, SEL))objc_msgSend)(controllerClass, sel_registerName("sharedInstance"));
        if (!controller) return NO;

        Class instanceClass = object_getClass(controller);
        if (!TBDockMethodOK(instanceClass, "iconModel", NO, 2, "@")) return NO;
        id model = ((id (*)(id, SEL))objc_msgSend)(controller, sel_registerName("iconModel"));
        if (!model) return NO;

        Class modelClass = object_getClass(model);
        if (!modelClass) return NO;
        id icon = TBDockApplicationIconForIdentifier(model, bundleIdentifier);
        if (!icon) return NO;

        return TBDockDispatchIconToController(controller, icon);
    } @catch (__unused NSException *e) {
        return NO;
    }
}

// 路径②：LaunchServices。**只允许在 TBDockLaunchQueue 上调用**，主线程一律不许进来。
static BOOL TBDockLaunchViaWorkspace(NSString *bundleIdentifier) {
    @try {
        Class wsClass = TBDockClass("LSApplicationWorkspace");
        if (!wsClass) return NO;
        if (!TBDockMethodOK(wsClass, "defaultWorkspace", YES, 2, "@")) return NO;
        if (!TBDockMethodOK(wsClass, "openApplicationWithBundleID:", NO, 3, "Bcv")) return NO;
        if (!TBDockMethodArgumentOK(wsClass, "openApplicationWithBundleID:", NO, 2, "@")) return NO;

        id workspace = ((id (*)(id, SEL))objc_msgSend)(wsClass, sel_registerName("defaultWorkspace"));
        if (!workspace) return NO;

        SEL openSel = sel_registerName("openApplicationWithBundleID:");
        NSString *encoding = TBDockTypeEncoding(object_getClass(workspace),
                                                "openApplicationWithBundleID:", NO);
        char ret = encoding.length ? [encoding characterAtIndex:0] : 'v';
        if (ret == 'B' || ret == 'c') {
            return ((BOOL (*)(id, SEL, id))objc_msgSend)(workspace, openSel, bundleIdentifier);
        }
        if (ret != 'v') return NO;
        ((void (*)(id, SEL, id))objc_msgSend)(workspace, openSel, bundleIdentifier);
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

- (BOOL)launchBundleIdentifier:(NSString *)bundleIdentifier {
    if (![bundleIdentifier isKindOfClass:[NSString class]] || bundleIdentifier.length == 0) return NO;

    // 1 秒内同一个应用只派发一次：防连点、防递归派发。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSNumber *stamp = self.launchStamps[bundleIdentifier];
    if (stamp && now - stamp.doubleValue < 1.0) return NO;

    if (self.launchStamps.count > 32) [self.launchStamps removeAllObjects];
    self.launchStamps[bundleIdentifier] = @(now);

    // ① 主线程只走这一条：纯本地调用，毫秒级返回，不阻塞桌面。
    if (TBDockLaunchViaIconController(bundleIdentifier)) {
        _lastLaunchChannel = 0;
        return YES;
    }

    // ② 原生入口不可用 → 把 LS 丢到后台，主线程立刻返回。
    //    返回 YES 的语义是「已派发」，不是「已确认启动成功」—— 后台结果不回传 UI。
    TBDockLogLaunchCandidates();
    _lastLaunchChannel = 1;
    dispatch_async(TBDockLaunchQueue(), ^{
        @autoreleasepool {
            BOOL dispatched = TBDockLaunchViaWorkspace(bundleIdentifier);
            TBLogThrottled(@"dock", @"launch-async", 5.0,
                           @"后台启动通道 %@：%@", bundleIdentifier,
                           dispatched ? @"已派发" : @"接口不可用");
        }
    });
    return YES;
}

#pragma mark 诊断

- (NSString *)capabilitySummary {
    NSString *icon = @"未探明";
    if (self.iconCapability == 1) icon = @"系统接口";
    else if (self.iconCapability == 0) icon = @"bundle/占位";
    NSString *source = @"占位";
    if (self.lastSource == 0) source = @"系统接口";
    else if (self.lastSource == 1) source = @"bundle PNG";
    NSString *launch = @"未派发";
    if (self.lastLaunchChannel == 0) launch = @"系统图标入口";
    else if (self.lastLaunchChannel == 1) launch = @"LaunchServices 后台";
    return [NSString stringWithFormat:@"图标能力=%@ 最近一次来源=%@ 启动通道=%@",
            icon, source, launch];
}

@end
