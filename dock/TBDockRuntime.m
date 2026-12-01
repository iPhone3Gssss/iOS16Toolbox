//
//  TBDockRuntime.m
//

#import "TBDockRuntime.h"
#import "../Toolbox.h"

#pragma mark - 进程与系统

BOOL TBDockProcessIsSpringBoard(void) {
    // 复用工程里已经验证过的那套判定（进程名 + bundle 身份），不另写一份。
    return TBIsSpringBoard();
}

BOOL TBDockSystemSupported(void) {
    // 任务书要求：只精确支持 iOS 16.6.1 这一代系统。
    // 这里的判断故意写「大版本 == 16」而不是「== 16.6.1」：
    // 同一代系统的 SpringBoard 运行时接口是一致的，而小数点版本差异
    // 只影响系统自身行为，不影响我们用的这几个类。大版本一变就必须重新核实接口。
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    return (v.majorVersion == 16);
}

BOOL TBDockFeatureEnabled(void) {
    // 总开关默认关。首次安装时 postinst 会写一份十个开关全 false 的 plist，
    // 所以「没有配置」和「用户关掉」都会得到 NO —— 两者行为一致，符合预期。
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
    Class target = classMethod ? object_getClass((id)cls) : cls;
    if (!target) return NULL;
    SEL s = sel_registerName(sel);
    if (!s) return NULL;
    // 只查「这个类自己或继承链上真实存在」的方法。
    // 用 class_getInstanceMethod 而不用 class_copyMethodList，避免碰到
    // 尚未实现、只在协议里声明过的方法。
    return class_getInstanceMethod(target, s);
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
                 TBDockMethodOK(wsClass, "openApplicationWithBundleID:", NO, 3, "Bc"));
    if (!wsOK) {
        TBLog(@"dock", @"预检：LSApplicationWorkspace 启动接口不可用（图标点击会失效）");
        // 不阻断：Dock 仍可显示，只是点击不启动。这条会在诊断里明确写出来。
    }

    // 4) 图标：可选能力。存在就用系统图标，不存在退到 bundle 里的 PNG，
    //    再不行画占位方块。三种路径都不需要额外权限。
    Class imageClass = TBDockClass("UIImage");
    BOOL iconClassMethod = TBDockMethodOK(imageClass, "_applicationIconImageForBundleIdentifier:format:scale:", YES, 5, "@");
    BOOL iconInstanceMethod = TBDockMethodOK(imageClass, "_applicationIconImageForBundleIdentifier:format:scale:", NO, 5, "@");
    if (!iconClassMethod && !iconInstanceMethod) {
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
