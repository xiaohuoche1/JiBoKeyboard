#import "JBManager.h"
#import <objc/runtime.h>

// 皮肤美化（0.3.0 系统键盘层）：只美化季伯工具条和展开面板自身。
// 工具条挂在宿主 App 里、键盘上方，改不了微信输入法/系统键盘的按键本身，
// 设置页和面板副标题都如实标注这个范围。全部 @try 包裹，绝不影响打字。

static const void *kJBOrigFontKey = &kJBOrigFontKey;
static const void *kJBSkinBgKey = &kJBSkinBgKey;

@interface JBKeyboardManager (Skin)
@end

@implementation JBKeyboardManager (Skin)

- (NSArray<UIColor *> *)skinPalette:(BOOL)dark {
    if (dark && JBBoolPref(@"skinDarkAuto", YES)) {
        return @[[UIColor colorWithRed:0.13 green:0.13 blue:0.17 alpha:1],
                 [UIColor colorWithRed:0.20 green:0.17 blue:0.30 alpha:1]];
    }
    NSInteger style = (NSInteger)JBDoublePref(@"skinStyle", 0);
    switch (style) {
        case 1: return @[[UIColor colorWithRed:0.13 green:0.13 blue:0.17 alpha:1],
                         [UIColor colorWithWhite:0.35 alpha:1]];
        case 2: return @[[UIColor colorWithRed:0.10 green:0.76 blue:0.65 alpha:1],
                         [UIColor colorWithRed:0.18 green:0.48 blue:1.00 alpha:1]];
        case 3: return @[[UIColor colorWithRed:1 green:0.85 blue:0.91 alpha:1],
                         [UIColor whiteColor]];
        case 4: return @[[UIColor colorWithRed:1 green:0.54 blue:0.24 alpha:1],
                         [UIColor colorWithRed:1 green:0.31 blue:0.31 alpha:1]]; // 橙红
        default: return @[JBPrimaryColor(),
                          [UIColor colorWithRed:0.61 green:0.36 blue:1 alpha:1],
                          JBAccentColor()];
    }
}

// 给一个季伯自己的视图（工具条/面板）铺背景：自定义图片优先，否则渐变
- (void)skinBackgroundFor:(UIView *)host palette:(NSArray<UIColor *> *)palette
                  opacity:(double)opacity {
    UIImageView *bgView = objc_getAssociatedObject(host, kJBSkinBgKey);
    NSString *bgPath = JBStringPref(@"skinBgImagePath");
    UIImage *bgImg = bgPath.length ? [UIImage imageWithContentsOfFile:bgPath] : nil;
    if (bgImg) {
        if (!bgView) {
            bgView = [[UIImageView alloc] init];
            bgView.contentMode = UIViewContentModeScaleAspectFill;
            bgView.clipsToBounds = YES;
            bgView.userInteractionEnabled = NO;
            objc_setAssociatedObject(host, kJBSkinBgKey, bgView,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        bgView.image = bgImg;
        bgView.alpha = opacity;
        bgView.frame = host.bounds;
        bgView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        if (bgView.superview != host) [host insertSubview:bgView atIndex:0];
        else [host sendSubviewToBack:bgView];
        host.backgroundColor = [UIColor clearColor];
        return;
    }
    [bgView removeFromSuperview];
    objc_setAssociatedObject(host, kJBSkinBgKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    CAGradientLayer *g = nil;
    for (CALayer *l in host.layer.sublayers) {
        if ([l.name isEqualToString:@"JiBoSkinGradient"]) { g = (CAGradientLayer *)l; break; }
    }
    if (!g) {
        g = [CAGradientLayer layer];
        g.name = @"JiBoSkinGradient";
        g.startPoint = CGPointMake(0, 0);
        g.endPoint = CGPointMake(1, 1);
        [host.layer insertSublayer:g atIndex:0];
    }
    NSMutableArray *colors = [NSMutableArray array];
    for (UIColor *c in palette)
        [colors addObject:(id)[c colorWithAlphaComponent:opacity * 0.55].CGColor];
    g.colors = colors;
    g.frame = host.bounds;
    host.backgroundColor = [palette.firstObject colorWithAlphaComponent:opacity * 0.35];
}

// 配色主题：0 蓝紫（默认）1 深空灰 2 青蓝 3 粉白 4 橙红，存 skinStyle 偏好
- (UIColor *)themePrimaryColor {
    BOOL dark = (self.toolbar ?: self.panel).traitCollection.userInterfaceStyle
                == UIUserInterfaceStyleDark;
    return [self skinPalette:dark].firstObject ?: JBPrimaryColor();
}
- (UIColor *)themeAccentColor {
    BOOL dark = (self.toolbar ?: self.panel).traitCollection.userInterfaceStyle
                == UIUserInterfaceStyleDark;
    return [self skinPalette:dark].lastObject ?: JBAccentColor();
}

- (void)applySkin {
    @try {
        if (!self.toolbar && !self.panel) return;
        UIView *ref = self.toolbar ?: self.panel;
        BOOL dark = ref.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
        double opacity = JBDoublePref(@"skinOpacity", 0.92);
        CGFloat radius = (CGFloat)JBDoublePref(@"skinCornerRadius", 12);
        double fontScale = JBDoublePref(@"skinFontScale", 1.0);
        NSArray<UIColor *> *palette = [self skinPalette:dark];

        for (UIView *host in @[self.toolbar ?: [NSNull null], self.panel ?: [NSNull null]]) {
            if (![host isKindOfClass:[UIView class]]) continue;
            [self skinBackgroundFor:host palette:palette opacity:opacity];
            // 只遍历季伯自己的子视图：胶囊按钮/卡片圆角、标签字号
            NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithArray:host.subviews];
            NSInteger visited = 0;
            while (stack.count && visited < 300) {
                UIView *v = stack.lastObject;
                [stack removeLastObject];
                visited++;
                if ([v isKindOfClass:[UIImageView class]]) continue;
                [stack addObjectsFromArray:v.subviews];
                @try { [self styleView:v radius:radius fontScale:fontScale dark:dark]; }
                @catch (id e) {}
            }
        }
        // 徽标跟主题点缀色走
        if (self.toolbar) {
            for (UIView *v in self.toolbar.subviews) {
                for (UIView *sub in v.subviews) {
                    if ([sub isKindOfClass:[UILabel class]] &&
                        sub.bounds.size.width == 16 && sub.bounds.size.height == 16)
                        sub.backgroundColor = [self themeAccentColor];
                }
            }
        }
        [self refreshChipStyles];
    } @catch (id e) {
        JBLog(@"applySkin 异常: %@", e);
    }
}

- (void)styleView:(UIView *)v radius:(CGFloat)radius fontScale:(double)fontScale dark:(BOOL)dark {
    if ([v isKindOfClass:[UIButton class]] &&
        v.bounds.size.width > 18 && v.bounds.size.height > 18) {
        // 工具条胶囊保持半高圆角，面板卡片用设置圆角
        BOOL inToolbar = NO;
        for (UIView *p = v.superview; p; p = p.superview)
            if (p == self.toolbar) { inToolbar = YES; break; }
        v.layer.cornerRadius = inToolbar ? v.bounds.size.height / 2.0 : radius;
        v.layer.masksToBounds = YES;
    }
    UILabel *label = nil;
    if ([v isKindOfClass:[UILabel class]]) label = (UILabel *)v;
    else if ([v isKindOfClass:[UIButton class]]) label = ((UIButton *)v).titleLabel;
    if (label && label.font) {
        NSNumber *orig = objc_getAssociatedObject(label, kJBOrigFontKey);
        if (!orig) {
            orig = @(label.font.pointSize);
            objc_setAssociatedObject(label, kJBOrigFontKey, orig,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        CGFloat target = orig.doubleValue * fontScale;
        if (fabs(label.font.pointSize - target) > 0.5)
            label.font = [label.font fontWithSize:target];
    }
}

@end
