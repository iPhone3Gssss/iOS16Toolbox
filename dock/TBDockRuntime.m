//
//  TBDockRuntime.m
//

#import "TBDockRuntime.h"
#import "../Toolbox.h"
#import <stdlib.h>
#import <string.h>

#pragma mark - 进程与系统

BOOL TBDockProcessIsSpringBoard(void) {
    // 复用工程里已经验证过的那套判定（进程名 + bundle 身份），不另写一份。
    return TBIsSpringBoard();
}

BOOL TBDockSystemSupported(void) {
    // 当前只对目标设备实测版本开放。其他 iOS 16 小版本也不自动放行，
    // 避免把未经验证的 SpringBoard 私有运行时差异带入生产环境。
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    return (v.majorVersion == 16 && v.minorVersion == 6 && v.patchVersion == 1);
}

BOOL TBDockFeatureEnabled(void) {
    // 总开关默认关。首次安装时 postinst 会写一份全 false 的 plist，
    // 所以「没有配置」和「用户关掉」都会得到 NO —— 两者行为一致，符合预期。
    //
    // ★ 1.9.6：与「系统自带 iPad Dock」互斥。那套一旦生效，Dock 由系统自己
    //   管理，我们再画一条胶囊就重叠了 —— 所以它开着时这里一律返回 NO。
    //   所有挂载路径都会问这个函数，在这里判一次即可，不需要在别处再补。
    if (TBool(kSystemFloatingDock)) return NO;
    return TBool(kFloatingDock);
}

NSInteger TBDockRecentCapacity(void) {
    NSInteger n = TBInteger(kFloatingDockRecents, 3);
    if (n < 1) n = 1;
    if (n > 3) n = 3;
    return n;
}

#pragma mark - 运行时接口校验

Class TBDockClass(const char *name) {
    if (!name || !*name) return Nil;
    return objc_getClass(name);
}

static Method TBDockLookupMethod(Class cls, const char *sel, BOOL classMethod) {
    if (!cls || !sel) return NULL;
    SEL s = sel_registerName(sel);
    if (!s) return NULL;
    // 类方法必须用 class_getClassMethod；实例方法用 class_getInstanceMethod。
    // 不扫描全类方法表，也不使用未实现的协议声明。
    return classMethod ? class_getClassMethod(cls, s)
                       : class_getInstanceMethod(cls, s);
}

BOOL TBDockMethodArgumentOK(Class cls, const char *sel, BOOL classMethod,
                            unsigned int index, const char *allowedTypes) {
    @try {
        Method method = TBDockLookupMethod(cls, sel, classMethod);
        if (!method || !allowedTypes || !*allowedTypes) return NO;
        if (index >= method_getNumberOfArguments(method)) return NO;

        char *ownedType = method_copyArgumentType(method, index);
        if (!ownedType) return NO;
        const char *type = ownedType;
        // 跳过 Objective-C type qualifier（如 const/in/out），只比较 ABI 类型码。
        while (*type && strchr("rnNoORV", *type)) type++;
        char actual = *type;
        BOOL allowed = NO;
        for (const char *p = allowedTypes; *p; p++) {
            if (*p == actual) { allowed = YES; break; }
        }
        free(ownedType);
        return allowed;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

NSString *TBDockTypeEncoding(Class cls, const char *sel, BOOL classMethod) {
    @try {
        Method m = TBDockLookupMethod(cls, sel, classMethod);
        if (!m) return nil;
        const char *enc = method_getTypeEncoding(m);
        if (!enc) return nil;
        return [NSString stringWithUTF8String:enc];
    } @catch (__unused NSException *e) {
        return nil;
    }
}

BOOL TBDockMethodOK(Class cls, const char *sel, BOOL classMethod,
                    NSInteger argc, const char *allowedReturns) {
    @try {
        Method m = TBDockLookupMethod(cls, sel, classMethod);
        if (!m) return NO;

        if (argc > 0 && method_getNumberOfArguments(m) != (unsigned int)argc) return NO;

        if (allowedReturns && *allowedReturns) {
            const char *enc = method_getTypeEncoding(m);
            if (!enc || !*enc) return NO;
            char ret = enc[0];
            // 结构体 / 数组 / 联合体返回一律不接受：它们的 ABI 与标量、对象都不同，
            // 而我们没有做逐字段核实的能力。
            if (ret == '{' || ret == '[' || ret == '(' || ret == '^') return NO;
            BOOL allowed = NO;
            for (const char *p = allowedReturns; *p; p++) {
                if (*p == ret) { allowed = YES; break; }
            }
            if (!allowed) return NO;
        }
        return YES;
    } @catch (__unused NSException *e) {
        return NO;
    }
}

#pragma mark - 预检

BOOL TBDockPreflight(void) {
    BOOL ok = YES;

    // 1) 挂载锚点：系统的普通 Dock 视图。我们只在它「挂到窗口」时挂自己的视图，
    //    不 hook 它的任何布局方法。
    Class dockClass = TBDockClass("SBDockView");
    if (!dockClass) {
        TBLog(@"dock", @"预检失败：SBDockView 不存在，功能不启用");
        return NO;
    }

    // 2) 只读读取固定 Dock 里的图标：SBIconView + -icon。
    Class iconViewClass = TBDockClass("SBIconView");
    BOOL iconViewOK = (iconViewClass &&
                       TBDockMethodOK(iconViewClass, "icon", NO, 2, "@"));
    if (!iconViewOK) {
        // 没有它就读不到用户当前固定的应用；此时若仍然接管 Dock，
        // 用户会「丢掉原有 Dock」，所以这一项是必需项。
        TBLog(@"dock", @"预检失败：SBIconView/-icon 不可用，功能不启用");
        ok = NO;
    }

    // 3) 启动应用：LaunchServices。SpringBoard 自身就有这个能力，不需要额外权限。
    Class wsClass = TBDockClass("LSApplicationWorkspace");
    BOOL wsOK = (wsClass &&
                 TBDockMethodOK(wsClass, "defaultWorkspace", YES, 2, "@") &&
                 TBDockMethodOK(wsClass, "openApplicationWithBundleID:", NO, 3, "Bcv") &&
                 TBDockMethodArgumentOK(wsClass, "openApplicationWithBundleID:", NO, 2, "@"));
    if (!wsOK) {
        TBLog(@"dock", @"预检失败：LSApplicationWorkspace 启动接口或参数 ABI 不匹配；不接管原生 Dock");
        ok = NO;
    }

    // 4) 图标：可选能力。存在就用系统图标，不存在退到 bundle 里的 PNG，
    //    再不行画占位方块。三种路径都不需要额外权限。
    Class imageClass = TBDockClass("UIImage");
    BOOL iconClassMethod = TBDockMethodOK(imageClass, "_applicationIconImageForBundleIdentifier:format:scale:", YES, 5, "@") &&
                          TBDockMethodArgumentOK(imageClass, "_applicationIconImageForBundleIdentifier:format:scale:", YES, 2, "@") &&
                          TBDockMethodArgumentOK(imageClass, "_applicationIconImageForBundleIdentifier:format:scale:", YES, 3, "iq") &&
                          TBDockMethodArgumentOK(imageClass, "_applicationIconImageForBundleIdentifier:format:scale:", YES, 4, "d");
    // 本实现只调用已核验的类方法形态；实例方法形态即使存在也不使用。
    BOOL iconInstanceMethod = NO;
    if (!iconClassMethod) {
        TBLog(@"dock", @"预检：系统图标接口不可用，将退到 bundle PNG / 占位图标");
    }

    TBLog(@"dock", @"预检完成：Dock=%@ 图标读取=%@ 启动=%@ 系统图标=%@/%@",
          dockClass ? @"有" : @"无",
          iconViewOK ? @"有" : @"无",
          wsOK ? @"有" : @"无",
          iconClassMethod ? @"类方法" : @"-",
          iconInstanceMethod ? @"实例方法" : @"-");

    return ok;
}
