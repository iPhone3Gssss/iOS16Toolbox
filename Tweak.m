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
        // 这一行是整个诊断体系的起点：日志里能看到哪个进程被注入了。
        // 如果「诊断日志」里连 Safari 这一行都没有，说明 Safari 进程根本没加载插件，
        // 那么钩什么都不可能生效 —— 先解决注入问题，不要再猜方法名。
        @try {
            TBLog(@"init", @"插件已注入：%@ · iOS %@", TBProcessName(),
                  [[UIDevice currentDevice] systemVersion]);
        } @catch (__unused NSException *e) {}

        @try {
            TBStartObservingPreferences();
        } @catch (__unused NSException *e) {}

        @try {
            if (TBIsSpringBoard()) {
                TBIInstallSpringBoardHooks();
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
