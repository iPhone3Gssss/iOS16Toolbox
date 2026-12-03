//
//  HooksCC.m  —  让系统认「/var/jb/Library/ControlCenter/Bundles」里的第三方模块
//
//  为什么需要这一层：
//    iOS 16 控制中心的模块清单由 ControlCenterServices 的 CCSModuleRepository 枚举，
//    它只扫系统目录（SSV 封条，rootless 根本写不进去），并且只放行白名单里的模块。
//    SDK 里 CCSModuleRepository 的实例变量可直接印证这一点：
//        _directoryURLs、_allowedModuleIdentifiers、_ignoreAllowedList
//
//  所以只需要两处：
//    1. +[CCSModuleRepository _defaultModuleDirectories] 追加我们的目录；
//    2. -[CCSModuleRepository _queue_updateAllModuleMetadata] 在跑之前把
//       _ignoreAllowedList 置 YES（只写这一个 BOOL 变量，不碰任何数组）。
//  这两条与 opa334/CCSupport 的做法一致（它是 iOS 11–16 上第三方 CC 模块的通行方案）。
//
//  红线：
//    · 只装这两个方法，类或方法或变量不存在就整体跳过；
//    · 不删改任何系统的模块元数据，只是让仓库多扫一个目录；
//    · 出错最多是「我们的模块不出现」，不会影响系统自带模块。
//

#import "Toolbox.h"

#import <Foundation/Foundation.h>
#import <objc/runtime.h>

#pragma mark - 第三方模块目录

// rootless：/var/jb/Library/ControlCenter/Bundles
// 非 rootless 时退回 /Library/ControlCenter/Bundles（跟着包装到哪儿走）
static NSString *TBCCModulesDirectory(void) {
    NSFileManager *manager = [NSFileManager defaultManager];

    NSArray<NSString *> *candidates = @[
        @"/var/jb/Library/ControlCenter/Bundles",
        @"/Library/ControlCenter/Bundles"
    ];

    for (NSString *path in candidates) {
        BOOL isDirectory = NO;
        if ([manager fileExistsAtPath:path isDirectory:&isDirectory] && isDirectory) {
            return path;
        }
    }

    // 都还不存在时，按 rootless 路径返回：目录由 dpkg 安装时创建。
    return candidates.firstObject;
}

#pragma mark - 追加目录

static NSArray *(*tb_orig_defaultModuleDirectories)(id, SEL);

static NSArray *tb_defaultModuleDirectories(id self, SEL _cmd) {
    NSArray *original = tb_orig_defaultModuleDirectories
        ? tb_orig_defaultModuleDirectories(self, _cmd) : nil;

    @try {
        NSString *path = TBCCModulesDirectory();
        if (path.length == 0) return original;

        NSURL *url = [NSURL fileURLWithPath:path isDirectory:YES];
        if (!url) return original;

        // ★ 只有原本就是一个非空数组时才追加。
        //   原值为 nil 说明系统自己没取到目录，这时如果返回「只有我们的目录」，
        //   会把系统自带的模块目录全部挤掉 —— 控制中心会整块空白。
        //   宁可不生效，也不能改坏。
        if (![original isKindOfClass:[NSArray class]] || original.count == 0) {
            return original;
        }
        if ([original containsObject:url]) return original;

        return [original arrayByAddingObject:url];
    } @catch (__unused NSException *e) {
        return original;
    }
}

#pragma mark - 绕过白名单

// 只写 _ignoreAllowedList 这一个 BOOL 实例变量。
// 装 hook 之前已经校验过它存在、且类型是 BOOL/char，避免按错误宽度写坏内存。
static void tb_setIgnoreAllowedList(id self) {
    if (!self) return;

    Ivar ivar = class_getInstanceVariable(object_getClass(self), "_ignoreAllowedList");
    if (!ivar) return;

    const char *type = ivar_getTypeEncoding(ivar);
    if (!type) return;
    // 'c' = char（BOOL 在 64 位上就是 signed char）、'C' = unsigned char、'B' = C++ bool
    // 三种都是一字节，写 BOOL 不会越界；其他类型一律不碰。
    if (type[0] != 'c' && type[0] != 'C' && type[0] != 'B') return;

    void *base = (__bridge void *)self;
    if (!base) return;

    *(BOOL *)((uint8_t *)base + ivar_getOffset(ivar)) = YES;
}

static void (*tb_orig_updateAllModuleMetadata)(id, SEL);
static void tb_updateAllModuleMetadata(id self, SEL _cmd) {
    tb_setIgnoreAllowedList(self);
    if (tb_orig_updateAllModuleMetadata) tb_orig_updateAllModuleMetadata(self, _cmd);
}

#pragma mark - 安装

void TBCCInstallHooks(void) {
    @try {
        Class repository = objc_getClass("CCSModuleRepository");
        if (!repository) return;

        // 1) 追加模块目录。iOS 16 上它是类方法；万一某个版本挪成实例方法，
        //    再按实例方法试一次（同一个 selector 只会被装上其中一个）。
        BOOL directoryInstalled =
            TBInstallHook(repository, "_defaultModuleDirectories", 2,
                          (IMP)tb_defaultModuleDirectories,
                          (IMP *)&tb_orig_defaultModuleDirectories,
                          YES);
        if (!directoryInstalled) {
            TBInstallHook(repository, "_defaultModuleDirectories", 2,
                          (IMP)tb_defaultModuleDirectories,
                          (IMP *)&tb_orig_defaultModuleDirectories,
                          NO);
        }

        // 2) 绕过白名单（实例方法）。iOS 12 起是 _queue_ 那个，老系统是另一个。
        BOOL installed =
            TBInstallHook(repository, "_queue_updateAllModuleMetadata", 2,
                          (IMP)tb_updateAllModuleMetadata,
                          (IMP *)&tb_orig_updateAllModuleMetadata,
                          NO);
        if (!installed) {
            TBInstallHook(repository, "_updateAllModuleMetadata", 2,
                          (IMP)tb_updateAllModuleMetadata,
                          (IMP *)&tb_orig_updateAllModuleMetadata,
                          NO);
        }
    } @catch (__unused NSException *e) {
    }
}
