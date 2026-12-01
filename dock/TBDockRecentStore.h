//
//  TBDockRecentStore.h  —  最近使用应用队列（自有数据层）
//
//  只维护「我们自己的一串 bundle identifier」，不读、不写任何系统建议模型：
//  不碰 _maxSuggestions / _numberOfRecents / _recentsEnabled，
//  也不重建系统的 suggestions 集合。这正是旧实现翻车的地方。
//

#import <Foundation/Foundation.h>

// 队列落盘位置（卸载脚本会一起删掉这个文件名）
#define TB_DOCK_RECENTS_PATH @"/var/mobile/Library/Preferences/com.zengyong.ios16toolbox.dockrecents.plist"

@interface TBDockRecentStore : NSObject

+ (instancetype)sharedStore;

// 记录一次「某个应用真的到了前台」。内部去重（同 identifier 只保留最新一条）。
// 传 nil / 空串 / 不可启动标识时直接忽略。
- (void)recordForegroundApp:(NSString *)bundleIdentifier;

// 按当前容量返回最近使用列表（最多 3 条），并剔除 exclude 里已有的 identifier
// （固定 Dock 里已经有的应用不重复显示）。
- (NSArray<NSString *> *)recentIdentifiersExcluding:(NSSet<NSString *> *)exclude;

// 剔除已卸载的应用（启动时与每次刷新时调用，代价是一次 LaunchServices 查询）。
- (void)removeUninstalledApplications;

// 清空（关闭功能时可选调用，用于诊断复位）
- (void)removeAll;

@end
