//
//  TB4GModule.m  —  控制中心「4G」开关
//
//  点一下：把网络模式强制成 LTE（kCTRegistrationRATSelection6）。
//  再点一下：回到自动（kCTRegistrationRATSelection7）。
//
//  与「5G」是两块独立磁贴，但网络模式本身只有一种，
//  所以状态通过 TBRATSupport.h 里的共享对象互斥：开一个，另一个自动灭。
//

#import <ControlCenterUIKit/CCUIToggleModule.h>
#import "../shared/TBRATSupport.h"

@interface TB4GModule : CCUIToggleModule
@end

@implementation TB4GModule {
    id _stateObserver;
}

- (instancetype)init {
    if ((self = [super init])) {
        __weak TB4GModule *weakSelf = self;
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
    return [TBRATReadState() isEqualToString:TBRATModeLTE];
}

- (void)setSelected:(BOOL)selected {
    if (selected) {
        // 下发成功才改状态；接口缺失时磁贴保持原样，不假装成功。
        if (TBRATApplyMode(TBRATModeLTE)) {
            TBRATWriteState(TBRATModeLTE);
        }
    } else if ([TBRATReadState() isEqualToString:TBRATModeLTE]) {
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
    return TBRATTextGlyph(@"4G");
}

- (UIImage *)selectedIconGlyph {
    return TBRATTextGlyph(@"4G");
}

- (UIColor *)selectedColor {
    return [UIColor colorWithRed:0.00 green:0.48 blue:1.00 alpha:1.00];
}

@end
