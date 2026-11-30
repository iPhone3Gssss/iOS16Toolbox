//
//  TBNetworkController.m
//
//  App 联网控制页。
//
//  这一页刻意沿用和主页面完全相同的渲染路径（代码构建 specifier +
//  viewDidLoad 里 setSpecifiers:），因为那是整台设备上唯一被验证过
//  能稳定渲染的路径，不要在这里尝试新写法。
//
//  开关本身不直接调系统接口，只维护「要封锁的 App 列表」：
//    · 列表存在插件自己的偏好域 BlockedApps 数组里；
//    · 后台服务 tbnetd（自带 CommCenter 权限、root 常驻）监听同一个
//      Darwin 通知，收到就按列表写系统的网络策略。
//  这样即使策略接口不可用（比如某个小版本改了类名），界面也不会崩，
//  只是开关不产生实际效果 —— 页面底部会明确显示后台服务的状态。
//

#import "TBNetworkController.h"

#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

#define TB_DOMAIN  @"com.zengyong.ios16toolbox"
#define TB_CHANGED @"com.zengyong.ios16toolbox/changed"
#define TB_KEY_BLOCKED @"BlockedApps"
#define TB_NETD_STATUS @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.netd.plist"

typedef NS_ENUM(NSInteger, TBNCellType) {
    TBNCellGroup  = 0,
    TBNCellSwitch = 6,
    TBNCellButton = 2,
};

#pragma mark - 偏好（要封锁的 App 列表）

static NSArray<NSString *> *TBBlockedApps(void) {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    @try {
        CFStringRef domain = (__bridge CFStringRef)TB_DOMAIN;
        CFPreferencesAppSynchronize(domain);
        CFPropertyListRef raw = CFPreferencesCopyAppValue((__bridge CFStringRef)TB_KEY_BLOCKED, domain);
        if (raw) {
            id object = (__bridge_transfer id)raw;
            if ([object isKindOfClass:[NSArray class]]) {
                for (id item in (NSArray *)object) {
                    if ([item isKindOfClass:[NSString class]] && [(NSString *)item length]) {
                        [result addObject:item];
                    }
                }
            }
        }
    } @catch (__unused NSException *e) {}
    return result;
}

static void TBWriteBlockedApps(NSArray<NSString *> *list) {
    @try {
        CFStringRef domain = (__bridge CFStringRef)TB_DOMAIN;
        CFPreferencesSetAppValue((__bridge CFStringRef)TB_KEY_BLOCKED,
                                 (__bridge CFPropertyListRef)(list ?: @[]),
                                 domain);
        CFPreferencesAppSynchronize(domain);
    } @catch (__unused NSException *e) {}

    @try {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                             (__bridge CFStringRef)TB_CHANGED,
                                             NULL, NULL, true);
    } @catch (__unused NSException *e) {}
}

static void TBSetAppBlocked(NSString *bundleID, BOOL blocked) {
    if (bundleID.length == 0) return;
    NSMutableArray<NSString *> *list = [TBBlockedApps() mutableCopy];
    if (!list) list = [NSMutableArray array];

    BOOL contains = [list containsObject:bundleID];
    if (blocked && !contains) {
        [list addObject:bundleID];
        TBWriteBlockedApps(list);
    } else if (!blocked && contains) {
        [list removeObject:bundleID];
        TBWriteBlockedApps(list);
    }
}

#pragma mark - 后台服务状态

// tbnetd 每次处理完会把结果写在 status 文件里。这里读它，
// 直接告诉用户「后台服务在不在跑」，避免开关点了没反应还找不到原因。
static NSString *TBNetdStatusLine(void) {
    @try {
        NSDictionary *status = [NSDictionary dictionaryWithContentsOfFile:TB_NETD_STATUS];
        if (![status isKindOfClass:[NSDictionary class]] || status.count == 0) {
            return @"后台服务：还没有运行记录。\n"
                   @"正常安装时它会自动被 launchd 拉起；若这里一直显示这段文字，"
                   @"重启一次设备（userspace reboot 也行）即可，其它功能不受影响。";
        }

        double updated = [status[@"updated"] doubleValue];
        NSTimeInterval age = [[NSDate date] timeIntervalSince1970] - updated;
        NSInteger blocked = [status[@"blocked"] integerValue];
        BOOL ok = [status[@"ok"] boolValue];

        NSString *state = (age < 120) ? @"运行中" : @"可能已停止";
        NSString *note = status[@"note"];
        if (![note isKindOfClass:[NSString class]]) note = @"";

        // 「心跳」「已同步」只是后台服务自己的节拍，不该占用户的注意力；
        // 只有出错原因（或「N 个找不到可执行文件」这类提醒）才显示出来。
        BOOL noteIsNoise = ([note isEqualToString:@"心跳"] || [note isEqualToString:@"已同步"]);

        NSMutableString *line = [NSMutableString string];
        [line appendFormat:@"后台服务：%@ · 已封锁 %ld 个 App", state, (long)blocked];
        if (!ok) [line appendString:@" · 上次写入失败"];
        if (note.length && !noteIsNoise) [line appendFormat:@"\n%@", note];
        if (!ok && noteIsNoise) [line appendString:@"\n（网络策略没能写进内核，这个功能暂时不生效）"];
        if (age >= 120) {
            [line appendString:@"\n（超过 2 分钟没有心跳，注销一次桌面可重新拉起）"];
        }
        return line;
    } @catch (__unused NSException *e) {
        return @"后台服务：状态读取失败。";
    }
}

#pragma mark - 已安装的 App

static NSString *TBProxyString(id proxy, NSString *selectorName) {
    if (!proxy || selectorName.length == 0) return nil;
    SEL sel = NSSelectorFromString(selectorName);
    if (![proxy respondsToSelector:sel]) return nil;
    @try {
        id value = ((id (*)(id, SEL))objc_msgSend)(proxy, sel);
        if ([value isKindOfClass:[NSString class]]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}

// 目录兜底：拿不到 LSApplicationWorkspace 时直接扫容器目录。
// 设置进程对 /var/containers/Bundle/Application 有读权限。
static void TBScanContainerApps(NSMutableArray *result) {
    NSString *root = @"/var/containers/Bundle/Application";
    NSArray *subdirs = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:root error:nil];
    for (NSString *sub in subdirs) {
        NSString *dir = [root stringByAppendingPathComponent:sub];
        NSArray *items = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
        for (NSString *item in items) {
            if (![[item pathExtension] isEqualToString:@"app"]) continue;
            NSString *infoPath = [[dir stringByAppendingPathComponent:item]
                                  stringByAppendingPathComponent:@"Info.plist"];
            NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:infoPath];
            if (![info isKindOfClass:[NSDictionary class]]) continue;

            NSString *bundleID = info[@"CFBundleIdentifier"];
            if (![bundleID isKindOfClass:[NSString class]] || bundleID.length == 0) continue;
            if ([bundleID hasPrefix:@"com.apple."]) continue;

            NSString *name = info[@"CFBundleDisplayName"];
            if (![name isKindOfClass:[NSString class]] || name.length == 0) {
                name = info[@"CFBundleName"];
            }
            if (![name isKindOfClass:[NSString class]] || name.length == 0) name = bundleID;

            [result addObject:@{@"id": bundleID, @"name": name}];
        }
    }
}

static NSArray<NSDictionary *> *TBInstalledUserApps(void) {
    NSMutableArray *result = [NSMutableArray array];

    @try {
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        if (!workspaceClass) {
            NSArray *paths = @[@"/System/Library/Frameworks/MobileCoreServices.framework",
                               @"/System/Library/PrivateFrameworks/MobileCoreServices.framework"];
            for (NSString *path in paths) {
                NSBundle *bundle = [NSBundle bundleWithPath:path];
                if (bundle) [bundle load];
                if (NSClassFromString(@"LSApplicationWorkspace")) break;
            }
            workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        }

        if (workspaceClass) {
            SEL defaultSel = NSSelectorFromString(@"defaultWorkspace");
            id workspace = nil;
            if ([workspaceClass respondsToSelector:defaultSel]) {
                workspace = ((id (*)(id, SEL))objc_msgSend)(workspaceClass, defaultSel);
            }
            SEL allSel = NSSelectorFromString(@"allInstalledApplications");
            if (workspace && [workspace respondsToSelector:allSel]) {
                NSArray *all = ((id (*)(id, SEL))objc_msgSend)(workspace, allSel);
                if ([all isKindOfClass:[NSArray class]]) {
                    for (id proxy in all) {
                        NSString *type = TBProxyString(proxy, @"applicationType");
                        if (type.length && ![type isEqualToString:@"User"]) continue;

                        NSString *bundleID = TBProxyString(proxy, @"bundleIdentifier");
                        if (bundleID.length == 0) continue;
                        if ([bundleID hasPrefix:@"com.apple."]) continue;

                        NSString *name = TBProxyString(proxy, @"localizedName");
                        if (name.length == 0) name = bundleID;

                        [result addObject:@{@"id": bundleID, @"name": name}];
                    }
                }
            }
        }
    } @catch (__unused NSException *e) {}

    if (result.count == 0) {
        @try {
            TBScanContainerApps(result);
        } @catch (__unused NSException *e) {}
    }

    [result sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedStandardCompare:b[@"name"]];
    }];
    return result;
}

#pragma mark -

@interface TBNetworkController ()
- (NSArray *)tb_buildSpecifiers;
- (void)tb_applyBuiltSpecifiers;
- (PSSpecifier *)tb_group:(NSString *)title footer:(NSString *)footer;
- (PSSpecifier *)tb_switch:(NSString *)title bundleID:(NSString *)bundleID;
- (PSSpecifier *)tb_button:(NSString *)title identifier:(NSString *)identifier;
- (id)tb_getPref:(PSSpecifier *)specifier;
- (void)tb_setPref:(id)value specifier:(PSSpecifier *)specifier;
- (void)tb_allowAll;
- (void)tb_reloadApps;
- (NSString *)tb_identifierAtIndexPath:(NSIndexPath *)indexPath;
- (NSString *)tb_bundleIDForSpecifier:(id)specifier;
@end

@implementation TBNetworkController {
    NSArray *_tbBuilt;
    BOOL _tbReloading;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    @try {
        self.title = @"App 联网控制";
    } @catch (__unused NSException *e) {}

    // 与主页面完全一致的渲染路径：viewDidLoad 里 setSpecifiers: 覆盖。
    [self tb_applyBuiltSpecifiers];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 只有「一行都没有」时才重建（系统从后台回来可能把 _specifiers 清空）；
    // 有内容就不动，避免每次返回都把列表滚回顶部。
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
    } @catch (__unused NSException *e) {
        needsRebuild = YES;
    }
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
    @try {
        [super reloadSpecifiers];
    } @catch (__unused NSException *e) {}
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
                                                              cell:TBNCellGroup
                                                              edit:nil];
        if (!group) return nil;
        if (footer.length) [group setProperty:footer forKey:@"footerText"];
        return group;
    } @catch (__unused NSException *e) {
        return nil;
    }
}

- (PSSpecifier *)tb_switch:(NSString *)title bundleID:(NSString *)bundleID {
    @try {
        PSSpecifier *specifier = [PSSpecifier preferenceSpecifierNamed:title
                                                                target:self
                                                                   set:@selector(tb_setPref:specifier:)
                                                                   get:@selector(tb_getPref:)
                                                                detail:nil
                                                                  cell:TBNCellSwitch
                                                                  edit:nil];
        if (!specifier) return nil;
        // key 只作为「这一行对应哪个 App」的标识，真正的存储在 BlockedApps 数组里。
        [specifier setProperty:bundleID forKey:@"key"];
        [specifier setProperty:TB_DOMAIN forKey:@"defaults"];
        [specifier setProperty:@NO forKey:@"default"];
        [specifier setProperty:@YES forKey:@"enabled"];
        return specifier;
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
                                                                  cell:TBNCellButton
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

static void TBNAppend(NSMutableArray *array, id object) {
    if (array && object) [array addObject:object];
}

- (NSArray *)tb_buildSpecifiers {
    NSMutableArray *list = [NSMutableArray array];

    NSArray<NSDictionary *> *apps = TBInstalledUserApps();
    NSArray<NSString *> *blocked = TBBlockedApps();

    NSString *header = [NSString stringWithFormat:
        @"共 %lu 个已安装 App，已封锁 %lu 个。\n"
        @"打开某个 App 的开关 = 它既不能用 Wi-Fi，也不能用蜂窝数据（热点同理）。\n"
        @"改动约 2 秒内生效，不用注销；已经连着的旧连接要等 App 重开一次才断。",
        (unsigned long)apps.count, (unsigned long)blocked.count];
    TBNAppend(list, [self tb_group:@"App 联网控制" footer:header]);

    if (apps.count == 0) {
        TBNAppend(list, [self tb_group:@"没有读到 App 列表"
                                footer:@"这台设备上没能枚举到已安装的 App。\n"
                                       @"可点下面的「重新读取 App 列表」再试一次。"]);
    } else {
        for (NSDictionary *app in apps) {
            TBNAppend(list, [self tb_switch:app[@"name"] bundleID:app[@"id"]]);
        }
    }

    TBNAppend(list, [self tb_group:nil footer:@"只写系统内核的联网策略，不删除、不修改 App 本身，"
                                           @"也不往任何 App 里注入代码。\n"
                                           @"关掉开关、卸载插件、注销或重启后，网络权限都会恢复。"]);

    TBNAppend(list, [self tb_group:nil footer:TBNetdStatusLine()]);
    TBNAppend(list, [self tb_button:@"重新读取 App 列表" identifier:@"tb_row_reloadapps"]);
    TBNAppend(list, [self tb_button:@"全部放行（清空列表）" identifier:@"tb_row_allowall"]);

    return list;
}

#pragma mark 开关读写

- (NSString *)tb_bundleIDForSpecifier:(id)specifier {
    if (![specifier isKindOfClass:[PSSpecifier class]]) return nil;
    @try {
        id value = [specifier propertyForKey:@"key"];
        if ([value isKindOfClass:[NSString class]]) return value;
    } @catch (__unused NSException *e) {}
    return nil;
}

- (id)tb_getPref:(PSSpecifier *)specifier {
    NSString *bundleID = [self tb_bundleIDForSpecifier:specifier];
    if (bundleID.length == 0) return @NO;
    return [TBBlockedApps() containsObject:bundleID] ? @YES : @NO;
}

- (void)tb_setPref:(id)value specifier:(PSSpecifier *)specifier {
    // 参数顺序自适应：不同 Preferences 版本对 setter 的参数顺序有过差异。
    PSSpecifier *spec = nil;
    id raw = nil;
    if ([value isKindOfClass:[PSSpecifier class]]) {
        spec = value;
        raw = specifier;
    } else {
        spec = specifier;
        raw = value;
    }

    NSString *bundleID = [self tb_bundleIDForSpecifier:spec];
    if (bundleID.length == 0) return;

    BOOL on = NO;
    if ([raw isKindOfClass:[NSNumber class]]) {
        on = [(NSNumber *)raw boolValue];
    } else if ([raw isKindOfClass:[NSString class]]) {
        NSString *s = [(NSString *)raw lowercaseString];
        on = ([s isEqualToString:@"1"] || [s isEqualToString:@"yes"] || [s isEqualToString:@"true"]);
    }

    TBSetAppBlocked(bundleID, on);
}

#pragma mark 行点击

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    NSString *found = [self tb_identifierAtIndexPath:indexPath];
    if (found.length) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        if ([found isEqualToString:@"tb_row_reloadapps"]) {
            [self tb_reloadApps];
            return;
        }
        if ([found isEqualToString:@"tb_row_allowall"]) {
            [self tb_allowAll];
            return;
        }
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

// 与主页面相同的算法：分组行「既没有 key 也没有 id」，其余按顺序计数。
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

- (void)tb_allowAll {
    TBWriteBlockedApps(@[]);
    [self tb_applyBuiltSpecifiers];
}

- (void)tb_reloadApps {
    [self tb_applyBuiltSpecifiers];
}

@end
