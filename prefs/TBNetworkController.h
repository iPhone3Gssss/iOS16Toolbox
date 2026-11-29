//
//  TBNetworkController.h
//  「App 联网控制」子页面（国行「无线数据」那种按 App 断网）
//
//  界面只是开关，真正写系统策略的是后台服务 tbnetd ——
//  因为写策略要求进程自带 CommCenter 权限，而设置 App 没有。
//

#import "TBRootListController.h"

@interface TBNetworkController : PSListController
@end
