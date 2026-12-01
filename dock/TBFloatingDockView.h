//
//  TBFloatingDockView.h  —  独立显示层
//
//  完全自绘的悬浮 Dock：底板 + 固定应用区 + 分隔线 + 最近应用区。
//  它不认识 SBFloatingDock* / suggestions 的任何模型或视图，
//  也不读写系统 Dock 的私有 ivar。
//
//  布局铁律（对应任务书 3.3）：
//    · -layoutSubviews 只做纯计算 + 设置**自有子视图**的 frame，幂等；
//    · 不在布局回调里创建/销毁视图、不读偏好、不发通知、不再触发布局。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface TBFloatingDockView : UIView

// 固定 Dock 里的应用（只读快照，顺序与系统一致）
@property (nonatomic, copy) NSArray<NSString *> *fixedIdentifiers;
// 最近使用（最多 3 条，已剔除固定区里的应用）
@property (nonatomic, copy) NSArray<NSString *> *recentIdentifiers;
// 点按某个图标
@property (nonatomic, copy) void (^tapHandler)(NSString *bundleIdentifier);

// 数据变化后调用：重建图标按钮。绝不在 layoutSubviews 里调用。
- (void)reloadContent;

// 只读几何快照，给诊断日志用（不改任何状态）
- (NSDictionary<NSString *, id> *)geometrySnapshot;

// 挂载前调用：确认底板、按钮和 hitTest 链均可用。必须在主线程。
- (BOOL)validateInteractiveGeometry;

@end
