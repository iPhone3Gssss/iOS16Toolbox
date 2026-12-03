//
//  Tweak.m  —  注入入口
//
//  用 constructor 代替 Logos 的 %ctor：dylib 被 ellekit dlopen 进来时立即执行，
//  按进程只安装自己需要的那一组 hook，不做任何多余动作。
//

#import "Toolbox.h"

__attribute__((constructor))
static void TBInitialize(void) {
    @autoreleasepool {
        @try {
            TBStartObservingPreferences();
        } @catch (__unused NSException *e) {}

        @try {
            if (TBIsSpringBoard()) {
                TBIInstallSpringBoardHooks();
                // 1.10.0：让控制中心扫到我们的 4G / 5G / VPN 模块。
                TBCCInstallHooks();
                // 1.5.0：工作日（含调休）闹钟。只在桌面里跑 —— 只有它自带
                // com.apple.private.mobiletimerd 权限，能安全地开关系统闹钟。
                TBWorkdayStart();
            } else if (TBIsPreferences()) {
                // 1.0.9 起：设置进程**总是**挂这个过滤 hook，不再用
                // 「启动时开关是否打开」做前置条件。
                //
                // 原因：开关是在设置里拨的，而设置进程早就启动了 ——
                // 按旧逻辑这次启动时开关还是关的，hook 根本没装，
                // 于是「打开开关后关于本机仍然显示未知部件」。
                //
                // 现在 hook 一定在，是否真的过滤由回调里实时读开关决定：
                // 开关关着时就是一次原样返回，不改任何东西。
                TBIInstallPreferencesHooks();

                // 1.10.0：设置 → 控制中心 的「更多控制」列表也来自同一个仓库，
                // 这个进程里同样要放开目录与白名单，模块才会出现在可添加列表里。
                TBCCInstallHooks();
            } else if (TBIsClockApp()) {
                // 1.6.0：时钟里的「工作日（含调休）」重复选项。
                // 只改 UITableView 的数据源方法，不碰布局与生命周期。
                TBIInstallClockHooks();
            } else if (TBIsSafari()) {
                TBIInstallSafariHooks();
            }
        } @catch (__unused NSException *e) {}
    }
}
