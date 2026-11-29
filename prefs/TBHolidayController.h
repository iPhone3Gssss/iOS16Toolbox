//
//  TBHolidayController.h
//  「节假日数据」子页面：看数据、换数据源、手动获取。
//
//  为什么取数据要做在设置里（1.6.1）：
//  1.6.0 只有 tbnetd 在后台取，用户没有任何地方能看到 / 触发这件事，
//  「立即检查一次」当时其实只是让桌面重算一遍，并没有联网 ——
//  于是设置页看起来永远是「没有节假日数据」。
//  现在设置页自己也能取（设置 App 有联网权限），点一下几秒内就有结果；
//  万一设置取不到（个别精简系统会限制），还会转交后台服务再试一次。
//
//  主页面用的那几个函数（TBHolidayDataLine / TBHolidaySignature 等）也从这里导出，
//  两个页面显示的口径完全一致。
//

#import "TBRootListController.h"

@interface TBHolidayController : PSListController
@end

// 缓存文件里 days 那张表：{ "2026-01-01": @1(休息) / @0(调休上班) }
FOUNDATION_EXPORT NSDictionary *TBHolidayDayMap(void);
// 数据摘要：「2026 年 39 天 · 11-29 22:55 更新」/「还没有数据」
FOUNDATION_EXPORT NSString *TBHolidayDataLine(void);
// 当前数据源的可读名字（jsDelivr 镜像 / 自定义地址 …）
FOUNDATION_EXPORT NSString *TBHolidaySourceTitle(void);
// 未来 7 天「上不上班 / 响不响」，多行文本（footer 用）
FOUNDATION_EXPORT NSString *TBHolidayWeekTable(void);
// 数据 + 数据源的指纹：主页返回时靠它判断要不要重画
FOUNDATION_EXPORT NSString *TBHolidaySignature(void);

// 立刻联网取一次。completion 一定在主线程回调；
// ok=NO 时 message 是可读的失败原因（不会返回 nil）。
FOUNDATION_EXPORT void TBHolidayFetchNow(void (^completion)(BOOL ok, NSString *message));
