//
//  TBRATSupport.h  —  4G / 5G 两个控制中心模块共用的底层代码
//
//  为什么用 dlsym 而不是直接链接：
//    _CTServerConnectionSetRATSelection 是 CoreTelephony 的私有符号。
//    直接链接的话，万一某个系统版本没有它，模块 bundle 会**加载失败**；
//    用 dlsym 找不到就返回 NO，模块照常加载、只是不动作。
//
//  符号来源（已核对本机 iPhoneOS16.5.sdk 的 CoreTelephony.tbd）：
//    导出 _CTServerConnectionCreate、_CTServerConnectionSetRATSelection，
//    以及 kCTRegistrationRATSelection0…14 常量。
//    取值含义取自开源实现 NetworkManagerReborn 的 CCNetworkManager.h：
//      6 = LTE、7 = 自动、9 = 5G SA、10 = 5G NSA、11 = 5G NR
//    这里只用 6 / 7 / 11 三个，且不持久化 —— 重启后系统自己会回到自动。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>

#pragma mark - 模式

static NSString *const TBRATModeAuto = @"auto";
static NSString *const TBRATModeLTE  = @"lte";
static NSString *const TBRATModeNR   = @"nr";

// 两个模块是两个独立 bundle（各一个二进制），但都跑在 SpringBoard 进程里。
// 用一个挂在 UIApplication 上的关联对象共享「当前被强制成什么模式」，
// 这样 4G 和 5G 两块磁贴的亮/灭永远一致，且不落盘、卸载时不需要清理。
static const void *TBRATStateKey = &TBRATStateKey;

static NSString *const TBRATStateChangedNotification =
    @"com.zengyong.ios16toolbox.rat.statechanged";

#pragma mark - CoreTelephony

typedef void *(*TBRATCreateFn)(CFAllocatorRef, void *, void *);
typedef void *(*TBRATSetFn)(void *, CFStringRef, void *);

static void TBRATNoopCallback(void) {}

static void *gTBRATHandle = NULL;
static void *gTBRATConnection = NULL;
static TBRATSetFn gTBRATSetFn = NULL;
static BOOL gTBRATInited = NO;

static void *TBRATCTHandle(void) {
    if (!gTBRATHandle) {
        gTBRATHandle = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony",
                              RTLD_LAZY);
    }
    return gTBRATHandle;
}

// 取 kCTRegistrationRATSelectionN 这类导出常量（它们本身是 CFStringRef 变量，要解引用）
static CFStringRef TBRATConstant(const char *name) {
    void *handle = TBRATCTHandle();
    if (!handle || !name) return NULL;
    CFStringRef *slot = (CFStringRef *)dlsym(handle, name);
    if (!slot || !*slot) return NULL;
    return *slot;
}

// 建立一次连接并缓存；之后只读缓存，不重复 dlopen。
static BOOL TBRATPrepare(void) {
    if (gTBRATInited) return (gTBRATConnection != NULL && gTBRATSetFn != NULL);
    gTBRATInited = YES;

    void *handle = TBRATCTHandle();
    if (!handle) return NO;

    TBRATCreateFn createFn = (TBRATCreateFn)dlsym(handle, "_CTServerConnectionCreate");
    gTBRATSetFn = (TBRATSetFn)dlsym(handle, "_CTServerConnectionSetRATSelection");
    if (!createFn || !gTBRATSetFn) return NO;

    gTBRATConnection = createFn(kCFAllocatorDefault, (void *)TBRATNoopCallback, NULL);
    return (gTBRATConnection != NULL);
}

// 返回是否真的下发成功（接口缺失、常量缺失都返回 NO，调用方据此不改状态）
static BOOL TBRATApplyMode(NSString *mode) {
    if (mode.length == 0) return NO;

    const char *name = NULL;
    if ([mode isEqualToString:TBRATModeLTE]) {
        name = "kCTRegistrationRATSelection6";
    } else if ([mode isEqualToString:TBRATModeNR]) {
        name = "kCTRegistrationRATSelection11";
    } else if ([mode isEqualToString:TBRATModeAuto]) {
        name = "kCTRegistrationRATSelection7";
    } else {
        return NO;
    }

    if (!TBRATPrepare()) return NO;

    CFStringRef value = TBRATConstant(name);
    if (!value) return NO;

    // 与开源实现一致的调用形式：第三个参数传 NULL
    gTBRATSetFn(gTBRATConnection, value, NULL);
    return YES;
}

#pragma mark - 共享状态

static NSString *TBRATReadState(void) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app) return TBRATModeAuto;
    id value = objc_getAssociatedObject(app, TBRATStateKey);
    return [value isKindOfClass:[NSString class]] ? (NSString *)value : TBRATModeAuto;
}

static void TBRATWriteState(NSString *mode) {
    UIApplication *app = [UIApplication sharedApplication];
    if (!app || mode.length == 0) return;
    objc_setAssociatedObject(app, TBRATStateKey, mode, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [[NSNotificationCenter defaultCenter] postNotificationName:TBRATStateChangedNotification
                                                        object:nil];
}

#pragma mark - 磁贴文字图标

// 控制中心没有现成的「4G / 5G」图标，用系统字体画一张。
// 画布 70×70 与 NetworkManagerReborn 一致（那是它真机验证过的尺寸）。
// 文字画成白色：即使系统不按模板图着色，落在深色磁贴上也依然看得见。
static UIImage *TBRATTextGlyph(NSString *text) {
    if (text.length == 0) return nil;

    CGSize canvas = CGSizeMake(70.0, 70.0);
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:canvas];

    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *context) {
        NSMutableParagraphStyle *paragraph = [[NSMutableParagraphStyle alloc] init];
        paragraph.alignment = NSTextAlignmentCenter;

        NSDictionary *attributes = @{
            NSFontAttributeName: [UIFont systemFontOfSize:20.0 weight:UIFontWeightSemibold],
            NSForegroundColorAttributeName: [UIColor whiteColor],
            NSParagraphStyleAttributeName: paragraph
        };

        CGSize textSize = [text sizeWithAttributes:attributes];
        CGRect rect = CGRectMake(0.0,
                                 (canvas.height - textSize.height) / 2.0,
                                 canvas.width,
                                 textSize.height);
        [text drawInRect:rect withAttributes:attributes];
    }];
}
