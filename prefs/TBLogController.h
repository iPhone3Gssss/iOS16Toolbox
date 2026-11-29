//
//  TBLogController.h
//  「诊断日志」页：把各进程写下的日志汇总成一段可复制的文本
//
//  存在的意义只有一个：Safari 的补全到底有没有被接管，只靠「再去试一次」
//  是猜不出来的。这里直接把「哪个类存在 / 哪个方法被接管 / 哪个方法真的被调用」
//  摊开给用户看，还能一键复制或分享出来。
//
//  刻意用普通 UIViewController 而不是 PSListController：
//  这一页只有一个可滚动文本区域，走普通视图最省事，也不会碰上
//  Preferences 框架的渲染坑。
//

#import <UIKit/UIKit.h>

@interface TBLogController : UIViewController
@end
