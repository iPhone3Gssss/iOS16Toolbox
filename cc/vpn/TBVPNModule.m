//
//  TBVPNModule.m  —  控制中心「VPN」开关
//
//  依据（本机 iPhoneOS16.5.sdk 的
//  System/Library/PreferenceBundles/VPNPreferences.bundle/VPNPreferences.tbd）：
//  该 bundle 导出 VPNController / VPNConnectionStore / VPNConnection / VPNToggleCell，
//  也就是「设置 → VPN」那一页背后的实现类。开源实现 BetterCCVPN 用的就是这套：
//    · 取 -specifiers 里 cellType == 1 的行（真机上每一行真实 VPN 都是 1）
//    · -getPersonalConnectionStateForSpecifier: 取连接状态
//    · -changeActiveVPN: + -setPersonalVPNActive:specifier: 真正建立/断开
//
//  安全策略：
//    · dlopen 与实例化都放在 @try 里，且只尝试一次；失败就当「不可用」，
//      磁贴保持熄灭，点一下退化成打开设置的 VPN 页，不会崩、不会假装成功。
//    · 这个方法名在别的系统版本上万一变了，respondsToSelector 会挡住。
//

#import <ControlCenterUIKit/CCUIToggleModule.h>
#import <objc/runtime.h>
#import <dlfcn.h>

// 只为拿到编译期能用的方法签名，真正的类来自 VPNPreferences.bundle。
@interface TBVPNControllerStub : NSObject
- (NSArray *)specifiers;
- (id)getPersonalConnectionStateForSpecifier:(id)specifier;
- (void)setPersonalVPNActive:(BOOL)active specifier:(id)specifier;
- (void)changeActiveVPN:(id)specifier;
@end

@interface TBVPNSpecifierStub : NSObject
- (NSInteger)cellType;
@end

static NSString *const TBVPNBundleBinaryPath =
    @"/System/Library/PreferenceBundles/VPNPreferences.bundle/VPNPreferences";

// 「设置 → VPN」里真实 VPN 行的 cellType
static const NSInteger TBVPNCellTypeLinkList = 1;

@interface TBVPNModule : CCUIToggleModule
@end

@implementation TBVPNModule {
    TBVPNControllerStub *_controller;
    BOOL _loadTried;
}

#pragma mark - 懒加载面板类

- (TBVPNControllerStub *)tb_controller {
    if (_controller) return _controller;
    if (_loadTried) return nil;
    _loadTried = YES;

    @try {
        void *handle = dlopen(TBVPNBundleBinaryPath.fileSystemRepresentation, RTLD_LAZY);
        if (!handle) return nil;

        Class cls = NSClassFromString(@"VPNController");
        if (!cls) return nil;

        id instance = [[cls alloc] init];
        if (!instance) return nil;
        if (![instance respondsToSelector:@selector(specifiers)]) return nil;

        _controller = (TBVPNControllerStub *)instance;
    } @catch (__unused NSException *e) {
        _controller = nil;
    }
    return _controller;
}

#pragma mark - 取 VPN 行

- (NSArray *)tb_entries {
    TBVPNControllerStub *controller = [self tb_controller];
    if (!controller) return @[];

    NSArray *all = nil;
    @try {
        all = [controller specifiers];
    } @catch (__unused NSException *e) {
        return @[];
    }
    if (![all isKindOfClass:[NSArray class]]) return @[];

    NSMutableArray *entries = [NSMutableArray array];
    for (id item in all) {
        @try {
            if (![item respondsToSelector:@selector(cellType)]) continue;
            if ([(TBVPNSpecifierStub *)item cellType] != TBVPNCellTypeLinkList) continue;
            [entries addObject:item];
        } @catch (__unused NSException *e) {
            continue;
        }
    }
    return entries;
}

#pragma mark - 状态

- (BOOL)isSelected {
    TBVPNControllerStub *controller = [self tb_controller];
    if (!controller ||
        ![controller respondsToSelector:@selector(getPersonalConnectionStateForSpecifier:)]) {
        return NO;
    }

    for (id specifier in [self tb_entries]) {
        @try {
            id state = [controller getPersonalConnectionStateForSpecifier:specifier];
            if ([state respondsToSelector:@selector(boolValue)] && [state boolValue]) {
                return YES;
            }
        } @catch (__unused NSException *e) {
            continue;
        }
    }
    return NO;
}

- (void)setSelected:(BOOL)selected {
    TBVPNControllerStub *controller = [self tb_controller];
    NSArray *entries = [self tb_entries];

    if (!controller || entries.count == 0) {
        // 面板类不可用时的兜底：点「开」就跳到设置的 VPN 页，至少不是死按钮。
        if (selected) {
            NSURL *url = [NSURL URLWithString:@"App-Prefs:root=VPN"];
            if (url) {
                [[UIApplication sharedApplication] openURL:url
                                                   options:@{}
                                         completionHandler:nil];
            }
        }
        // 没能真正切换，磁贴保持熄灭，不假装已连上。
        [super setSelected:NO];
        [self refreshState];
        return;
    }

    @try {
        if (selected) {
            // 选一个已配置的（默认第一个），先标记选中，再真正发起连接。
            id target = entries.firstObject;
            if ([controller respondsToSelector:@selector(changeActiveVPN:)]) {
                [controller changeActiveVPN:target];
            }
            if ([controller respondsToSelector:@selector(setPersonalVPNActive:specifier:)]) {
                [controller setPersonalVPNActive:YES specifier:target];
            }
        } else if ([controller respondsToSelector:@selector(setPersonalVPNActive:specifier:)]) {
            // 不知道当前连的是哪一条，就逐条下发断开；不匹配的会自己忽略。
            for (id specifier in entries) {
                [controller setPersonalVPNActive:NO specifier:specifier];
            }
        }
    } @catch (__unused NSException *e) {
    }

    // 连接是异步的，此刻读实时状态一定是「还没连上」，会把刚点亮的磁贴又按灭。
    // 所以这里跟随用户意图；下次打开控制中心时 isSelected 会读到真实连接状态。
    [super setSelected:selected];
    [self refreshState];
}

#pragma mark - 图标

- (UIImage *)iconGlyph {
    UIImageSymbolConfiguration *configuration =
        [UIImageSymbolConfiguration configurationWithPointSize:26.0
                                                        weight:UIImageSymbolWeightMedium];
    UIImage *image = [UIImage systemImageNamed:@"lock.shield.fill"
                             withConfiguration:configuration];
    if (!image) image = [UIImage systemImageNamed:@"lock.shield" withConfiguration:configuration];
    if (!image) image = [UIImage systemImageNamed:@"shield" withConfiguration:configuration];
    if (!image) image = [UIImage systemImageNamed:@"lock.fill" withConfiguration:configuration];
    return image;
}

- (UIImage *)selectedIconGlyph {
    return [self iconGlyph];
}

- (UIColor *)selectedColor {
    return [UIColor colorWithRed:0.20 green:0.78 blue:0.35 alpha:1.00];
}

@end
