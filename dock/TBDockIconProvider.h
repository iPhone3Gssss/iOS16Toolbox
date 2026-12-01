//
//  TBDockIconProvider.h  —  图标与启动适配层
//
//  只做三件事：取图标、取显示名、启动应用。
//  不搬运、不复用系统现存的 SBIconView，也不改它们的 frame。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface TBDockIconProvider : NSObject

+ (instancetype)sharedProvider;

// 图标：按 size 取（内部有缓存，缓存键包含 bundle identifier）。
// 取不到时返回占位图，绝不返回 nil。
- (UIImage *)iconForBundleIdentifier:(NSString *)bundleIdentifier size:(CGSize)size;

// 显示名：取不到就返回 bundle identifier 的最后一段。
- (NSString *)displayNameForBundleIdentifier:(NSString *)bundleIdentifier;

// 启动：返回 YES 表示「已派发」，不代表已确认启动成功（后台兜底通道不回传结果）。
// 失败返回 NO。绝不阻塞主线程；同一应用 1 秒内只派发一次。
- (BOOL)launchBundleIdentifier:(NSString *)bundleIdentifier;

// 诊断用：当前生效的图标来源（0=系统接口 1=bundle PNG 2=占位）
- (NSInteger)lastIconSource;
- (NSString *)capabilitySummary;

@end
