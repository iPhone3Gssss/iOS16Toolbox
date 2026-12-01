//
//  TBDockRuntime.h  —  悬浮 Dock 的运行环境闸门与运行时接口校验
//
//  这一层只做「只读判断」，不创建任何视图、不安装任何 hook、不改系统状态。
//  设计原则（对应任务书 2.1 / 5）：
//    · 所有私有接口在调用前都要过 TBDockMethodOK：类/方法存在、参数个数、
//      返回类型首字符三项全部对上才允许调用；对不上就当作「这台机器没有这个能力」，
//      功能整体关掉，保持系统原样。
//    · 绝不用「先装上看会不会安全模式」来试错。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>

// SpringBoard 进程判定（不用进程名硬匹配扩展名，见实现说明）
FOUNDATION_EXPORT BOOL TBDockProcessIsSpringBoard(void);

// 目标系统：只允许 iOS 16.6.1。其他版本一律不启用（宁可没有功能，也不猜）。
FOUNDATION_EXPORT BOOL TBDockSystemSupported(void);

// 总开关（刷新频率低，调用方自己缓存）
FOUNDATION_EXPORT BOOL TBDockFeatureEnabled(void);

// 最近应用数量：1~3，默认 3。读到非法值一律回落 3。
FOUNDATION_EXPORT NSInteger TBDockRecentCapacity(void);

FOUNDATION_EXPORT Class TBDockClass(const char *name);

// 方法校验。
//   classMethod : YES 表示查类方法
//   argc        : 含 self 与 _cmd 的参数个数；<=0 表示不校验
//   allowedReturns : 允许的返回类型首字符集合，例如 "@" 或 "Bc"
// 返回 YES 才允许按对应的函数指针原型去调用。
FOUNDATION_EXPORT BOOL TBDockMethodOK(Class cls, const char *sel, BOOL classMethod,
                                      NSInteger argc, const char *allowedReturns);

// 校验显式参数的类型首字符（index 以 self=0、_cmd=1 计数）。
// 例如 index=2 / allowedTypes="@" 表示第一个显式参数必须是对象。
FOUNDATION_EXPORT BOOL TBDockMethodArgumentOK(Class cls, const char *sel, BOOL classMethod,
                                              unsigned int index, const char *allowedTypes);

// 取编码字符串，仅用于日志（失败返回 nil）。不参与任何逻辑判断。
FOUNDATION_EXPORT NSString *TBDockTypeEncoding(Class cls, const char *sel, BOOL classMethod);

// 一次性的接口预检：把所有要用的接口逐项过一遍，结果写进诊断日志。
// 返回 YES 表示必需项齐全；任何必需项缺失都返回 NO。
FOUNDATION_EXPORT BOOL TBDockPreflight(void);
