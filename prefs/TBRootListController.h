//
//  TBRootListController.h
//  设置界面（PreferenceLoader 入口）
//
//  这里只做「最小化」的私有头声明：Preferences.framework 的公开头文件不在
//  SDK 里，自己声明一份比引入第三方头文件更可控，也不会因为版本差异炸掉设置。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface PSListController : UIViewController
- (NSArray *)specifiers;
- (void)reloadSpecifiers;
- (void)reload;
// PSListController 的核心加载方法：从 bundle 里按名字读 plist 并生成 specifier 数组。
// 声明它是为了在 -specifiers 里做兜底（见 TBRootListController.m）。
- (NSArray *)loadSpecifiersFromPlistName:(NSString *)name target:(id)target;
@end

@interface PSSpecifier : NSObject
+ (instancetype)preferenceSpecifierNamed:(NSString *)name
                                  target:(id)target
                                     set:(SEL)set
                                     get:(SEL)get
                                  detail:(Class)detail
                                    cell:(NSInteger)cell
                                    edit:(Class)edit;
+ (instancetype)groupSpecifierWithName:(NSString *)name;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
- (void)setTarget:(id)target;
- (id)target;
@end

@interface TBRootListController : PSListController
@end
