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
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *launchStamps;
@property (nonatomic, assign) NSInteger iconCapability;   // -1 未探明 0 无 1 有
@property (nonatomic, assign) NSInteger lastSource;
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
        _launchStamps = [NSMutableDictionary dictionary];
        _iconCapability = -1;
        _lastSource = 2;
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

    NSString *name = TBDockLocalizedNameForIdentifier(bundleIdentifier);
    if (name.length) return name;

    // 退一步读 bundle 的 Info.plist
    @try {
        id urlObject = TBDockBundleURLForIdentifier(bundleIdentifier);
        if ([urlObject isKindOfClass:[NSURL class]]) {
            NSString *path = [[(NSURL *)urlObject path] stringByAppendingPathComponent:@"Info.plist"];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:path];
            if ([info isKindOfClass:[NSDictionary class]]) {
                id display = info[@"CFBundleDisplayName"];
                if ([display isKindOfClass:[NSString class]] && [(NSString *)display length]) return display;
                id bundleName = info[@"CFBundleName"];
                if ([bundleName isKindOfClass:[NSString class]] && [(NSString *)bundleName length]) return bundleName;
            }
        }
    } @catch (__unused NSException *e) {}

    NSArray *parts = [bundleIdentifier componentsSeparatedByString:@"."];
    NSString *tail = parts.lastObject;
    return tail.length ? tail : bundleIdentifier;
}

#pragma mark 启动

- (BOOL)launchBundleIdentifier:(NSString *)bundleIdentifier {
    if (![bundleIdentifier isKindOfClass:[NSString class]] || bundleIdentifier.length == 0) return NO;

    // 1 秒内同一个应用只派发一次：防连点、防递归派发。
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    NSNumber *stamp = self.launchStamps[bundleIdentifier];
    if (stamp && now - stamp.doubleValue < 1.0) return NO;

    @try {
        Class wsClass = TBDockClass("LSApplicationWorkspace");
        if (!wsClass) return NO;
        if (!TBDockMethodOK(wsClass, "defaultWorkspace", YES, 2, "@")) return NO;
        if (!TBDockMethodOK(wsClass, "openApplicationWithBundleID:", NO, 3, "Bcv") ||
            !TBDockMethodArgumentOK(wsClass, "openApplicationWithBundleID:", NO, 2, "@")) return NO;

        id workspace = ((id (*)(id, SEL))objc_msgSend)(wsClass, sel_registerName("defaultWorkspace"));
        if (!workspace) return NO;

        SEL openSel = sel_registerName("openApplicationWithBundleID:");

        // 返回类型可能是 BOOL / char，也可能是 void（不同系统版本不一致）。
        // 只有确认是标量返回值时才去读返回值，否则按「调用即视为已派发」处理，
        // 绝不从一个不确定的寄存器里读垃圾当作成功/失败。
        NSString *encoding = TBDockTypeEncoding(object_getClass(workspace),
                                                "openApplicationWithBundleID:", NO);
        char ret = encoding.length ? [encoding characterAtIndex:0] : 'v';
        BOOL ok = YES;
        if (ret == 'B' || ret == 'c') {
            ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(workspace, openSel, bundleIdentifier);
        } else {
            ((void (*)(id, SEL, id))objc_msgSend)(workspace, openSel, bundleIdentifier);
        }

        if (self.launchStamps.count > 32) [self.launchStamps removeAllObjects];
        self.launchStamps[bundleIdentifier] = @(now);

        if (!ok) TBLogThrottled(@"dock", @"launch-fail", 5.0, @"启动返回 NO：%@", bundleIdentifier);
        return ok;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

#pragma mark 诊断

- (NSString *)capabilitySummary {
    NSString *icon = @"未探明";
    if (self.iconCapability == 1) icon = @"系统接口";
    else if (self.iconCapability == 0) icon = @"bundle/占位";
    NSString *source = @"占位";
    if (self.lastSource == 0) source = @"系统接口";
    else if (self.lastSource == 1) source = @"bundle PNG";
    return [NSString stringWithFormat:@"图标能力=%@ 最近一次来源=%@", icon, source];
}

@end
