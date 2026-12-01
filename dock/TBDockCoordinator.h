//
//  TBDockCoordinator.h  —  生命周期与状态协调
//
//  对外只有三个入口：
//    · TBFloatingDockStart()           —— SpringBoard 启动时调用一次
//    · TBFloatingDockDockViewAttached() —— 系统 Dock 挂到窗口时调用（复用既有 hook）
//    · TBFloatingDockPreferencesChanged() —— 开关变更
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

FOUNDATION_EXPORT void TBFloatingDockStart(void);
FOUNDATION_EXPORT void TBFloatingDockDockViewAttached(UIView *dockView);
FOUNDATION_EXPORT void TBFloatingDockPreferencesChanged(void);
