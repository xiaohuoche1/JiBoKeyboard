#import "JBManager.h"
#import <objc/runtime.h>

// 季伯键盘本体 0.3.0：系统键盘层路线。
// 真机已证明 RootHide 注入不进微信输入法键盘扩展 appex，宿主窗口悬浮模式也不稳。
// 现在注入宿主 App（Filter/Bundles 显式 bundle id 名单，安装时按本机 App 生成；
// 0.3.0 试过「不写 Filter 全进程注入」，roothide 端一个 App 都没进），hook 输入框的 inputAccessoryView，
// 把季伯工具条拼在 App 原 accessory 下方、任意键盘（系统/微信输入法）上方。
// 文字上屏走当前第一响应者的 UITextInput 通道。

static const CGFloat kToolbarH = 42.0;
static const CGFloat kPanelH = 300.0;

static NSArray<NSDictionary *> *JBTabs(void) {
    return @[
        @{@"id": @"quick",   @"name": @"快捷",   @"feat": @"featShortcut"},
        @{@"id": @"code",    @"name": @"验证码", @"feat": @"featCode"},
        @{@"id": @"ocr",     @"name": @"取字",   @"feat": @"featOCR"},
        @{@"id": @"meme",    @"name": @"表情",   @"feat": @"featMeme"},
        @{@"id": @"draft",   @"name": @"草稿",   @"feat": @"featDraft"},
        @{@"id": @"typo",    @"name": @"错字",   @"feat": @"featTypo"},
        @{@"id": @"special", @"name": @"专用",   @"feat": @"featSpecial"},
        @{@"id": @"doodle",  @"name": @"涂鸦",   @"feat": @"featDoodle"},
        @{@"id": @"skin",    @"name": @"美化",   @"feat": @"featSkin"},
    ];
}

/// 按设置页里保存的顺序排 tab；没存过/新加的项按默认顺序补在后面。
static NSArray<NSDictionary *> *JBOrderedTabs(void) {
    NSArray<NSDictionary *> *all = JBTabs();
    @try {
        id saved = JBPrefs()[@"chipOrder"];
        if (![saved isKindOfClass:[NSArray class]] || ![(NSArray *)saved count]) return all;
        NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
        for (NSString *tid in (NSArray *)saved) {
            if (![tid isKindOfClass:[NSString class]]) continue;
            for (NSDictionary *t in all) {
                if ([t[@"id"] isEqualToString:tid]) { [out addObject:t]; break; }
            }
        }
        for (NSDictionary *t in all) {
            BOOL has = NO;
            for (NSDictionary *o in out) if ([o[@"id"] isEqualToString:t[@"id"]]) { has = YES; break; }
            if (!has) [out addObject:t];
        }
        return out.count ? out : all;
    } @catch (id e) { return all; }
}

@class JBHostProxy;

@interface JBKeyboardManager ()
@property (nonatomic, strong) UIScrollView *barScroll;
@property (nonatomic, strong) UIImageView *petFace;
@property (nonatomic, strong) UILabel *petLabel;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UIButton *> *chips;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UILabel *> *badges;
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, copy) NSString *lastContext;
@property (nonatomic, copy) NSString *lastAutoContext;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *typeStamps;
@property (nonatomic, assign) NSInteger combo;
@property (nonatomic, assign) NSTimeInterval lastTypeAt;
@property (nonatomic, strong) NSMutableDictionary *stats;
@property (nonatomic, assign) NSTimeInterval lastDraftSaveAt;
@property (nonatomic, copy) NSString *lastDraftText;
@property (nonatomic, assign) NSTimeInterval lastSkinAt;
@property (nonatomic, assign) NSTimeInterval lastTypoAt;
@property (nonatomic, strong) NSArray<NSDictionary *> *cachedTypos;
@property (nonatomic, strong, nullable) NSLayoutConstraint *heightBoost;
@property (nonatomic, assign) CGFloat heightBoostOriginal;
@property (nonatomic, assign) BOOL heightBoostIsOurs;
@property (nonatomic, assign) NSTimeInterval lastBadgeAt;
@property (nonatomic, assign) BOOL visible;
@property (nonatomic, strong) JBHostProxy *hostProxy;
@property (nonatomic, assign) CGRect keyboardFrame;
@property (nonatomic, assign) BOOL hostMode;        // 旧宿主窗口模式（实验，默认关）
@property (nonatomic, assign) BOOL keyboardVisible;
@property (nonatomic, assign) BOOL hidingKeyboard;
@property (nonatomic, assign) NSUInteger reloadGeneration;
@property (nonatomic, weak) UIResponder *lastLoggedResponder;
@property (nonatomic, weak) UIView *lastLoggedOriginal;
// 面板浮层：宿主 accessory 容器高度被系统固定，面板放容器里会溢出到键盘窗口后面
// （真机 0.3.1 现象：工具条可见、点开面板全被键盘盖住），所以面板单独挂一层窗口。
@property (nonatomic, strong, nullable) UIWindow *panelWindow;
- (void)attachToHostWithKeyboardFrame:(CGRect)kbFrame;
- (void)buildToolbar;
- (void)startTimer;
- (void)saveDraftIfNeeded:(BOOL)force;
- (void)saveStats;
- (void)scheduleReloadInputViews;
- (void)bouncePet;
- (void)petLongPressed:(UILongPressGestureRecognizer *)g;   // 长按小宠物换下一只
- (void)petTapped;
- (void)layoutChips;                    // 按钮间距/胶囊宽度改了就地重排
- (void)layoutPanelOverlay;
- (void)showPanelOverlay;
- (UIWindow *)ensurePanelWindow;
@property (nonatomic, copy, nullable) NSString *lastSkinSig;
@property (nonatomic, assign) BOOL statsDirty;              // 统计只标脏，按秒合并落盘
@property (nonatomic, assign) NSTimeInterval lastStatsFlush;
- (NSArray<NSDictionary *> *)scanTypos:(NSString *)ctx;
@end


// ---------- 宿主应用模式：appex 注入被拦时的兜底 ----------
// 工具条挂在宿主应用窗口、键盘上方；上屏走第一响应者。
@interface JBHostProxy : NSObject <UITextDocumentProxy>
@end
static UIWindow *JBKeyWindow(void) {
    @try {
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows)
                if (w.isKeyWindow) return w;
        }
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            UIWindow *w = ((UIWindowScene *)scene).windows.firstObject;
            if (w) return w;
        }
    } @catch (id e) {}
    return UIApplication.sharedApplication.keyWindow;
}
static UIResponder *JBFindFirstResponder(UIView *view) {
    if (view.isFirstResponder) return view;
    for (UIView *sub in view.subviews) {
        UIResponder *r = JBFindFirstResponder(sub);
        if (r) return r;
    }
    return nil;
}

@implementation JBHostProxy
- (UIResponder *)firstResponder {
    // 优先用 accessory 挂载时记录的输入框；失效时遍历视图树找 isFirstResponder。
    UIResponder *cur = [JBKeyboardManager shared].currentResponder;
    if (cur && cur.isFirstResponder) return cur;
    UIResponder *found = JBFindFirstResponder(JBKeyWindow());
    if (found) [JBKeyboardManager shared].currentResponder = found;
    return found;
}
- (NSString *)fullText {
    id r = [self firstResponder];
    if ([r respondsToSelector:@selector(text)]) return [r performSelector:@selector(text)] ?: @"";
    return @"";
}
- (NSString *)contextBefore:(BOOL)before {
    @try {
        id<UITextInput> r = (id<UITextInput>)[self firstResponder];
        if (![r conformsToProtocol:@protocol(UITextInput)]) return before ? [self fullText] : @"";
        UITextRange *sel = r.selectedTextRange;
        if (!sel) return before ? [self fullText] : @"";
        UITextPosition *from = before ? r.beginningOfDocument : sel.end;
        UITextPosition *to = before ? sel.start : r.endOfDocument;
        if (!from || !to) return @"";
        UITextRange *range = [r textRangeFromPosition:from toPosition:to];
        return range ? ([r textInRange:range] ?: @"") : @"";
    } @catch (id e) { return before ? [self fullText] : @""; }
}
- (NSString *)documentContextBeforeInput { return [self contextBefore:YES]; }
- (NSString *)documentContextAfterInput { return [self contextBefore:NO]; }
- (NSString *)selectedText {
    @try {
        id<UITextInput> r = (id<UITextInput>)[self firstResponder];
        UITextRange *sel = r.selectedTextRange;
        return sel ? [r textInRange:sel] : nil;
    } @catch (id e) { return nil; }
}
- (void)insertText:(NSString *)text {
    id r = [self firstResponder];
    if ([r conformsToProtocol:@protocol(UITextInput)]) {
        [(id<UITextInput>)r insertText:text];
        JBLog(@"insert ok responder=%@ len=%lu", NSStringFromClass([r class]),
              (unsigned long)text.length);
    } else {
        JBLogForce(@"insert 失败：找不到 UITextInput 第一响应者 responder=%@",
                   r ? NSStringFromClass([r class]) : @"(nil)");
    }
}
- (void)deleteBackward {
    id r = [self firstResponder];
    if ([r conformsToProtocol:@protocol(UITextInput)]) [(id<UITextInput>)r deleteBackward];
}
- (void)adjustTextPositionByCharacterOffset:(NSInteger)offset {
    @try {
        id<UITextInput> r = (id<UITextInput>)[self firstResponder];
        UITextRange *sel = r.selectedTextRange;
        if (!sel) return;
        UITextPosition *pos = [r positionFromPosition:sel.start offset:offset];
        if (pos) r.selectedTextRange = [r textRangeFromPosition:pos toPosition:pos];
    } @catch (id e) {}
}
- (BOOL)hasText { return [self fullText].length > 0; }
- (UITextAutocapitalizationType)autocapitalizationType { return UITextAutocapitalizationTypeNone; }
- (UITextAutocorrectionType)autocorrectionType { return UITextAutocorrectionTypeNo; }
- (UIKeyboardAppearance)keyboardAppearance { return UIKeyboardAppearanceDefault; }
- (UIKeyboardType)keyboardType { return UIKeyboardTypeDefault; }
- (UIReturnKeyType)returnKeyType { return UIReturnKeyDefault; }
- (BOOL)isSecureTextEntry {
    id r = [self firstResponder];
    return [r respondsToSelector:@selector(isSecureTextEntry)] && [r isSecureTextEntry];
}
- (UITextContentType)textContentType { return nil; }
- (id)documentInputMode { return nil; }
- (NSString *)documentIdentifier { return nil; }
// UITextDocumentProxy 的必需方法（不实现会被 -Werror,-Wprotocol 拦下）
- (void)setMarkedText:(NSString *)text selectedRange:(NSRange)Range {
    if (text.length) [self insertText:text];
}
- (void)unmarkText { }
@end

static const void *kJBContainerKey = &kJBContainerKey;
static const void *kJBOriginalKey = &kJBOriginalKey;

// inputAccessoryView 容器：[App 原 accessory][季伯工具条 42][面板 260（展开时）]
// 高度靠 intrinsicContentSize 告诉系统，面板开合时改高度 + reloadInputViews 重排。
@interface JBAccessoryContainerView : UIView
@property (nonatomic, assign) CGFloat originalHeight;
@end

@interface JBKeyboardManager (AccessoryLayout)
- (CGFloat)heightForContainer:(JBAccessoryContainerView *)container;
- (void)layoutAccessory;
- (void)layoutChips;                    // 按钮间距/胶囊宽度改了就地重排
- (void)layoutPanelOverlay;
@end

@implementation JBAccessoryContainerView
- (CGSize)intrinsicContentSize {
    CGFloat h = [[JBKeyboardManager shared] heightForContainer:self];
    return CGSizeMake(UIViewNoIntrinsicMetric, h);
}
- (CGSize)sizeThatFits:(CGSize)size {
    return CGSizeMake(size.width, [[JBKeyboardManager shared] heightForContainer:self]);
}
- (void)layoutSubviews {
    [super layoutSubviews];
    if ([JBKeyboardManager shared].accessoryContainer == self)
        [[JBKeyboardManager shared] layoutAccessory];
}
@end

// 季伯小宠物：矢量画的一批小动物，全部用 UIBezierPath 画，
// 不依赖图片资源，也不用 CGPathAddRoundedRect 这种半径越界会被断言卡住的调用。
// kind 为空/未知时退回第一个（小外星人）。
static NSArray<NSArray<NSString *> *> *JBPetTable(void) {
    // id, 中文名, 备注
    return @[@[@"alien",   @"小外星人", @"季伯默认"],
             @[@"cat",     @"小猫",     @"橘猫"],
             @[@"dog",     @"小狗",     @"柴犬"],
             @[@"rabbit",  @"小兔",     @"白兔"],
             @[@"panda",   @"熊猫",     @"黑白"],
             @[@"dino",    @"小恐龙",   @"绿龙"],
             @[@"penguin", @"企鹅",     @"蓝白"],
             @[@"chick",   @"小鸡",     @"黄鸡"]];
}

static NSString *JBPetKind(void) {
    NSString *k = JBStringPref(@"petKind");
    if (!k.length) return @"alien";
    for (NSArray<NSString *> *row in JBPetTable()) if ([row[0] isEqualToString:k]) return k;
    return @"alien";
}

static NSString *JBPetName(NSString *kind) {
    for (NSArray<NSString *> *row in JBPetTable()) if ([row[0] isEqualToString:kind]) return row[1];
    return @"小外星人";
}

static void JBPetEyes(CGFloat lx, CGFloat rx, CGFloat y, CGFloat w, CGFloat h) {
    [[UIColor colorWithWhite:0.10 alpha:1] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(lx, y, w, h)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(rx, y, w, h)] fill];
    [[UIColor colorWithWhite:1 alpha:0.95] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(lx + 1.4, y + 1.2, w * 0.40, h * 0.34)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(rx + 1.4, y + 1.2, w * 0.40, h * 0.34)] fill];
}

static UIImage *JBPetImage(NSString *kind, BOOL excited) {
    if (!kind.length) kind = @"alien";
    CGFloat s = 32.0;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(s, s)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        // 兴奋时统一加两坨腮红 + 张嘴，动物本色不变
        UIColor *blush = [UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:excited ? 0.85 : 0.0];
        void (^blushBlock)(void) = ^{
            if (!excited) return;
            [blush setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(4, 20, 6, 4)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(22, 20, 6, 4)] fill];
        };
        void (^openMouth)(CGRect) = ^(CGRect f) {
            [[UIColor colorWithRed:0.55 green:0.22 blue:0.20 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:f] fill];
        };
        void (^smile)(CGPoint, CGPoint) = ^(CGPoint a, CGPoint b) {
            UIBezierPath *m = [UIBezierPath bezierPath];
            [m moveToPoint:a];
            [m addQuadCurveToPoint:b controlPoint:CGPointMake((a.x + b.x) / 2.0, a.y + 2.6)];
            m.lineWidth = 1.7;
            m.lineCapStyle = kCGLineCapRound;
            [[UIColor colorWithWhite:0.25 alpha:1] setStroke];
            [m stroke];
        };

        if ([kind isEqualToString:@"cat"]) {
            // 橘猫：尖耳朵 + 圆脸 + 胡须
            UIColor *fur = [UIColor colorWithRed:0.98 green:0.66 blue:0.30 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.85 green:0.47 blue:0.18 alpha:1];
            [deep setFill];
            UIBezierPath *earL = [UIBezierPath bezierPath];
            [earL moveToPoint:CGPointMake(5, 10)]; [earL addLineToPoint:CGPointMake(9, 2)];
            [earL addLineToPoint:CGPointMake(13, 9)]; [earL closePath]; [earL fill];
            UIBezierPath *earR = [UIBezierPath bezierPath];
            [earR moveToPoint:CGPointMake(19, 9)]; [earR addLineToPoint:CGPointMake(23, 2)];
            [earR addLineToPoint:CGPointMake(27, 10)]; [earR closePath]; [earR fill];
            [fur setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 7, 26, 23)] fill];
            JBPetEyes(9, 17, 14, 6, 7);
            // 三角鼻 + 嘴
            [deep setFill];
            UIBezierPath *nose = [UIBezierPath bezierPath];
            [nose moveToPoint:CGPointMake(14, 21)]; [nose addLineToPoint:CGPointMake(18, 21)];
            [nose addLineToPoint:CGPointMake(16, 23.5)]; [nose closePath]; [nose fill];
            if (excited) openMouth(CGRectMake(13, 24, 6, 4));
            else smile(CGPointMake(5, 17), CGPointMake(27, 17));
        } else if ([kind isEqualToString:@"dog"]) {
            // 柴犬：垂耳 + 方脸 + 黑鼻 + 舌头
            UIColor *fur = [UIColor colorWithRed:0.90 green:0.72 blue:0.45 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.62 green:0.44 blue:0.24 alpha:1];
            [deep setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 8, 8, 17)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(23, 8, 8, 17)] fill];
            [fur setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(5, 6, 22, 24)] fill];
            JBPetEyes(9, 17, 13, 6, 7);
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13.5, 21, 5, 4)] fill];
            if (excited) {
                openMouth(CGRectMake(13.5, 25, 5, 4));
                [[UIColor colorWithRed:1 green:0.55 blue:0.6 alpha:1] setFill];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(14.5, 26.5, 3, 3)] fill];
            } else smile(CGPointMake(13, 25.5), CGPointMake(19, 25.5));
        } else if ([kind isEqualToString:@"rabbit"]) {
            // 白兔：长耳朵 + 粉内耳
            UIColor *fur = [UIColor colorWithWhite:0.97 alpha:1];
            [fur setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(8, 0, 6, 16)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(18, 0, 6, 16)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(4, 8, 24, 23)] fill];
            [[UIColor colorWithRed:1 green:0.72 blue:0.78 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(9.5, 2.5, 3, 10)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(19.5, 2.5, 3, 10)] fill];
            JBPetEyes(9, 17, 15, 6, 7);
            [[UIColor colorWithRed:1 green:0.62 blue:0.68 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(14, 22, 4, 3)] fill];
            if (excited) openMouth(CGRectMake(13.5, 25, 5, 3.5));
            else smile(CGPointMake(14, 26), CGPointMake(18, 26));
        } else if ([kind isEqualToString:@"panda"]) {
            // 熊猫：白脸 + 黑耳 + 黑眼圈
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 2, 9, 9)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(22, 2, 9, 9)] fill];
            [[UIColor colorWithWhite:1 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 6, 26, 24)] fill];
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(7, 12, 8, 10)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(17, 12, 8, 10)] fill];
            JBPetEyes(9, 19, 14, 4.5, 5.5);
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13.5, 22, 5, 3.5)] fill];
            if (excited) openMouth(CGRectMake(13.5, 25.5, 5, 3.5));
            else smile(CGPointMake(13.5, 26.5), CGPointMake(18.5, 26.5));
        } else if ([kind isEqualToString:@"dino"]) {
            // 小恐龙：绿脸 + 头顶小刺 + 牙
            UIColor *skin = [UIColor colorWithRed:0.44 green:0.82 blue:0.42 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.20 green:0.55 blue:0.24 alpha:1];
            [deep setFill];
            for (NSInteger i = 0; i < 4; i++) {
                CGFloat x0 = 6 + i * 6;
                UIBezierPath *spike = [UIBezierPath bezierPath];
                [spike moveToPoint:CGPointMake(x0, 8)];
                [spike addLineToPoint:CGPointMake(x0 + 3, 2)];
                [spike addLineToPoint:CGPointMake(x0 + 6, 8)];
                [spike closePath]; [spike fill];
            }
            [skin setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(2, 7, 28, 23)] fill];
            JBPetEyes(9, 17, 13, 6, 7);
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13, 22, 6, 3)] fill];
            [[UIColor colorWithWhite:1 alpha:1] setFill];
            [[UIBezierPath bezierPathWithRect:CGRectMake(13.5, 24, 5, 2)] fill];
        } else if ([kind isEqualToString:@"penguin"]) {
            // 企鹅：深蓝头 + 白肚 + 橙嘴
            UIColor *deep = [UIColor colorWithRed:0.18 green:0.26 blue:0.45 alpha:1];
            [deep setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 4, 26, 26)] fill];
            [[UIColor colorWithWhite:1 alpha:1.0] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(8, 15, 16, 15)] fill];
            [[UIColor colorWithRed:1 green:0.63 blue:0.18 alpha:1] setFill];
            UIBezierPath *beak = [UIBezierPath bezierPath];
            [beak moveToPoint:CGPointMake(13, 19)]; [beak addLineToPoint:CGPointMake(19, 19)];
            [beak addLineToPoint:CGPointMake(16, 24)]; [beak closePath]; [beak fill];
            JBPetEyes(9, 17, 10, 5.5, 6.5);
        } else if ([kind isEqualToString:@"chick"]) {
            // 小鸡：黄圆身 + 橙嘴 + 呆毛
            UIColor *skin = [UIColor colorWithRed:1 green:0.85 blue:0.30 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.95 green:0.60 blue:0.10 alpha:1];
            [deep setFill];
            UIBezierPath *tuft = [UIBezierPath bezierPath];
            [tuft moveToPoint:CGPointMake(14, 6)]; [tuft addQuadCurveToPoint:CGPointMake(19, 4)
                controlPoint:CGPointMake(18, 6)]; [tuft addLineToPoint:CGPointMake(16, 7)];
            [tuft closePath]; [tuft fill];
            [skin setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 5, 26, 25)] fill];
            JBPetEyes(9, 17, 13, 5.5, 6.5);
            [deep setFill];
            UIBezierPath *beak = [UIBezierPath bezierPath];
            [beak moveToPoint:CGPointMake(13, 21)]; [beak addLineToPoint:CGPointMake(19, 21)];
            [beak addLineToPoint:CGPointMake(16, 26)]; [beak closePath]; [beak fill];
        } else {
            // 小外星人（季伯默认）：绿脑袋 + 触角 + 大眼
            UIColor *skin = excited ? [UIColor colorWithRed:0.98 green:0.62 blue:0.28 alpha:1]
                                    : [UIColor colorWithRed:0.40 green:0.86 blue:0.52 alpha:1];
            UIColor *deep = excited ? [UIColor colorWithRed:0.72 green:0.36 blue:0.10 alpha:1]
                                    : [UIColor colorWithRed:0.18 green:0.55 blue:0.28 alpha:1];
            [deep setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(5, 1, 7, 7)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(20, 1, 7, 7)] fill];
            [skin setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(2, 5, 28, 25)] fill];
            JBPetEyes(9, 17, 12, 6, 8);
            [deep setFill];
            if (excited) [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13, 22, 6, 5)] fill];
            else {
                UIBezierPath *mouth = [UIBezierPath bezierPath];
                [mouth moveToPoint:CGPointMake(13.5, 24)];
                [mouth addQuadCurveToPoint:CGPointMake(18.5, 24) controlPoint:CGPointMake(16, 26.5)];
                mouth.lineWidth = 1.8;
                mouth.lineCapStyle = kCGLineCapRound;
                [deep setStroke];
                [mouth stroke];
            }
        }
        blushBlock();
    }];
}

// 面板浮层窗口的根视图：空白处必须返回 nil，触摸才会落回下面的
// 工具条/键盘窗口，否则整块屏幕都被浮层吃掉。
@interface JBPassThroughView : UIView
@end
@implementation JBPassThroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *v = [super hitTest:point withEvent:event];
    return (v == self) ? nil : v;
}
@end
@interface JBPassThroughRootVC : UIViewController
@end
@implementation JBPassThroughRootVC
- (void)loadView {
    JBPassThroughView *v = [[JBPassThroughView alloc] initWithFrame:UIScreen.mainScreen.bounds];
    v.backgroundColor = [UIColor clearColor];
    self.view = v;
}
@end

@implementation JBKeyboardManager

+ (instancetype)shared {
    static JBKeyboardManager *m;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ m = [[JBKeyboardManager alloc] init]; });
    return m;
}

- (instancetype)init {
    if ((self = [super init])) {
        _chips = [NSMutableDictionary dictionary];
        _badges = [NSMutableDictionary dictionary];
        _typeStamps = [NSMutableArray array];
        _lastContext = @"";
        [self loadStats];
    }
    return self;
}

#pragma mark - 基础

- (id<UITextDocumentProxy>)proxy {
    @try {
        if (!self.hostProxy) self.hostProxy = [[JBHostProxy alloc] init];
        return self.hostProxy;
    } @catch (id e) { return nil; }
}
- (UIView *)hostView {
    if (self.accessoryContainer && !self.hostMode) return self.accessoryContainer;
    return JBKeyWindow();
}
- (BOOL)isDark {
    UIView *host = [self hostView];
    return host.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
}
- (void)attachToHostWithKeyboardFrame:(CGRect)kbFrame {
    @try {
        if (!JBBoolPref(@"enabled", YES)) { [self detach]; return; }
        self.hostMode = YES; self.visible = YES; self.keyboardFrame = kbFrame;
        UIView *host = [self hostView];
        if (!host) return;
        if (!self.toolbar) [self buildToolbar];
        self.toolbar.hidden = NO;
        if (self.toolbar.superview != host) [host addSubview:self.toolbar];
        if (self.panel && self.panel.superview != host) [host addSubview:self.panel];
        [host bringSubviewToFront:self.toolbar];
        if (self.panel) [host bringSubviewToFront:self.panel];
        [self layoutBars];
        self.lastContext = [self proxy].documentContextBeforeInput ?: @"";
        [self startTimer]; [self tick];
        JBLogForce(@"宿主模式工具条已挂载 kb=%@", NSStringFromCGRect(kbFrame));
    } @catch (id e) { JBLogForce(@"host attach 异常: %@", e); }
}

- (BOOL)isSecureField {
    @try {
        id p = [self proxy];
        if ([p respondsToSelector:@selector(isSecureTextEntry)])
            return [p isSecureTextEntry];
    } @catch (id e) {}
    return NO;
}

- (void)insertText:(NSString *)text {
    if (!text.length) return;
    @try {
        self.selfInserting = YES;
        [[self proxy] insertText:text];
        self.selfInserting = NO;
        self.lastContext = [self proxy].documentContextBeforeInput ?: @"";
    } @catch (id e) {
        self.selfInserting = NO;
        JBLog(@"insertText 异常: %@", e);
    }
}

- (void)showToast:(NSString *)text {
    @try {
        UIView *host = JBKeyWindow();
        if (!host) return;
        UILabel *toast = [[UILabel alloc] init];
        toast.text = text;
        toast.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        toast.textColor = [UIColor whiteColor];
        toast.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.78];
        toast.textAlignment = NSTextAlignmentCenter;
        toast.layer.cornerRadius = 14;
        toast.layer.masksToBounds = YES;
        [toast sizeToFit];
        CGRect f = toast.frame;
        f.size.width += 28; f.size.height = 30;
        CGFloat toastY = 100;
        if (self.accessoryContainer.window) {
            CGRect cf = [self.accessoryContainer convertRect:self.accessoryContainer.bounds
                                                       toView:nil];
            toastY = MAX(8, cf.origin.y - 38);
        } else if (self.keyboardFrame.origin.y > 0) {
            toastY = MAX(8, self.keyboardFrame.origin.y - kToolbarH - 38);
        }
        f.origin = CGPointMake((host.bounds.size.width - f.size.width) / 2.0, toastY);
        toast.frame = f;
        [host addSubview:toast];
        [UIView animateWithDuration:0.35 delay:1.4 options:UIViewAnimationOptionCurveEaseOut
                         animations:^{ toast.alpha = 0; }
                         completion:^(BOOL done) { [toast removeFromSuperview]; }];
    } @catch (id e) {}
}

#pragma mark - 挂载 / 卸载

- (CGFloat)heightForContainer:(JBAccessoryContainerView *)container {
    CGFloat h = 0;
    if (self.originalAccessory && self.originalAccessory.superview == container)
        h += container.originalHeight;
    if (self.toolbar && self.toolbar.superview == container) h += kToolbarH;
    if (self.panel && self.panel.superview == container) h += kPanelH;
    return h;
}

- (UIView *)accessoryViewForResponder:(UIResponder *)responder original:(UIView *)original {
    @try {
        BOOL responderChanged = (self.currentResponder != responder);
        self.currentResponder = responder;
        self.visible = YES;
        self.hostMode = NO;

        JBAccessoryContainerView *container =
            objc_getAssociatedObject(responder, kJBContainerKey);
        if (!container) {
            container = [[JBAccessoryContainerView alloc]
                initWithFrame:CGRectMake(0, 0, UIScreen.mainScreen.bounds.size.width, kToolbarH)];
            container.autoresizingMask = UIViewAutoresizingFlexibleWidth;
            objc_setAssociatedObject(responder, kJBContainerKey, container,
                                     OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        if (self.accessoryContainer != container) {
            // 换了输入框：先关面板（面板在独立浮层里，要连窗口一起收）
            if (self.openTab) [self closePanel];
            self.accessoryContainer = container;
        }

        // App 自己的 accessory：原样保留在容器顶部，绝不丢弃/改内容
        UIView *prevOriginal = objc_getAssociatedObject(container, kJBOriginalKey);
        if (prevOriginal && prevOriginal != original &&
            prevOriginal.superview == container) {
            [prevOriginal removeFromSuperview];
        }
        self.originalAccessory = original;
        objc_setAssociatedObject(container, kJBOriginalKey, original,
                                 OBJC_ASSOCIATION_ASSIGN);
        if (original && original != container) {
            CGFloat oh = original.frame.size.height;
            if (oh <= 0) oh = original.intrinsicContentSize.height;
            if (oh <= 0 || oh == UIViewNoIntrinsicMetric) oh = 44;
            container.originalHeight = oh;
            if (original.superview != container) [container addSubview:original];
        } else {
            container.originalHeight = 0;
        }

        if (!self.toolbar) [self buildToolbar];
        self.toolbar.hidden = NO;
        if (self.toolbar.superview != container) [container addSubview:self.toolbar];
        [container bringSubviewToFront:self.toolbar];
        // 面板不放进 accessory 容器（会被键盘盖住），只留工具条在这里
        if (self.openTab && !self.hostMode) [self showPanelOverlay];

        [container invalidateIntrinsicContentSize];
        [self layoutAccessory];
        if (responderChanged)
            self.lastContext = [self proxy].documentContextBeforeInput ?: @"";
        [self startTimer];
        if (self.lastLoggedResponder != responder || self.lastLoggedOriginal != original) {
            self.lastLoggedResponder = responder;
            self.lastLoggedOriginal = original;
            JBLogForce(@"accessory attach responder=%@ hadOriginalAccessory=%d secure=%d",
                       NSStringFromClass(responder.class), original != nil,
                       [self isSecureField]);
        }
        return container;
    } @catch (id e) {
        JBLogForce(@"accessoryViewForResponder 异常: %@", e);
        return original; // 出任何问题都把 App 原 accessory 还回去
    }
}

- (void)layoutAccessory {
    @try {
        JBAccessoryContainerView *container = (JBAccessoryContainerView *)self.accessoryContainer;
        if (!container) return;
        CGFloat w = container.bounds.size.width;
        if (w <= 0) w = UIScreen.mainScreen.bounds.size.width;
        CGFloat y = 0;
        if (self.originalAccessory && self.originalAccessory.superview == container) {
            self.originalAccessory.frame = CGRectMake(0, 0, w, container.originalHeight);
            self.originalAccessory.autoresizingMask = UIViewAutoresizingFlexibleWidth;
            y += container.originalHeight;
        }
        if (self.toolbar && self.toolbar.superview == container) {
            self.toolbar.frame = CGRectMake(0, y, w, kToolbarH);
            y += kToolbarH;
        }
        if (self.panel && self.panel.superview == container) {
            self.panel.frame = CGRectMake(0, y, w, kPanelH);
            self.panelContent.frame = CGRectMake(0, 44, w, kPanelH - 44);
            UIButton *close = [self.panel viewWithTag:777];
            close.frame = CGRectMake(w - 60, 4, 56, 36);
        }
    } @catch (id e) {}
}

// 面板开合后让系统按新高度重排键盘+accessory；同 runloop 内多次调用合并成一次
//（面板刷新常用 toggle 两次，避免连着 reload 两遍闪烁）。
- (void)scheduleReloadInputViews {
    if (self.hostMode || self.hidingKeyboard) return;
    NSUInteger gen = ++self.reloadGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gen != self.reloadGeneration || self.hidingKeyboard) return;
        UIResponder *r = self.currentResponder;
        if (r && r.isFirstResponder) {
            [self.accessoryContainer invalidateIntrinsicContentSize];
            [r reloadInputViews];
            JBLog(@"reloadInputViews responder=%@ containerH=%.0f",
                  NSStringFromClass(r.class),
                  [self heightForContainer:(JBAccessoryContainerView *)self.accessoryContainer]);
        }
    });
}

- (void)noteKeyboardWillShow:(CGRect)frame {
    self.keyboardVisible = YES;
    self.hidingKeyboard = NO;
    self.visible = YES;
    self.keyboardFrame = frame;
    [self startTimer];
    [self tick];
    if (self.openTab) [self layoutPanelOverlay];   // 切表情键盘/换输入法时键盘高度会变
}

- (void)noteKeyboardWillHide {
    self.keyboardVisible = NO;
    self.hidingKeyboard = YES;
    [self willDisappear];
}

- (void)willDisappear {
    self.visible = NO;
    if (self.hostMode) self.toolbar.hidden = YES;
    [self.timer invalidate]; self.timer = nil;
    [self saveDraftIfNeeded:YES];
    [self saveStats];
    [self closePanel];
}

- (void)detach {
    @try {
        [self.timer invalidate]; self.timer = nil;
        self.openTab = nil;
        [self.panel removeFromSuperview];
        self.panel = nil;
        [self.toolbar removeFromSuperview];
        self.toolbar = nil;
        [self.chips removeAllObjects];
        [self.badges removeAllObjects];
        [self.accessoryContainer invalidateIntrinsicContentSize];
        // 让系统重新向输入框要 accessory：总开关已关时会拿到 App 原 accessory
        UIResponder *r = self.currentResponder;
        if (r && r.isFirstResponder && !self.hidingKeyboard) [r reloadInputViews];
    } @catch (id e) {}
}

- (void)reloadPrefs {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            if (!JBBoolPref(@"enabled", YES)) { [self detach]; return; }
            // 面板正在用（比如在美化里拖滑块，每一下都会发偏好变更通知）：
            // 绝对不能拆面板，否则看起来就是「一调参数面板就没了」。只重刷皮肤。
            if (self.openTab) {
                self.lastSkinSig = nil;
                [self layoutChips];
                [self applySkin];
                [self refreshChipStyles];
                return;
            }
            // 功能开关可能变了：拆掉工具条/面板重建，再让系统重新要 accessory
            self.openTab = nil;
            if (self.panel) { self.panel.hidden = YES; [self.panel removeFromSuperview]; self.panel = nil; }
            self.panelWindow.hidden = YES;   // 浮层跟着一起收，不然重建后面板会残留在屏幕上
            [self.toolbar removeFromSuperview]; self.toolbar = nil;
            [self.chips removeAllObjects];
            [self.badges removeAllObjects];
            UIResponder *r = self.currentResponder;
            if (r && r.isFirstResponder) [r reloadInputViews];
        } @catch (id e) { JBLog(@"reloadPrefs 异常: %@", e); }
    });
}

- (void)layoutBars {
    @try {
        if (self.hostMode) {
            UIView *host = JBKeyWindow();
            if (!host || !self.toolbar) return;
            CGFloat w = host.bounds.size.width;
            CGFloat kbY = self.keyboardFrame.origin.y;
            if (kbY <= 0 || kbY > host.bounds.size.height) kbY = host.bounds.size.height - 300;
            self.toolbar.frame = CGRectMake(0, kbY - kToolbarH, w, kToolbarH);
            if (self.panel) {
                self.panel.frame = CGRectMake(0, kbY - kToolbarH - kPanelH, w, kPanelH);
                self.panelContent.frame = CGRectMake(0, 44, w, kPanelH - 44);
            }
            return;
        }
        [self layoutAccessory];
        [self layoutPanelOverlay];
    } @catch (id e) {}
}

#pragma mark - 工具条

- (void)buildToolbar {
    BOOL dark = [self isDark];
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 375, kToolbarH)];
    bar.backgroundColor = dark ? [UIColor colorWithRed:0.13 green:0.13 blue:0.17 alpha:0.96]
                               : [UIColor colorWithWhite:1 alpha:0.88];
    // 顶部渐变细线
    CAGradientLayer *line = JBGradientLayer(CGRectMake(0, 0, 2000, 2), dark);
    [bar.layer addSublayer:line];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:bar.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.showsHorizontalScrollIndicator = NO;
    [bar addSubview:scroll];
    self.barScroll = scroll;

    CGFloat x = 8;
    // 小宠物：头像 + 等级/今日字数
    if (JBBoolPref(@"featPet", YES)) {
        self.petFace = [[UIImageView alloc] initWithFrame:CGRectMake(x, 5, 32, 32)];
        self.petFace.image = JBPetImage(JBPetKind(), NO);
        self.petFace.contentMode = UIViewContentModeScaleAspectFit;
        self.petFace.userInteractionEnabled = YES;
        [self.petFace addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(petTapped)]];
        [self.petFace addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(petLongPressed:)]];
        [scroll addSubview:self.petFace];
        x += 38;
        self.petLabel = [[UILabel alloc] initWithFrame:CGRectMake(x, 4, 76, 34)];
        self.petLabel.numberOfLines = 2;
        self.petLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
        self.petLabel.textColor = dark ? [UIColor whiteColor] : [UIColor darkGrayColor];
        [scroll addSubview:self.petLabel];
        x += 80;
    }

    for (NSDictionary *tab in JBOrderedTabs()) {
        if (!JBBoolPref(tab[@"feat"], YES)) continue;
        NSString *name = tab[@"name"];
        UIButton *chip = [UIButton buttonWithType:UIButtonTypeCustom];
        [chip setTitle:name forState:UIControlStateNormal];
        chip.titleLabel.font = [UIFont systemFontOfSize:12.5 weight:UIFontWeightMedium];
        CGFloat w = JBDoublePref(@"skinChipPad", 30.0) + name.length * 14.0;   // 粗排，稍后 layoutChips 统一定位
        chip.frame = CGRectMake(0, 7, w, 28);
        chip.layer.cornerRadius = 14;
        chip.layer.borderWidth = 1;
        chip.accessibilityIdentifier = tab[@"id"];
        [chip addTarget:self action:@selector(chipTapped:) forControlEvents:UIControlEventTouchUpInside];
        [scroll addSubview:chip];
        self.chips[tab[@"id"]] = chip;

        UILabel *badge = [[UILabel alloc] initWithFrame:CGRectMake(0, 1, 16, 16)];
        badge.font = [UIFont boldSystemFontOfSize:10];
        badge.textColor = [UIColor whiteColor];
        badge.backgroundColor = [UIColor colorWithRed:1 green:0.35 blue:0.30 alpha:1];
        badge.textAlignment = NSTextAlignmentCenter;
        badge.layer.cornerRadius = 8;
        badge.layer.masksToBounds = YES;
        badge.hidden = YES;
        [scroll addSubview:badge];
        self.badges[tab[@"id"]] = badge;
    }
    self.toolbar = bar;
    [self layoutChips];
    [self refreshChipStyles];
    [self refreshPetLabel];
}

/// 工具条上的按钮（宠物 + 胶囊）按「按钮间距」「胶囊宽度」重新排一遍。
/// 以前间距固定 7pt、胶囊宽 30+字数*14 写死，想要宽一点/密一点只能改代码。
- (void)layoutChips {
    @try {
        UIScrollView *scroll = self.barScroll;
        if (!scroll) return;
        CGFloat gap = MAX(0.0, MIN(24.0, JBDoublePref(@"skinChipGap", 7.0)));
        CGFloat pad = MAX(18.0, MIN(60.0, JBDoublePref(@"skinChipPad", 30.0)));
        CGFloat x = 8;
        if (self.petFace) {
            self.petFace.frame = CGRectMake(x, 5, 32, 32);
            x += 38;
            self.petLabel.frame = CGRectMake(x, 4, 76, 34);
            x += 80;
        }
        for (NSDictionary *tab in JBOrderedTabs()) {
            NSString *tid = tab[@"id"];
            UIButton *chip = self.chips[tid];
            if (!chip) continue;
            NSString *name = chip.currentTitle ?: tab[@"name"];
            CGFloat w = pad + name.length * 14.0;
            chip.frame = CGRectMake(x, 7, w, 28);
            chip.layer.cornerRadius = 14;
            UILabel *badge = self.badges[tid];
            badge.frame = CGRectMake(x + w - 9, 1, 16, 16);
            x += w + gap;
        }
        scroll.contentSize = CGSizeMake(x + 4, kToolbarH);
    } @catch (id e) { JBLog(@"layoutChips 异常: %@", e); }
}

- (void)refreshChipStyles {
    BOOL dark = [self isDark];
    for (NSString *tid in self.chips) {
        UIButton *chip = self.chips[tid];
        BOOL on = [self.openTab isEqualToString:tid];
        chip.backgroundColor = on ? [self themePrimaryColor]
                                  : (dark ? [UIColor colorWithWhite:1 alpha:0.10]
                                          : [UIColor colorWithWhite:0.96 alpha:1]);
        chip.layer.borderColor = on ? [UIColor clearColor].CGColor
                                    : [UIColor colorWithWhite:dark ? 0.35 : 0.85 alpha:1].CGColor;
        [chip setTitleColor:on ? [UIColor whiteColor]
                               : (dark ? [UIColor whiteColor] : [UIColor darkGrayColor])
                   forState:UIControlStateNormal];
    }
}

- (void)chipTapped:(UIButton *)sender {
    [self toggleTab:sender.accessibilityIdentifier];
}

- (void)setBadge:(NSString *)tab count:(NSInteger)count {
    UILabel *badge = self.badges[tab];
    if (!badge) return;
    badge.hidden = count <= 0;
    badge.text = count > 99 ? @"99" : [NSString stringWithFormat:@"%ld", (long)count];
}

#pragma mark - 面板容器

- (void)toggleTab:(NSString *)tab {
    @try {
        if ([self.openTab isEqualToString:tab]) { [self closePanel]; return; }
        self.openTab = tab;
        BOOL dark = [self isDark];
        if (!self.panel) {
            self.panel = [[UIView alloc] init];
            self.panelTitle = [[UILabel alloc] initWithFrame:CGRectMake(14, 6, 200, 20)];
            self.panelTitle.font = [UIFont boldSystemFontOfSize:14];
            self.panelSub = [[UILabel alloc] initWithFrame:CGRectMake(14, 25, 300, 16)];
            self.panelSub.font = [UIFont systemFontOfSize:11];
            self.panelSub.textColor = [UIColor grayColor];
            UIButton *close = [UIButton buttonWithType:UIButtonTypeCustom];
            [close setTitle:@"关闭" forState:UIControlStateNormal];
            close.titleLabel.font = [UIFont systemFontOfSize:13];
            [close setTitleColor:JBPrimaryColor() forState:UIControlStateNormal];
            close.frame = CGRectMake(0, 4, 56, 36);
            close.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin;
            [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
            close.tag = 777;
            self.panelContent = [[UIView alloc] init];
            [self.panel addSubview:self.panelTitle];
            [self.panel addSubview:self.panelSub];
            [self.panel addSubview:close];
            [self.panel addSubview:self.panelContent];
        }
        self.panel.backgroundColor = dark ? [UIColor colorWithRed:0.16 green:0.16 blue:0.20 alpha:0.98]
                                          : [UIColor colorWithWhite:0.985 alpha:0.98];
        self.panelTitle.textColor = dark ? [UIColor whiteColor] : [UIColor blackColor];
        // 面板内容按展开后的尺寸建：先定 panelContent 尺寸再填内容
        CGFloat hostW = UIScreen.mainScreen.bounds.size.width;
        self.panelContent.frame = CGRectMake(0, 44, hostW, kPanelH - 44);
        for (UIView *v in [self.panelContent.subviews copy]) [v removeFromSuperview];
        [self buildPanelContent:tab into:self.panelContent];
        if (self.hostMode) {
            UIView *host = JBKeyWindow();
            if (!host) { [self closePanel]; return; }
            if (self.panel.superview != host) [host addSubview:self.panel];
            [host bringSubviewToFront:self.panel];
            [self layoutBars];
        } else {
            [self showPanelOverlay];
        }
        [self refreshChipStyles];
        JBLogForce(@"panel open tab=%@ overlay=%d", tab, (int)!self.hostMode);
    } @catch (id e) {
        JBLogForce(@"toggleTab %@ 异常: %@", tab, e);
        [self closePanel];
    }
}

// 面板开着就地重画内容：只清 panelContent 再重填，窗口不藏不显，不会闪。
- (void)rebuildPanelContent {
    @try {
        if (!self.openTab || !self.panel || !self.panelContent) return;
        CGFloat w = UIScreen.mainScreen.bounds.size.width;
        for (UIView *v in [self.panelContent.subviews copy]) [v removeFromSuperview];
        self.panelContent.frame = CGRectMake(0, 44, w, kPanelH - 44);
        [self buildPanelContent:self.openTab into:self.panelContent];
        if (self.hostMode) [self layoutBars];
        else [self layoutPanelOverlay];
        [self refreshChipStyles];
        JBLogForce(@"panel rebuild tab=%@", self.openTab);
    } @catch (id e) { JBLogForce(@"rebuildPanelContent 异常: %@", e); }
}

- (void)closePanel {
    BOOL wasOpen = self.openTab != nil;
    self.openTab = nil;
    self.panel.hidden = YES;
    [self.panel removeFromSuperview];
    self.panelWindow.hidden = YES;
    [self refreshChipStyles];
    if (wasOpen) JBLogForce(@"panel close");
    if (self.hostMode) [self layoutBars];
}

#pragma mark - 面板浮层（压在所有窗口之上，不被键盘盖住）

- (UIWindow *)ensurePanelWindow {
    if (self.panelWindow) return self.panelWindow;
    UIWindowScene *scene = nil;
    UIResponder *cr = self.currentResponder;
    UIWindow *hostWin = [cr isKindOfClass:UIView.class] ? ((UIView *)cr).window : nil;
    if (!hostWin) hostWin = JBKeyWindow();
    if ([hostWin.window isKindOfClass:UIWindowScene.class]) scene = (UIWindowScene *)hostWin.window;
    if (!scene) {
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if ([s isKindOfClass:UIWindowScene.class] &&
                s.activationState == UISceneActivationStateForegroundActive) {
                scene = (UIWindowScene *)s; break;
            }
        }
    }
    if (!scene) return nil;
    UIWindow *w = [[UIWindow alloc] initWithWindowScene:scene];
    w.frame = scene.coordinateSpace.bounds;
    // 键盘窗口就在同一个 scene 里、windowLevel 很高；比它再高一层才能盖住键盘。
    CGFloat top = 0;
    for (UIWindow *other in scene.windows) top = MAX(top, other.windowLevel);
    w.windowLevel = top + 1;
    w.backgroundColor = [UIColor clearColor];
    w.rootViewController = [[JBPassThroughRootVC alloc] init];
    w.hidden = YES;
    self.panelWindow = w;
    JBLogForce(@"面板浮层窗口已建 level=%.0f scene=%@", w.windowLevel, NSStringFromClass(scene.class));
    return w;
}

- (void)showPanelOverlay {
    @try {
        UIWindow *w = [self ensurePanelWindow];
        if (!w) { JBLogForce(@"面板浮层：没拿到 windowScene"); return; }
        if (w.windowScene) {   // 键盘窗口可能是在这之后才挂进来的，每次重算层级
            CGFloat top = 0;
            for (UIWindow *other in w.windowScene.windows)
                if (other != w) top = MAX(top, other.windowLevel);
            if (top + 1 > w.windowLevel) w.windowLevel = top + 1;
        }
        self.panel.hidden = NO;
        if (self.panel.superview != w.rootViewController.view)
            [w.rootViewController.view addSubview:self.panel];
        [self layoutPanelOverlay];
        w.hidden = NO;
    } @catch (id e) { JBLogForce(@"showPanelOverlay 异常: %@", e); }
}
- (void)layoutPanelOverlay {
    @try {
        UIWindow *w = self.panelWindow;
        if (!w || !self.panel) return;
        CGFloat wd = UIScreen.mainScreen.bounds.size.width;
        CGFloat scrH = UIScreen.mainScreen.bounds.size.height;

        // 键盘顶边（屏幕坐标）；面板底部离工具条留 10pt，不贴着工具条
        CGFloat kbY = self.keyboardFrame.origin.y;
        if (kbY <= 0 || kbY >= scrH) kbY = scrH - 291;
        // 小屏（SE 一类）上 300pt 会和工具条打架，按可用高度自适应
        CGFloat maxH = kbY - 44.0 - kToolbarH - 10.0;
        CGFloat h = kPanelH;
        if (maxH > 0 && h > maxH) h = MAX(180.0, maxH);
        CGFloat y = kbY - kToolbarH - 10.0 - h;
        if (y < 44) y = 44;                     // 不顶到状态栏/刘海
        CGRect pf = CGRectMake(0, y, wd, h);

        // 关键：浮层窗口只占面板那一块。工具条/键盘/App 上的触摸天然落到下层窗口，
        // 所以同一个标签能直接再点一次收起（整屏浮层会把这一层触摸吃掉）。
        w.frame = pf;
        w.rootViewController.view.frame = CGRectMake(0, 0, wd, h);
        self.panel.frame = CGRectMake(0, 0, wd, h);
        self.panel.hidden = NO;
        self.panel.layer.cornerRadius = 16.0;
        self.panel.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
        self.panelContent.frame = CGRectMake(0, 44, wd, h - 44);
        UIButton *close = [self.panel viewWithTag:777];
        close.frame = CGRectMake(wd - 60, 4, 56, 36);
    } @catch (id e) {}
}
- (void)startTimer {
    [self.timer invalidate];
    __weak typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.35 repeats:YES block:^(NSTimer *t) {
        [weakSelf tick];
    }];
}

- (void)tick {
    @try {
        if (!self.keyboardVisible && !self.hostMode) return;
        if (!JBBoolPref(@"enabled", YES)) { [self detach]; return; }
        // 密码框在 accessory getter 处就只返回 App 原 accessory、工具条根本不上屏；
        // 这里再兜底：字段中途变密码框时关面板、不计数不存草稿。
        if ([self isSecureField]) { if (self.openTab) [self closePanel]; return; }

        NSString *ctx = [self proxy].documentContextBeforeInput ?: @"";
        [self countTyping:ctx];
        if (JBBoolPref(@"featShortcut", YES)) [self checkShortcut:ctx];
        if (JBBoolPref(@"featDraft", YES)) [self saveDraftIfNeeded:NO];
        // 皮肤只作用于季伯工具条/面板自身（系统键盘层改不了输入法按键）。
        // 只在配色/透明度/圆角/字号/背景图真的变了才重刷：以前每 1.2 秒无条件刷一次，
        // 会把渐变层和圆角反复重建，看起来就是抽风一样的闪烁。
        if (JBBoolPref(@"featSkin", YES)) {
            NSString *sig = [NSString stringWithFormat:@"%d|%.0f|%.2f|%.2f|%@|%d",
                (int)JBDoublePref(@"skinStyle", 0),
                JBDoublePref(@"skinCornerRadius", 12),
                JBDoublePref(@"skinOpacity", 0.92),
                JBDoublePref(@"skinFontScale", 1.0),
                JBStringPref(@"skinBgImagePath") ?: @"",
                (int)[self isDark]];
            if (![sig isEqualToString:self.lastSkinSig ?: @""]) {
                self.lastSkinSig = sig;
                self.lastSkinAt = [NSDate date].timeIntervalSince1970;
                [self applySkin];
            }
        }
        // 徽标（读共享文件，限流 1 秒一次）
        if ([NSDate date].timeIntervalSince1970 - self.lastBadgeAt > 1.0) {
            self.lastBadgeAt = [NSDate date].timeIntervalSince1970;
            [self setBadge:@"code" count:JBBoolPref(@"featCode", YES) ? (NSInteger)[self validCodes].count : 0];
            [self setBadge:@"draft" count:JBBoolPref(@"featDraft", YES) ? (NSInteger)[self validDrafts].count : 0];
        }
        if (JBBoolPref(@"featTypo", YES) &&
            [NSDate date].timeIntervalSince1970 - self.lastTypoAt > 0.7) {
            self.lastTypoAt = [NSDate date].timeIntervalSince1970;
            self.cachedTypos = [self scanTypos:ctx];
        }
        [self setBadge:@"typo" count:(NSInteger)self.cachedTypos.count];
        if (self.statsDirty &&
            [NSDate date].timeIntervalSince1970 - self.lastStatsFlush > 2.0)
            [self saveStats];
        [self refreshPetLabel];
    } @catch (id e) {
        JBLog(@"tick 异常: %@", e);
    }
}

#pragma mark - 打字统计小宠物

- (NSString *)todayKey {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"yyyy-MM-dd";
    return [df stringFromDate:[NSDate date]];
}

- (void)loadStats {
    NSDictionary *s = JBSharedGet(@"stats");        // 设置 App 也要读同一份
    if (![s isKindOfClass:[NSDictionary class]]) s = JBReadJSON(@"stats.json");
    self.stats = s ? [s mutableCopy] : [NSMutableDictionary dictionary];
    if (![self.stats[@"date"] isEqualToString:[self todayKey]]) {
        self.stats[@"date"] = [self todayKey];
        self.stats[@"today"] = @0;
    }
    if (!self.stats[@"total"]) self.stats[@"total"] = @0;
}

- (void)saveStats {
    self.statsDirty = NO;
    self.lastStatsFlush = [NSDate date].timeIntervalSince1970;
    JBWriteJSON(@"stats.json", self.stats);
    JBSharedSet(@"stats", self.stats);
}

- (NSInteger)petLevel {
    NSInteger total = [self.stats[@"total"] integerValue];
    NSArray<NSNumber *> *marks = @[@0, @200, @600, @1500, @3000, @6000, @12000, @25000, @50000, @100000];
    NSInteger lv = 1;
    for (NSNumber *m in marks) if (total >= m.integerValue) lv = [marks indexOfObject:m] + 1;
    return lv;
}

- (NSDictionary *)petStats {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    while (self.typeStamps.count && now - self.typeStamps.firstObject.doubleValue > 60)
        [self.typeStamps removeObjectAtIndex:0];
    return @{@"today": self.stats[@"today"] ?: @0,
             @"total": self.stats[@"total"] ?: @0,
             @"level": @([self petLevel]),
             @"combo": @(self.combo),
             @"speed": @(self.typeStamps.count)}; // 近 60 秒字数 ≈ 字/分钟
}

- (void)countTyping:(NSString *)ctx {
    if (self.selfInserting) { self.lastContext = ctx; return; }
    if (!JBBoolPref(@"featPet", YES)) { self.lastContext = ctx; return; }
    if (ctx.length > self.lastContext.length && [ctx hasPrefix:self.lastContext]) {
        NSInteger added = (NSInteger)ctx.length - (NSInteger)self.lastContext.length;
        if (added > 0 && added < 200) {
            if (![self.stats[@"date"] isEqualToString:[self todayKey]]) {
                self.stats[@"date"] = [self todayKey];
                self.stats[@"today"] = @0;
            }
            self.stats[@"today"] = @([self.stats[@"today"] integerValue] + added);
            self.stats[@"total"] = @([self.stats[@"total"] integerValue] + added);
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            self.combo = (now - self.lastTypeAt < 2.5) ? self.combo + added : added;
            self.lastTypeAt = now;
            for (NSInteger i = 0; i < MIN(added, 20); i++)
                [self.typeStamps addObject:@(now)];
            self.statsDirty = YES;   // 每敲一个字就写一次文件太重，合并到 tick 里落盘
            [self bouncePet];
        }
    } else if (ctx.length < self.lastContext.length) {
        self.combo = 0;
    }
    self.lastContext = ctx;
}

- (void)refreshPetLabel {
    if (!self.petLabel) return;
    NSDictionary *s = [self petStats];
    NSInteger combo = [s[@"combo"] integerValue];
    if (combo >= 20) {
        self.petLabel.text = [NSString stringWithFormat:@"Lv.%@ 连击x%ld\n今日 %@ 字",
                              s[@"level"], (long)combo, s[@"today"]];
        self.petLabel.textColor = JBAccentColor();
        if (!self.petFace.highlighted) {
            self.petFace.highlighted = YES;
            self.petFace.image = JBPetImage(JBPetKind(), YES);
        }
    } else {
        self.petLabel.text = [NSString stringWithFormat:@"Lv.%@\n今日 %@ 字", s[@"level"], s[@"today"]];
        BOOL dark = [self isDark];
        self.petLabel.textColor = dark ? [UIColor whiteColor] : [UIColor darkGrayColor];
        if (self.petFace.highlighted) {
            self.petFace.highlighted = NO;
            self.petFace.image = JBPetImage(JBPetKind(), NO);
        }
    }
}

// 每敲一下宠物蹦一下；点它也会蹦，纯表情反馈，不改任何数据
/// 长按小宠物：按 JBPetTable() 顺序换下一只，不弹设置页也能挑形象
- (void)petLongPressed:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    @try {
        NSArray<NSArray<NSString *> *> *table = JBPetTable();
        NSString *cur = JBPetKind();
        NSUInteger idx = 0;
        for (NSUInteger i = 0; i < table.count; i++)
            if ([table[i][0] isEqualToString:cur]) { idx = i; break; }
        NSString *next = table[(idx + 1) % table.count][0];
        CFPreferencesSetAppValue((__bridge CFStringRef)@"petKind",
                                 (__bridge CFPropertyListRef)next,
                                 (__bridge CFStringRef)JBPrefsDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBPrefsDomain);
        self.petFace.image = JBPetImage(next, NO);
        [self showToast:[NSString stringWithFormat:@"小宠物换成%@（长按继续换）", JBPetName(next)]];
    } @catch (id e) { JBLog(@"petLongPressed 异常: %@", e); }
}

- (void)bouncePet {
    if (!self.petFace) return;
    [UIView animateWithDuration:0.10 animations:^{
        self.petFace.transform = CGAffineTransformMakeScale(1.18, 0.92);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.16 animations:^{
            self.petFace.transform = CGAffineTransformIdentity;
        }];
    }];
}

- (void)petTapped {
    [self bouncePet];
    [self showToast:[NSString stringWithFormat:@"Lv.%@ · 今日 %@ 字",
                      [self petStats][@"level"], [self petStats][@"today"]]];
}

#pragma mark - 快捷输入码

- (NSDictionary<NSString *, NSString *> *)shortcutMap {
    NSMutableDictionary *map = [NSMutableDictionary dictionary];
    NSString *raw = JBStringPref(@"shortcutCodes");
    if (!raw.length) {
        raw = @"dz=请在设置→季伯键盘→快捷输入码里填你的地址\n"
              @"sjh=请在设置里填你的手机号\n"
              @"rq={date}\nsj={time}\nxq={week}";
    }
    for (NSString *line in [raw componentsSeparatedByString:@"\n"]) {
        NSRange eq = [line rangeOfString:@"="];
        if (eq.location == NSNotFound || eq.location == 0) continue;
        NSString *code = [[line substringToIndex:eq.location]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *value = [line substringFromIndex:eq.location + 1];
        if (code.length) map[code] = value;
    }
    return map;
}

- (NSString *)expandShortcutValue:(NSString *)value {
    NSDate *now = [NSDate date];
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
    NSMutableString *s = [value mutableCopy];
    df.dateFormat = @"yyyy年M月d日";
    [s replaceOccurrencesOfString:@"{date}" withString:[df stringFromDate:now]
                          options:0 range:NSMakeRange(0, s.length)];
    df.dateFormat = @"HH:mm";
    [s replaceOccurrencesOfString:@"{time}" withString:[df stringFromDate:now]
                          options:0 range:NSMakeRange(0, s.length)];
    df.dateFormat = @"EEEE";
    [s replaceOccurrencesOfString:@"{week}" withString:[df stringFromDate:now]
                          options:0 range:NSMakeRange(0, s.length)];
    return s;
}

- (void)checkShortcut:(NSString *)ctx {
    if (self.selfInserting || ctx.length < 2) return;
    if ([ctx isEqualToString:self.lastAutoContext]) return;
    NSDictionary *map = [self shortcutMap];
    NSString *best = nil;
    for (NSString *code in map) {
        if (code.length < 2 || code.length > ctx.length) continue;
        if (![ctx hasSuffix:code]) continue;
        // 码前必须是边界（开头/空格/标点），避免英文单词尾巴误触发
        if (ctx.length > code.length) {
            unichar before = [ctx characterAtIndex:ctx.length - code.length - 1];
            if ((before >= 'a' && before <= 'z') || (before >= 'A' && before <= 'Z') ||
                (before >= '0' && before <= '9')) continue;
        }
        if (!best || code.length > best.length) best = code;
    }
    if (!best) return;
    NSString *expansion = [self expandShortcutValue:map[best]];
    JBLog(@"快捷码展开 %@ -> %@", best, expansion);
    self.selfInserting = YES;
    for (NSUInteger i = 0; i < best.length; i++) [[self proxy] deleteBackward];
    [[self proxy] insertText:expansion];
    self.selfInserting = NO;
    self.lastContext = [self proxy].documentContextBeforeInput ?: @"";
    self.lastAutoContext = self.lastContext;
}

#pragma mark - 验证码 / 草稿 数据

- (NSArray<NSDictionary *> *)validCodes {
    NSArray *all = JBSharedGet(@"codes");           // 小助手写在共享域，沙盒里也能读到
    if (![all isKindOfClass:[NSArray class]]) all = JBReadJSON(@"codes.json");
    if (![all isKindOfClass:[NSArray class]]) return @[];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *c in all) {
        NSTimeInterval age = now - [c[@"time"] doubleValue];
        NSTimeInterval limit = [c[@"type"] isEqualToString:@"pickup"] ? 12 * 3600 : 600;
        if (age >= 0 && age < limit) [out addObject:c];
    }
    return [[out reverseObjectEnumerator] allObjects];
}

- (NSString *)foregroundApp {
    // 系统键盘层跑在宿主 App 里，自己就是前台 App，不用等小助手写文件
    NSString *own = NSBundle.mainBundle.bundleIdentifier;
    if (own.length && ![own isEqualToString:@"com.apple.springboard"]) return own;
    NSDictionary *fg = JBReadJSON(@"foreground.json");
    if ([fg isKindOfClass:[NSDictionary class]] &&
        [NSDate date].timeIntervalSince1970 - [fg[@"time"] doubleValue] < 300 &&
        [fg[@"bundleId"] isKindOfClass:[NSString class]] && [fg[@"bundleId"] length])
        return fg[@"bundleId"];
    return @"unknown";
}

- (void)saveDraftIfNeeded:(BOOL)force {
    @try {
        if (!JBBoolPref(@"featDraft", YES) || [self isSecureField]) return;
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (!force && now - self.lastDraftSaveAt < 2.0) return;
        NSString *before = [self proxy].documentContextBeforeInput ?: @"";
        NSString *after = [self proxy].documentContextAfterInput ?: @"";
        NSString *full = [before stringByAppendingString:after];
        if (full.length < 4 || [full isEqualToString:self.lastDraftText]) return;
        self.lastDraftSaveAt = now;
        self.lastDraftText = full;
        id sharedDrafts = JBSharedGet(@"drafts");
        if (![sharedDrafts isKindOfClass:[NSDictionary class]]) sharedDrafts = JBReadJSON(@"drafts.json");
        NSMutableDictionary *drafts = [sharedDrafts mutableCopy] ?: [NSMutableDictionary dictionary];
        NSString *app = [self foregroundApp];
        drafts[app] = @{@"app": app, @"text": full, @"time": @(now)};
        // 清过期 + 限量
        for (NSString *k in [drafts.allKeys copy]) {
            if (now - [drafts[k][@"time"] doubleValue] > 24 * 3600) [drafts removeObjectForKey:k];
        }
        while (drafts.count > 30) {
            NSString *oldest = nil; NSTimeInterval ot = now;
            for (NSString *k in drafts)
                if ([drafts[k][@"time"] doubleValue] < ot) { ot = [drafts[k][@"time"] doubleValue]; oldest = k; }
            if (!oldest) break;
            [drafts removeObjectForKey:oldest];
        }
        JBWriteJSON(@"drafts.json", drafts);
        JBSharedSet(@"drafts", drafts);              // 设置页「清空草稿」也靠这份
        JBLog(@"草稿已存 app=%@ len=%lu", app, (unsigned long)full.length);
    } @catch (id e) { JBLog(@"saveDraft 异常: %@", e); }
}

- (NSArray<NSDictionary *> *)validDrafts {
    id shared = JBSharedGet(@"drafts");
    NSDictionary *drafts = [shared isKindOfClass:[NSDictionary class]] ? shared : JBReadJSON(@"drafts.json");
    if (![drafts isKindOfClass:[NSDictionary class]]) return @[];
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *k in drafts) {
        NSDictionary *d = drafts[k];
        if (now - [d[@"time"] doubleValue] < 24 * 3600 && [d[@"text"] length] >= 4)
            [out addObject:d];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [b[@"time"] compare:a[@"time"]];
    }];
    return out;
}

#pragma mark - 错别字检查

- (NSArray<NSArray<NSString *> *> *)typoRules {
    static NSArray *rules;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        rules = @[
            // 的地得
            @[@"慢慢得", @"慢慢地"], @[@"认真得", @"认真地"], @[@"高兴得", @"高兴地"],
            @[@"激动得", @"激动地"], @[@"仔细得", @"仔细地"], @[@"飞快得", @"飞快地"],
            @[@"跑的快", @"跑得快"], @[@"说的好", @"说得好"], @[@"做的对", @"做得对"],
            @[@"看的见", @"看得见"], @[@"听的见", @"听得见"], @[@"走的慢", @"走得慢"],
            @[@"写的好看", @"写得好看"], @[@"玩的开心", @"玩得开心"],
            // 在再
            @[@"在也不", @"再也不"], @[@"明天在说", @"明天再说"], @[@"以后在", @"以后再"],
            @[@"在来一次", @"再来一次"], @[@"一在强调", @"一再强调"], @[@"在试一次", @"再试一次"],
            @[@"再这里", @"在这里"], @[@"再家", @"在家"], @[@"再学校", @"在学校"],
            @[@"再公司", @"在公司"], @[@"再路上", @"在路上"], @[@"再哪里", @"在哪里"],
            // 做作 / 帐账 / 其它高频
            @[@"做为", @"作为"], @[@"作事", @"做事"], @[@"作饭", @"做饭"],
            @[@"作作业", @"做作业"], @[@"帐号", @"账号"], @[@"帐本", @"账本"],
            @[@"以经", @"已经"], @[@"既使", @"即使"], @[@"即然", @"既然"],
            @[@"按装", @"安装"], @[@"坐位", @"座位"], @[@"渡过难关", @"度过难关"],
            @[@"必需品", @"必需品"], @[@"精典", @"经典"], @[@"防碍", @"妨碍"],
            @[@"甘败下风", @"甘拜下风"], @[@"一愁莫展", @"一筹莫展"], @[@"再接再励", @"再接再厉"],
            @[@"迫不急待", @"迫不及待"], @[@"名信片", @"明信片"], @[@"水笼头", @"水龙头"],
        ];
    });
    return rules;
}

- (NSArray<NSDictionary *> *)scanTypos:(NSString *)ctx {
    if (ctx.length < 2) return @[];
    NSString *scan = ctx.length > 300 ? [ctx substringFromIndex:ctx.length - 300] : ctx;
    NSUInteger offset = ctx.length - scan.length;
    NSMutableArray *out = [NSMutableArray array];
    for (NSArray<NSString *> *rule in [self typoRules]) {
        NSString *wrong = rule[0], *right = rule[1];
        if ([wrong isEqualToString:right]) continue;
        NSRange search = NSMakeRange(0, scan.length);
        while (YES) {
            NSRange r = [scan rangeOfString:wrong options:0 range:search];
            if (r.location == NSNotFound) break;
            [out addObject:@{@"wrong": wrong, @"right": right,
                             @"loc": @(offset + r.location), @"len": @(r.length)}];
            NSUInteger next = r.location + r.length;
            if (next >= scan.length) break;
            search = NSMakeRange(next, scan.length - next);
        }
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"loc"] compare:b[@"loc"]];
    }];
    return out;
}

- (NSArray<NSDictionary *> *)typoSuggestions {
    return self.cachedTypos ?: @[];
}

- (void)applyTypoFix:(NSDictionary *)s {
    @try {
        NSString *ctx = [self proxy].documentContextBeforeInput ?: @"";
        NSUInteger loc = [s[@"loc"] unsignedIntegerValue];
        NSUInteger len = [s[@"len"] unsignedIntegerValue];
        if (loc + len > ctx.length) { [self showToast:@"原文已变化，重新检查"]; return; }
        if (![[ctx substringWithRange:NSMakeRange(loc, len)] isEqualToString:s[@"wrong"]]) {
            [self showToast:@"原文已变化，重新检查"];
            return;
        }
        NSString *suffix = [ctx substringFromIndex:loc + len];
        NSUInteger deleteCount = ctx.length - loc;
        if (deleteCount > 500) { [self showToast:@"太长了，手动改一下"]; return; }
        self.selfInserting = YES;
        for (NSUInteger i = 0; i < deleteCount; i++) [[self proxy] deleteBackward];
        [[self proxy] insertText:[s[@"right"] stringByAppendingString:suffix]];
        self.selfInserting = NO;
        self.lastContext = [self proxy].documentContextBeforeInput ?: @"";
        self.cachedTypos = [self scanTypos:self.lastContext];
        [self setBadge:@"typo" count:(NSInteger)self.cachedTypos.count];
        [self showToast:@"已修正"];
        if ([self.openTab isEqualToString:@"typo"]) [self toggleTab:@"typo"], [self toggleTab:@"typo"];
    } @catch (id e) {
        self.selfInserting = NO;
        JBLog(@"applyTypoFix 异常: %@", e);
    }
}

@end

#pragma mark - 进程自检 + Hook（系统键盘层）

// 注入过滤是显式 App bundle id 名单（见 JiBoKeyboard.plist，安装时由 postinst 按本机 App 重写）；这些进程不挂工具条：
// SpringBoard（小助手单独负责）、设置 App、键盘扩展 appex 本身（避免双份）。
static BOOL JBShouldRunInProcess(void) {
    static BOOL should = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSString *path = NSBundle.mainBundle.bundlePath ?: @"";
        should = ![bid isEqualToString:@"com.apple.springboard"] &&
                 ![bid isEqualToString:@"com.apple.Preferences"] &&
                 ![path hasSuffix:@".appex"];
    });
    return should;
}

static UIView *JBAccessoryForResponder(UIResponder *responder, UIView *original) {
    @try {
        // 每个进程只写一次：证明 hook 真的被系统调到了（还是没注入/没触发）
        static BOOL loggedFirstHook = NO;
        if (!loggedFirstHook) {
            loggedFirstHook = YES;
            JBLogForce(@"首个 inputAccessoryView 回调 responder=%@ hadOriginal=%d",
                       NSStringFromClass(responder.class), original != nil);
        }
        if (!JBShouldRunInProcess()) return original;
        if (!JBBoolPref(@"enabled", YES)) return original;       // 总开关关：原样返回
        BOOL secure = [responder respondsToSelector:@selector(isSecureTextEntry)] &&
                      [(id)responder isSecureTextEntry];
        if (secure) {
            JBLog(@"accessory skip secure responder=%@", NSStringFromClass(responder.class));
            return original; // 密码框不挂工具条
        }
        return [[JBKeyboardManager shared] accessoryViewForResponder:responder
                                                            original:original];
    } @catch (id e) {
        JBLogForce(@"inputAccessoryView hook 异常: %@", e);
        return original;
    }
}

// UISearchBar 的输入框是 UITextField 子类，天然覆盖。
%hook UITextField
- (UIView *)inputAccessoryView {
    return JBAccessoryForResponder(self, %orig);
}
%end

%hook UITextView
- (UIView *)inputAccessoryView {
    return JBAccessoryForResponder(self, %orig);
}
%end

// WKWebView 网页输入框的第一响应者是私有 WKContentView，运行时查到才 swizzle，
// 查不到就跳过（网页输入框没有工具条，不影响其它 App）。
static IMP gWKOrigAccessoryIMP = NULL;
static UIView *JBWKInputAccessoryView(id self, SEL _cmd) {
    UIView *original = gWKOrigAccessoryIMP
        ? ((UIView *(*)(id, SEL))gWKOrigAccessoryIMP)(self, _cmd) : nil;
    return JBAccessoryForResponder((UIResponder *)self, original);
}
static void JBHookWKContentView(void) {
    @try {
        Class cls = NSClassFromString(@"WKContentView");
        if (!cls) return;
        Method m = class_getInstanceMethod(cls, @selector(inputAccessoryView));
        if (!m) return;
        gWKOrigAccessoryIMP = method_getImplementation(m);
        method_setImplementation(m, (IMP)JBWKInputAccessoryView);
        JBLogForce(@"WKContentView inputAccessoryView 已 hook");
    } @catch (id e) {
        JBLogForce(@"WKContentView hook 异常: %@", e);
    }
}

static void JBPrefsChangedCallback(CFNotificationCenterRef center, void *observer,
                                   CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    [[JBKeyboardManager shared] reloadPrefs];
}

%ctor {
    @autoreleasepool {
        @try {
            // 0.3.1：每个宿主 App 进程无条件写一行「进入」，用来判定 dylib 到底有没有被注入
            // （0.3.0 真机上一个 App 都没有加载行，无法区分「没注入」和「注入了但早退」）。
            NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
            NSString *bundlePath = NSBundle.mainBundle.bundlePath ?: @"";
            BOOL appLike = bid.length > 0 && ![bundlePath hasSuffix:@".appex"];
            BOOL run = JBShouldRunInProcess();
            if (appLike) {
                JBLogForce(@"季伯键盘本体 ctor 进入 app=%@ run=%d dir=%@", bid, (int)run, JBSharedDir());
            } else if (!run) {
                return;   // 守护进程/appex：不加载界面、不刷日志
            }
            if (!run) return;
            JBLogForce(@"季伯键盘本体加载（系统键盘层 0.3.1）app=%@ sharedDir=%@ filter=显式 Bundles 名单",
                       bid, JBSharedDir());
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                JBPrefsChangedCallback, (__bridge CFStringRef)JBPrefsChangedNotif,
                NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            JBHookWKContentView();
            NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
            [nc addObserverForName:UIKeyboardWillShowNotification object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *n) {
                CGRect f = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
                [[JBKeyboardManager shared] noteKeyboardWillShow:f];
            }];
            [nc addObserverForName:UIKeyboardWillChangeFrameNotification object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *n) {
                CGRect f = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
                if (f.origin.y >= UIScreen.mainScreen.bounds.size.height) return;
                [[JBKeyboardManager shared] noteKeyboardWillShow:f];
            }];
            [nc addObserverForName:UIKeyboardWillHideNotification object:nil
                             queue:NSOperationQueue.mainQueue
                        usingBlock:^(NSNotification *n) {
                [[JBKeyboardManager shared] noteKeyboardWillHide];
            }];
        } @catch (id e) {}
    }
}
