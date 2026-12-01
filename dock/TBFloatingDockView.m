//
//  TBFloatingDockView.m
//

#import "TBFloatingDockView.h"
#import "TBDockIconProvider.h"
#import "../Toolbox.h"
#import <string.h>

#pragma mark - 图标按钮

// 只用 UIControl 子类，不用 SBIconView：
// 系统的图标视图带手势、徽标、标签、菜单等一整套机制，借过来就等于把它的生命周期
// 也一起接管了，得不偿失。
@interface TBDockIconButton : UIControl
@property (nonatomic, copy) NSString *bundleIdentifier;
@property (nonatomic, strong) UIImageView *imageView;
@end

@implementation TBDockIconButton

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _imageView = [[UIImageView alloc] initWithFrame:self.bounds];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.userInteractionEnabled = NO;
        _imageView.clipsToBounds = YES;
        [self addSubview:_imageView];
    }
    return self;
}

- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    @try {
        self.alpha = highlighted ? 0.55 : 1.0;
    } @catch (__unused NSException *e) {}
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.imageView.frame = self.bounds;
    CGFloat side = MIN(self.bounds.size.width, self.bounds.size.height);
    self.imageView.layer.cornerRadius = side * 0.2237;   // 接近系统图标的圆角比例
    if (@available(iOS 13.0, *)) {
        self.imageView.layer.cornerCurve = kCACornerCurveContinuous;
    }
}

@end

#pragma mark - 布局参数

typedef struct {
    CGFloat iconSide;
    CGFloat gap;
    CGFloat hPad;
    CGFloat vPad;
    CGFloat separatorExtra;   // 分隔线带来的额外宽度（含两侧留白）
    CGFloat contentWidth;
    CGFloat pillWidth;
    CGFloat pillHeight;
} TBDockMetrics;

#define TB_DOCK_OUTER_MARGIN   8.0
#define TB_DOCK_ICON_MAX      56.0
#define TB_DOCK_ICON_MIN      38.0
#define TB_DOCK_SEPARATOR_W    1.0
#define TB_DOCK_SEPARATOR_PAD  6.0

// 纯函数：同样的输入永远得到同样的结果（幂等布局的前提）
static TBDockMetrics TBDockComputeMetrics(CGFloat boundsWidth, CGFloat boundsHeight,
                                          NSUInteger fixedCount, NSUInteger recentCount) {
    TBDockMetrics m;
    memset(&m, 0, sizeof(m));

    NSUInteger total = fixedCount + recentCount;
    if (total == 0) return m;

    CGFloat avail = boundsWidth - 2.0 * TB_DOCK_OUTER_MARGIN;
    if (avail < 40.0) avail = MAX(boundsWidth, 40.0);

    BOOL needSeparator = (fixedCount > 0 && recentCount > 0);
    m.separatorExtra = needSeparator ? (TB_DOCK_SEPARATOR_W + 2.0 * TB_DOCK_SEPARATOR_PAD) : 0.0;

    CGFloat icon = TB_DOCK_ICON_MAX;
    CGFloat gap = 0.0;
    CGFloat hPad = 0.0;
    CGFloat content = 0.0;

    for (; icon >= TB_DOCK_ICON_MIN; icon -= 1.0) {
        gap = MAX(4.0, round(icon * 0.20));
        hPad = MAX(8.0, round(icon * 0.16));
        content = 2.0 * hPad + (CGFloat)total * icon
                + (CGFloat)(total - 1) * gap + m.separatorExtra;
        if (content <= avail) break;
    }
    if (icon < TB_DOCK_ICON_MIN) {
        // 已经压到最小图标尺寸还放不下：交给自有滚动容器，绝不压缩系统 Dock。
        icon = TB_DOCK_ICON_MIN;
        gap = MAX(4.0, round(icon * 0.20));
        hPad = MAX(8.0, round(icon * 0.16));
        content = 2.0 * hPad + (CGFloat)total * icon
                + (CGFloat)(total - 1) * gap + m.separatorExtra;
    }

    m.iconSide = icon;
    m.gap = gap;
    m.hPad = hPad;
    // 1.9.5：上下留白从「0.16×图标」改成「0.30×图标、封顶 15」。
    // 原来 7 个图标时胶囊只有 58 高，比系统 Dock（108）薄一半，看着像一条细带子。
    // 封顶 15 是为了不和下面的 maxHeight 等比缩放打架：
    // 4 图标时图标 56 + 15×2 = 86，正好等于上限，不会被缩回去。
    m.vPad = MIN(MAX(11.0, round(icon * 0.45)), 19.0);
    m.contentWidth = content;
    m.pillWidth = MIN(content, avail);
    m.pillHeight = icon + 2.0 * m.vPad;

    // 高度不能超过容器（Dock 区域通常够，但模态/缩放态下会变小）
    CGFloat maxHeight = boundsHeight - 2.0;
    if (maxHeight > 20.0 && m.pillHeight > maxHeight) {
        CGFloat scale = maxHeight / m.pillHeight;
        m.iconSide *= scale;
        m.vPad *= scale;
        m.hPad *= scale;
        m.gap *= scale;
        m.pillHeight = maxHeight;
        m.contentWidth = 2.0 * m.hPad + (CGFloat)total * m.iconSide
                       + (CGFloat)(total - 1) * m.gap + m.separatorExtra;
        m.pillWidth = MIN(m.contentWidth, avail);
    }
    return m;
}

#pragma mark - 视图

@interface TBFloatingDockView ()
@property (nonatomic, strong) UIVisualEffectView *pillView;
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIView *separatorView;
@property (nonatomic, strong) NSMutableArray<TBDockIconButton *> *iconButtons;
@property (nonatomic, copy) NSArray<NSString *> *builtIdentifiers;
@property (nonatomic, assign) BOOL needsContentRebuild;
// 清洗后真正会画出来的数量（布局与诊断用，避免"数组 3 条、按钮 2 个"错位）
@property (nonatomic, assign) NSUInteger effectiveFixedCount;
@property (nonatomic, assign) NSUInteger effectiveRecentCount;
@end

@implementation TBFloatingDockView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self tb_setup];
    }
    return self;
}

- (void)tb_setup {
    self.backgroundColor = [UIColor clearColor];
    self.opaque = NO;
    self.clipsToBounds = NO;

    _iconButtons = [NSMutableArray array];
    _builtIdentifiers = @[];

    // 底板：毛玻璃胶囊。iPad 的 Dock 就是这种形态。
    @try {
        UIBlurEffect *effect = [UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThinMaterialDark];
        _pillView = [[UIVisualEffectView alloc] initWithEffect:effect];
        _pillView.userInteractionEnabled = NO;
        _pillView.clipsToBounds = YES;
        _pillView.layer.borderWidth = 0.5;
        _pillView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.16].CGColor;
        [self addSubview:_pillView];
    } @catch (__unused NSException *e) {
        _pillView = nil;
        self.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.28];
    }

    _scrollView = [[UIScrollView alloc] initWithFrame:self.bounds];
    _scrollView.backgroundColor = [UIColor clearColor];
    _scrollView.showsHorizontalScrollIndicator = NO;
    _scrollView.showsVerticalScrollIndicator = NO;
    _scrollView.scrollEnabled = NO;              // 只有真的放不下时才打开
    _scrollView.bounces = NO;
    _scrollView.clipsToBounds = YES;
    _scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self addSubview:_scrollView];

    _separatorView = [[UIView alloc] initWithFrame:CGRectZero];
    _separatorView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.28];
    _separatorView.userInteractionEnabled = NO;
    [_scrollView addSubview:_separatorView];

    // 根视图只覆盖底部受限 Dock band；pointInside/hitTest 再将胶囊外触摸
    // 完整穿透给 SpringBoard。胶囊内部由 scrollView / icon button 处理。
    self.userInteractionEnabled = YES;
}

#pragma mark 数据

- (void)setFixedIdentifiers:(NSArray<NSString *> *)fixedIdentifiers {
    _fixedIdentifiers = [fixedIdentifiers copy] ?: @[];
    self.needsContentRebuild = YES;
}

- (void)setRecentIdentifiers:(NSArray<NSString *> *)recentIdentifiers {
    _recentIdentifiers = [recentIdentifiers copy] ?: @[];
    self.needsContentRebuild = YES;
}

- (void)reloadContent {
    @try {
        NSMutableArray<NSString *> *all = [NSMutableArray array];
        if ([self.fixedIdentifiers isKindOfClass:[NSArray class]]) {
            [all addObjectsFromArray:self.fixedIdentifiers];
        }
        if ([self.recentIdentifiers isKindOfClass:[NSArray class]]) {
            [all addObjectsFromArray:self.recentIdentifiers];
        }

        if ([all isEqualToArray:self.builtIdentifiers] && self.iconButtons.count > 0) {
            self.needsContentRebuild = NO;
            return;
        }

        for (TBDockIconButton *button in self.iconButtons) {
            [button removeFromSuperview];
        }
        [self.iconButtons removeAllObjects];

        TBDockIconProvider *provider = [TBDockIconProvider sharedProvider];
        CGSize nominal = CGSizeMake(TB_DOCK_ICON_MAX, TB_DOCK_ICON_MAX);

        NSUInteger fixedRawCount = self.fixedIdentifiers.count;

        for (NSString *identifier in all) {
            if (![identifier isKindOfClass:[NSString class]] || identifier.length == 0) continue;

            TBDockIconButton *button = [[TBDockIconButton alloc] initWithFrame:CGRectMake(0, 0, nominal.width, nominal.height)];
            button.bundleIdentifier = identifier;
            button.imageView.image = [provider iconForBundleIdentifier:identifier size:nominal];
            button.accessibilityLabel = [provider displayNameForBundleIdentifier:identifier];
            button.isAccessibilityElement = YES;
            button.accessibilityTraits = UIAccessibilityTraitButton;
            button.accessibilityIdentifier = identifier;
            [button addTarget:self action:@selector(tb_iconTapped:) forControlEvents:UIControlEventTouchUpInside];
            [self.scrollView addSubview:button];
            [self.iconButtons addObject:button];
        }

        // 分界只能有一个来源：固定区条数。且必须满足 fixed + recent == 实际按钮数，
        // 否则分隔线会画在两段之间以外的地方（"数组 3 条、按钮 2 个"那类错位）。
        NSUInteger drawn = self.iconButtons.count;
        NSUInteger fixedDrawn = MIN(fixedRawCount, drawn);
        self.effectiveFixedCount = fixedDrawn;
        self.effectiveRecentCount = drawn - fixedDrawn;

        self.builtIdentifiers = all;
        self.needsContentRebuild = NO;
        [self setNeedsLayout];
    } @catch (__unused NSException *e) {}
}

- (void)tb_iconTapped:(TBDockIconButton *)sender {
    NSString *identifier = sender.bundleIdentifier;
    if (identifier.length == 0) return;
    void (^handler)(NSString *) = self.tapHandler;
    if (!handler) return;
    @try {
        handler(identifier);
    } @catch (__unused NSException *e) {}
}

#pragma mark 触摸命中（胶囊外必须穿透）

- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || self.alpha < 0.01 || !self.userInteractionEnabled) return NO;
    if (!self.pillView || self.pillView.hidden || CGRectIsEmpty(self.pillView.frame)) return NO;
    // 只接受可见胶囊内部的触摸。根视图自身即使处于透明区域，也不会吞掉桌面手势。
    return CGRectContainsPoint(self.pillView.frame, point);
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (![self pointInside:point withEvent:event]) return nil;

    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit || hit == self || hit == self.pillView) {
        // 胶囊内部空白交给自有滚动容器（仅在内容溢出时可横向滚动）。
        return self.scrollView;
    }
    return hit;
}

#pragma mark 布局（纯计算）

- (void)layoutSubviews {
    [super layoutSubviews];

    CGFloat width = self.bounds.size.width;
    CGFloat height = self.bounds.size.height;
    if (width < 1.0 || height < 1.0) return;

    NSUInteger fixedCount = self.effectiveFixedCount;
    NSUInteger recentCount = self.effectiveRecentCount;
    TBDockMetrics m = TBDockComputeMetrics(width, height, fixedCount, recentCount);

    if (m.iconSide <= 0.0 || self.iconButtons.count == 0) {
        self.pillView.frame = CGRectZero;
        self.pillView.hidden = YES;
        self.separatorView.hidden = YES;
        return;
    }
    self.pillView.hidden = NO;

    CGFloat pillX = round((width - m.pillWidth) / 2.0);
    CGFloat pillY = round((height - m.pillHeight) / 2.0);
    CGRect pillRect = CGRectMake(pillX, pillY, m.pillWidth, m.pillHeight);
    self.pillView.frame = pillRect;
    self.pillView.layer.cornerRadius = m.pillHeight / 2.0;

    self.scrollView.frame = pillRect;
    BOOL scrollable = (m.contentWidth > m.pillWidth + 0.5);
    self.scrollView.scrollEnabled = scrollable;
    self.scrollView.contentSize = CGSizeMake(MAX(m.contentWidth, m.pillWidth), m.pillHeight);

    BOOL needSeparator = (fixedCount > 0 && recentCount > 0);
    self.separatorView.hidden = !needSeparator;

    CGFloat lineHeight = round(m.iconSide * 0.62);
    CGFloat x = m.hPad;
    NSUInteger index = 0;

    for (NSUInteger i = 0; i < self.iconButtons.count; i++) {
        if (index == fixedCount && needSeparator) {
            self.separatorView.frame = CGRectMake(round(x + (m.separatorExtra - TB_DOCK_SEPARATOR_W) / 2.0),
                                                 round((m.pillHeight - lineHeight) / 2.0),
                                                 TB_DOCK_SEPARATOR_W,
                                                 lineHeight);
            x += m.separatorExtra;
        }
        TBDockIconButton *button = self.iconButtons[i];
        button.frame = CGRectMake(round(x), round(m.vPad), m.iconSide, m.iconSide);
        x += m.iconSide;
        if (i + 1 < self.iconButtons.count) x += m.gap;
        index++;
    }
}

#pragma mark 诊断

- (BOOL)validateInteractiveGeometry {
    if (![NSThread isMainThread]) return NO;
    if (!self.window || !self.superview || self.hidden || self.alpha < 0.01) return NO;
    if (!self.pillView || self.pillView.hidden || CGRectIsEmpty(self.pillView.frame)) return NO;
    if (self.iconButtons.count == 0 || !self.scrollView) return NO;
    if (!CGRectEqualToRect(self.scrollView.frame, self.pillView.frame)) return NO;

    // 只验证当前视口内至少一个按钮可命中；滚动内容区以外的按钮由 UIScrollView 后续呈现。
    BOOL foundVisibleButton = NO;
    for (TBDockIconButton *button in self.iconButtons) {
        CGRect inScroll = [button convertRect:button.bounds toView:self.scrollView];
        CGRect visible = CGRectIntersection(inScroll, self.scrollView.bounds);
        if (CGRectIsNull(visible) || CGRectIsEmpty(visible)) continue;

        CGPoint centerInButton = CGPointMake(CGRectGetMidX(button.bounds), CGRectGetMidY(button.bounds));
        CGPoint centerInSelf = [button convertPoint:centerInButton toView:self];
        UIView *hit = [self hitTest:centerInSelf withEvent:nil];
        if (hit == button) {
            foundVisibleButton = YES;
            break;
        }
    }
    return foundVisibleButton;
}

- (NSDictionary<NSString *, id> *)geometrySnapshot {
    NSMutableArray *frames = [NSMutableArray array];
    @try {
        for (TBDockIconButton *button in self.iconButtons) {
            [frames addObject:[NSString stringWithFormat:@"%.0f,%.0f,%.0f",
                               button.frame.origin.x, button.frame.origin.y, button.frame.size.width]];
        }
    } @catch (__unused NSException *e) {}

    UIEdgeInsets safe = UIEdgeInsetsZero;
    @try { safe = self.safeAreaInsets; } @catch (__unused NSException *e) {}

    CGRect rootInWindow = CGRectZero;
    if (self.window) {
        @try { rootInWindow = [self convertRect:self.bounds toView:self.window]; }
        @catch (__unused NSException *e) {}
    }

    CGRect parentBounds = self.superview ? self.superview.bounds : CGRectZero;
    return @{
        @"fixed"       : @(self.effectiveFixedCount),
        @"recent"      : @(self.effectiveRecentCount),
        @"rootFrame"   : NSStringFromCGRect(self.frame),
        @"rootBounds"  : NSStringFromCGRect(self.bounds),
        @"windowFrame" : NSStringFromCGRect(rootInWindow),
        @"parentBounds": NSStringFromCGRect(parentBounds),
        @"pill"        : [NSString stringWithFormat:@"%.0f×%.0f@%.0f,%.0f",
                            self.pillView.frame.size.width, self.pillView.frame.size.height,
                            self.pillView.frame.origin.x, self.pillView.frame.origin.y],
        @"icons"       : [frames componentsJoinedByString:@" | "],
        @"safe"        : [NSString stringWithFormat:@"%.0f/%.0f/%.0f/%.0f",
                            safe.top, safe.left, safe.bottom, safe.right],
        @"scroll"      : self.scrollView.scrollEnabled ? @"on" : @"off",
        @"superW"      : [NSString stringWithFormat:@"%.0f", self.superview ? self.superview.bounds.size.width : 0],
        @"superH"      : [NSString stringWithFormat:@"%.0f", self.superview ? self.superview.bounds.size.height : 0],
    };
}

@end
