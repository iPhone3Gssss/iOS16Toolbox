//
//  TB5GModule.m  —  控制中心「5G」开关
//
//  点一下：把网络模式强制成 5G NR（kCTRegistrationRATSelection11）。
//  再点一下：回到自动（kCTRegistrationRATSelection7）。
//
//  说明：iOS 只暴露一个「网络模式」状态，没有真正的「4G 与 5G 同时强制」。
//  两块磁贴各自独立操作，但状态互斥 —— 开 5G 时 4G 会自动灭。
//  不同运营商/套餐对 5G 的承载方式不同（SA / NSA），11 是通用性最好的那个；
//  如果这台设备上表现是「没网」，换成 9 或 10 更匹配，改 TBRATSupport.h 里的名字即可。
//

#import <ControlCenterUIKit/CCUIToggleModule.h>
#import "../shared/TBRATSupport.h"

@interface TB5GModule : CCUIToggleModule
@end

@implementation TB5GModule {
    id _stateObserver;
}

- (instancetype)init {
    if ((self = [super init])) {
        __weak TB5GModule *weakSelf = self;
        _stateObserver = [[NSNotificationCenter defaultCenter]
            addObserverForName:TBRATStateChangedNotification
                        object:nil
                         queue:[NSOperationQueue mainQueue]
                    usingBlock:^(__unused NSNotification *note) {
                        [weakSelf refreshState];
                    }];
    }
    return self;
}

- (void)dealloc {
    if (_stateObserver) {
        [[NSNotificationCenter defaultCenter] removeObserver:_stateObserver];
        _stateObserver = nil;
    }
}

- (BOOL)isSelected {
    return [TBRATReadState() isEqualToString:TBRATModeNR];
}

- (void)setSelected:(BOOL)selected {
    if (selected) {
        if (TBRATApplyMode(TBRATModeNR)) {
            TBRATWriteState(TBRATModeNR);
        }
    } else if ([TBRATReadState() isEqualToString:TBRATModeNR]) {
        if (TBRATApplyMode(TBRATModeAuto)) {
            TBRATWriteState(TBRATModeAuto);
        }
    }
    // 让父类内部的 selected 变量与「真实结果」保持一致：
    // 下发失败时不亮，成功时才亮，不出现假状态。
    [super setSelected:[self isSelected]];
    [self refreshState];
}

- (UIImage *)iconGlyph {
    return TBRATTextGlyph(@"5G");
}

- (UIImage *)selectedIconGlyph {
    return TBRATTextGlyph(@"5G");
}

- (UIColor *)selectedColor {
    return [UIColor colorWithRed:0.37 green:0.36 blue:0.90 alpha:1.00];
}

@end
