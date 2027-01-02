#import "JBManager.h"
#import "../Shared/JBPet.h"
#import <objc/runtime.h>

// 季伯键盘本体 0.3.0：系统键盘层路线。
// 真机已证明 RootHide 注入不进微信输入法键盘扩展 appex，宿主窗口悬浮模式也不稳。
// 现在注入宿主 App（Filter/Bundles 显式 bundle id 名单，安装时按本机 App 生成；
// 0.3.0 试过「不写 Filter 全进程注入」，roothide 端一个 App 都没进），hook 输入框的 inputAccessoryView，
// 把季伯工具条拼在 App 原 accessory 下方、任意键盘（系统/微信输入法）上方。
// 文字上屏走当前第一响应者的 UITextInput 通道。

static const CGFloat kToolbarH = 42.0;      // 单排高度（默认）
static const CGFloat kPanelH = 300.0;

static NSArray<NSDictionary *> *JBTabs(void) {
    return @[
        @{@"id": @"copy",    @"name": @"复制",   @"feat": @"featCopy",    @"act": @YES},
        @{@"id": @"paste",   @"name": @"粘贴",   @"feat": @"featPaste",   @"act": @YES},
        @{@"id": @"all",     @"name": @"全选",   @"feat": @"featSelectAll", @"act": @YES},
        @{@"id": @"clear",   @"name": @"清空",   @"feat": @"featClear",   @"act": @YES},
        @{@"id": @"quick",   @"name": @"快捷",   @"feat": @"featShortcut"},
        @{@"id": @"clip",    @"name": @"剪贴板", @"feat": @"featClip"},
        @{@"id": @"code",    @"name": @"验证码", @"feat": @"featCode"},
        @{@"id": @"notif",   @"name": @"通知",   @"feat": @"featNotif"},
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

// App 自己设的 inputAccessoryViewController 记在这个关联键上（见 Tweak.x 末尾的 hook）
static const void *kJBAccessoryVCKey = &kJBAccessoryVCKey;
static UIViewController *JBStashedAccessoryVC(UIResponder *responder) {
    UIViewController *vc = objc_getAssociatedObject(responder, kJBAccessoryVCKey);
    return [vc isKindOfClass:[UIViewController class]] ? vc : nil;
}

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

// ★ 0.3.46 全局兜底浮层：App 自身没有走 inputAccessoryView 那条路时用。
//   有些 App 的输入框根本不问系统要 accessory —— 自绘输入框、SwiftUI 的
//   .toolbar(placement:.keyboard)、网页输入框、第三方输入法自绘键盘，
//   系统一次都不会调用我们的 hook，accessory 通道整条是空的，
//   表现就是「这个 App 没有工具条」。
//   这里再挂一层只占工具条高度的独立窗口，位置固定贴键盘顶边，
//   不依赖任何 App 实现，所有 App 都有。
@property (nonatomic, strong, nullable) UIWindow *overlayWindow;
@property (nonatomic, assign) BOOL overlayActive;   // 当前工具条是不是挂在浮层上
// ★ 0.3.46：这一次键盘弹出期间，系统到底来没来要过 accessory。
//   这是「该不该用浮层」最可靠的判据 —— 比判断 App 类名/包名稳得多。
@property (nonatomic, assign) BOOL accessoryRequested;
@property (nonatomic, assign) NSTimeInterval keyboardShownAt;
@property (nonatomic, assign) BOOL chipLayoutBusy;   // 0.3.47：防止 layoutChips↔layoutOverlay 互调成环
@property (nonatomic, assign) NSInteger barRows;   // 0.3.47：工具条实际用了几排（1/2）
- (void)attachToHostWithKeyboardFrame:(CGRect)kbFrame;
- (void)buildToolbar;
- (void)startTimer;
- (void)saveDraftIfNeeded:(BOOL)force;
- (void)saveStats;
- (void)scheduleReloadInputViews;
- (void)bouncePet;
- (void)playPetAnim:(NSString *)kind;      // 打字时的小动作：跳/转/歪头/眨眼/抖一抖/鼓一下
- (void)floatPetText:(NSString *)text color:(UIColor *)color;   // 宠物头顶飘字
- (void)celebratePet;                     // 升级/大连击：放大 + 光晕 + 飘字
- (void)updatePetMood;                    // 长时间不敲字就打瞌睡（Zzz），一敲就醒
- (void)petLongPressed:(UILongPressGestureRecognizer *)g;   // 长按小宠物换下一只
- (void)petTapped;
- (void)layoutChips;                    // 按钮间距/胶囊宽度改了就地重排
- (void)removeStrayToolbars;            // 0.3.52：摘掉树上残留的旧工具条
- (CGFloat)toolbarHeight;               // 单排 42 / 双排 74（设置里「工具条双排」）
- (void)flashChip:(UIButton *)chip;      // 动作类胶囊点一下闪一下
- (NSString *)toolbarSig;               // 哪些胶囊该显示 + 顺序 + 间距的签名
- (BOOL)syncToolbar;                    // 设置里关了功能后，键盘上立刻把它摘掉
- (void)askHelperForPrefs;              // 沙盒里读不到设置，直接向小助手要
- (void)fillPanelContent:(NSString *)tab;   // 骨架之后异步填内容
- (void)layoutPanelOverlay;
- (void)showPanelOverlay;
- (UIWindow *)ensurePanelWindow;
// ★ 0.3.46 全局兜底浮层
- (void)ensureOverlayWindow;
- (BOOL)shouldUseOverlay;          // 该不该走浮层（钩子没挂上 / 宿主自绘输入框）
- (void)attachToOverlayIfNeeded;   // 键盘一弹就检查一次，需要就挂浮层
- (void)layoutOverlay;             // 贴键盘顶边摆工具条
- (void)detachOverlay;             // 收键盘 / 关总开关 / 换 App 时收掉
- (void)moveToolbarToHost:(UIView *)host;   // 工具条在两个通道之间搬家
@property (nonatomic, copy, nullable) NSString *lastPetLabelSig;   // 0.3.52：宠物文字签名
@property (nonatomic, assign) NSUInteger lastPetLabelLen;           // 0.3.54：上次字数文本长度
@property (nonatomic, copy, nullable) NSString *lastTypoScanCtx;     // 0.3.52：上次扫错别字时的原文
@property (nonatomic, copy, nullable) NSString *lastSkinSig;
@property (nonatomic, assign) BOOL statsDirty;              // 统计只标脏，按秒合并落盘
@property (nonatomic, copy, nullable) NSString *toolbarSigValue;
@property (nonatomic, assign) NSTimeInterval lastPrefsAsk;
@property (nonatomic, assign) NSTimeInterval lastStatsFlush;
@property (nonatomic, assign) NSTimeInterval lastPetAnimAt;
@property (nonatomic, assign) NSInteger lastComboMilestone;
@property (nonatomic, assign) NSInteger petLevelSeen;
@property (nonatomic, assign) BOOL petSleeping;
@property (nonatomic, weak, nullable) UILabel *petZzz;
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

/// ★ 0.3.46：全窗口找第一响应者。
/// 浮层模式下没有 accessory 挂载时记下的 responder，只能靠这一条找回来。
/// 只扫 keyWindow 不够 —— 分屏 / 弹窗 / 自定义窗口的 App 会把输入框放在别的窗口里，
/// 扫不到就等于「工具条能点但打不出字」。
static UIResponder *JBFindFirstResponderAnywhere(void) {
    @try {
        UIResponder *r = JBFindFirstResponder(JBKeyWindow());
        if (r) return r;
        for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
            if (![scene isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)scene).windows) {
                if (w.hidden || w.alpha <= 0.01) continue;
                UIResponder *f = JBFindFirstResponder(w);
                if (f) return f;
            }
        }
    } @catch (id e) {}
    return nil;
}

@implementation JBHostProxy
- (UIResponder *)firstResponder {
    // 优先用 accessory 挂载时记录的输入框；失效时遍历视图树找 isFirstResponder。
    UIResponder *cur = [JBKeyboardManager shared].currentResponder;
    if (cur && cur.isFirstResponder) return cur;
    UIResponder *found = JBFindFirstResponderAnywhere();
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

#pragma mark - 全局兜底浮层窗口（0.3.46）

// 窗口只占「工具条那一块」，所以窗口外的一切触摸天然落到下层，不需要额外转发。
// 窗口内如果没有子视图接住（工具条隐藏/还没建），也要把触摸放下去。
@interface JBOverlayRootVC : UIViewController
@end
@implementation JBOverlayRootVC
- (void)loadView {
    JBPassThroughView *v = [[JBPassThroughView alloc] initWithFrame:CGRectZero];
    v.backgroundColor = [UIColor clearColor];
    self.view = v;
}
- (BOOL)prefersStatusBarHidden { return YES; }
- (UIStatusBarStyle)preferredStatusBarStyle { return UIStatusBarStyleDefault; }
// 绝不能成为 keyWindow：一旦成了，App 自己弹键盘时窗口归属会乱，
// 真机表现就是「用了工具条就收不起键盘」。
- (BOOL)canBecomeKeyWindow { return NO; }
@end

// 浮层窗口本身也禁止成为 keyWindow（继承 UIWindow 后同样要覆盖）
@interface JBOverlayWindow : UIWindow
@end
@implementation JBOverlayWindow
- (BOOL)canBecomeKeyWindow { return NO; }
- (BOOL)canBecomeFocused { return NO; }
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

/// 键盘自己的深浅：优先看当前输入框的 keyboardAppearance（微信/豆包这类会把键盘设成浅或深），
/// 没设或不支持时退回系统外观。工具条要跟键盘一个色，不能只看系统深浅。
- (BOOL)keyboardIsDark {
    UIResponder *r = self.currentResponder;
    if ([r conformsToProtocol:@protocol(UITextInputTraits)]) {
        @try {
            UIKeyboardAppearance a = [(id<UITextInputTraits>)r keyboardAppearance];
            if (a == UIKeyboardAppearanceDark) return YES;
            if (a == UIKeyboardAppearanceLight || a == UIKeyboardAppearanceDefault) return NO;
        } @catch (id e) {}
    }
    return [self isDark];
}

/// 实体键盘底色：浅色 ≈ #D1D4DA（系统键盘灰），深色 ≈ #2C2C2E。
- (UIColor *)keyboardBGColor {
    return [self keyboardIsDark]
        ? [UIColor colorWithRed:0.173 green:0.173 blue:0.180 alpha:1.0]
        : [UIColor colorWithRed:0.816 green:0.827 blue:0.855 alpha:1.0];
}
- (void)attachToHostWithKeyboardFrame:(CGRect)kbFrame {
    @try {
        if (!JBBoolPref(@"enabled", YES)) { [self detach]; return; }
        self.hostMode = YES; self.visible = YES; self.keyboardFrame = kbFrame;
        UIView *host = [self hostView];
        if (!host) return;
        if (!self.toolbar) [self buildToolbar];
        else [self syncToolbar];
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
        // ★ 0.3.46：浮层模式下 Toast 用独立小窗口显示，不挤占工具条窗口。
        //   （工具条窗口只在工具条那一块，多占高度会和面板浮层抢触摸。）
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

        UIView *host = JBKeyWindow();
        CGFloat toastY = 100;
        if (self.overlayActive && self.overlayWindow) {
            // 浮层模式：toast 挂在工具条窗口上，位置在工具条内部居中偏上不好看，
            // 直接用工具条窗口当宿主、放在窗口顶部（窗口只有 42pt 高，toast 30pt 放得下）
            host = self.overlayWindow.rootViewController.view;
            f.origin = CGPointMake((host.bounds.size.width - f.size.width) / 2.0,
                                   MAX(0, (host.bounds.size.height - f.size.height) / 2.0));
            toast.frame = f;
            toast.alpha = 0.96;
            [host addSubview:toast];
            [UIView animateWithDuration:0.3 delay:1.2 options:UIViewAnimationOptionCurveEaseOut
                             animations:^{ toast.alpha = 0; }
                             completion:^(BOOL done) { [toast removeFromSuperview]; }];
            return;
        }
        if (!host) return;
        if (self.accessoryContainer.window) {
            CGRect cf = [self.accessoryContainer convertRect:self.accessoryContainer.bounds
                                                       toView:nil];
            toastY = MAX(8, cf.origin.y - 38);
        } else if (self.keyboardFrame.origin.y > 0) {
            toastY = MAX(8, self.keyboardFrame.origin.y - [self toolbarHeight] - 38);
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
    if (self.toolbar && self.toolbar.superview == container) h += [self toolbarHeight];
    if (self.panel && self.panel.superview == container) h += [self panelHeight];
    return h;
}

- (UIView *)accessoryViewForResponder:(UIResponder *)responder original:(UIView *)original {
    @try {
        // ★ 0.3.57：这一层再挡一次。currentResponder / lastLoggedResponder 都是 weak 属性，
        //   给正在析构的对象赋 weak 会直接触发 libobjc 的 _objc_fatal（SIGABRT），
        //   @try 也接不住，所以必须在赋值之前判断。
        if (!responder) return original;
        BOOL inWindow = YES;
        if ([responder isKindOfClass:UIView.class]) inWindow = (((UIView *)responder).window != nil);
        // 同上：只有「已脱离且不是第一响应者」才是真在拆，这时一个 weak 都不建。
        if (!inWindow && ![responder isFirstResponder]) return original;
        BOOL responderChanged = (self.currentResponder != responder);
        // ★ 0.3.58：weak 赋值本身才是微信红包崩溃的触发点（weak_register_no_lock →
        //   _objc_fatal）。这个对象都还没进窗口，先别记它，免得踩到析构中的实例；
        //   工具条照样给它，等它进窗口后 UIKit 会再问一次，那时再记。
        if (inWindow) self.currentResponder = responder;
        self.visible = YES;
        self.hostMode = NO;
        // ★ 0.3.46：系统来要 accessory 了 —— 标记「这条通道通」，
        //   并收掉兜底浮层，避免两条都挂出现双份工具条。
        self.accessoryRequested = YES;
        [self detachOverlay];
        // ★ 0.3.58：通道接通这一刻就把浮层窗连同里面残留的工具条一起收干净，
        //   否则系统挂容器和浮层收窗之间那一拍会出现「两条工具条」。
        self.overlayWindow.hidden = YES;
        self.overlayActive = NO;

        JBAccessoryContainerView *container =
            objc_getAssociatedObject(responder, kJBContainerKey);

        // App 设的是 inputAccessoryViewController：把它的 view 当「原 accessory」合并进来，
        // 既保住 App 自己那条栏，又让季伯工具条挂上去。
        BOOL originalFromVC = NO;
        if (!original) {
            UIViewController *avc = JBStashedAccessoryVC(responder);
            UIView *av = avc ? avc.view : nil;
            if (av && av != container) { original = av; originalFromVC = YES; }
        }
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
            if (originalFromVC) {
                // VC 的 view 常是按 0 宽懒布局的，先给个满宽 + 自适应，避免合并后不显示
                original.autoresizingMask = UIViewAutoresizingFlexibleWidth;
                CGFloat w = container.bounds.size.width > 0 ? container.bounds.size.width
                                                            : UIScreen.mainScreen.bounds.size.width;
                original.frame = CGRectMake(0, 0, w, MAX(original.frame.size.height, 44));
            }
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
        [self removeStrayToolbars];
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
            self.toolbar.frame = CGRectMake(0, y, w, [self toolbarHeight]);
            y += [self toolbarHeight];
        }
        if (self.panel && self.panel.superview == container) {
            CGFloat ph = [self panelHeight];
            self.panel.frame = CGRectMake(0, y, w, ph);
            self.panelContent.frame = CGRectMake(0, 44, w, ph - 44);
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
    // ★ 0.3.46：只有「键盘从隐藏变成可见」才算新一轮会话。
    //   切表情键盘 / 切输入法 / 高度变化都会走同一条 willShow，
    //   以前无条件重置会把这个 App 已经确认过的通道状态抹掉，
    //   真机表现就是「切一次表情键盘，工具条就跳到浮层去了」。
    BOOL newSession = !self.keyboardVisible;
    self.keyboardVisible = YES;
    self.hidingKeyboard = NO;
    self.visible = YES;
    self.keyboardFrame = frame;
    if (newSession) {
        // 新一轮键盘弹出 —— 重置「这次有没有走 accessory」，
        // 否则上一个 App 的状态会残留，导致这里误判而漏挂/多挂。
        self.accessoryRequested = NO;
        self.keyboardShownAt = [NSDate date].timeIntervalSince1970;
        // ★ 0.3.46：浮层模式没有 accessory 回调顺手记 responder，这里主动抓一次。
        //   不抓的话工具条上的复制/粘贴/上屏全部找不到输入框。
        UIResponder *fr = JBFindFirstResponderAnywhere();
        if (fr && fr.isFirstResponder) self.currentResponder = fr;
    }
    if (newSession) {
        // 0.3.58：每次键盘弹出记一行通道诊断，下次再出现「某个 App 没工具条」
        // 直接看这行就知道是没注入、accessory 没被要、还是浮层没挂上。
        JBLogForce(@"键盘通道 app=%@ accessory=%d overlay=%d containerInWindow=%d responder=%@ kbY=%.0f",
                   NSBundle.mainBundle.bundleIdentifier ?: @"",
                   self.accessoryRequested, self.overlayActive,
                   (self.accessoryContainer.window != nil),
                   NSStringFromClass(self.currentResponder.class), frame.origin.y);
    }
    [self askHelperForPrefs];                      // 向小助手要最新设置（沙盒读不到文件）
    [self syncToolbar];                            // 设置里刚关掉的功能，键盘一弹就消失
    [self startTimer];
    [self tick];
    if (newSession) {
        // ★ 0.3.46：accessory 通道没通就上全局浮层。
        //   延迟一拍，让 UIKit 先走完 inputAccessoryView 那套（如果它要走的话），
        //   这样「该走 accessory 的 App」不会被浮层抢走，只有真的没挂上才兜底。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self attachToOverlayIfNeeded];
        });
    } else if (self.overlayActive) {
        [self layoutOverlay];                      // 键盘变高变矮，工具条跟着挪
    }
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
    [self detachOverlay];                 // ★ 0.3.46：浮层跟着键盘一起收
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
        // ★ 0.3.56：barScroll / petFace / petLabel 必须一起清。
        //   以前只清 toolbar，barScroll 还指着旧 scrollView；之后任何一次
        //   layoutChips 走到 `if (!scroll || !self.toolbar) return` 就提前返回，
        //   把 chipLayoutBusy 永久卡在 YES，重建后胶囊全叠在 x=0。
        self.barScroll = nil;
        self.petFace = nil;
        self.petLabel = nil;
        self.chipLayoutBusy = NO;
        [self.chips removeAllObjects];
        [self.badges removeAllObjects];
        [self.accessoryContainer invalidateIntrinsicContentSize];
        // ★ 0.3.46：总开关关掉 / 拆卸时把兜底浮层一起收，
        //   否则会留下一层没有任何内容的空窗口挡着屏幕。
        [self detachOverlay];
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
                [self syncToolbar];   // 关掉的功能别还挂在工具条上
                return;
            }
            // 功能开关可能变了：拆掉工具条/面板重建，再让系统重新要 accessory
            self.openTab = nil;
            if (self.panel) { self.panel.hidden = YES; [self.panel removeFromSuperview]; self.panel = nil; }
            self.panelWindow.hidden = YES;   // 浮层跟着一起收，不然重建后面板会残留在屏幕上
            [self.toolbar removeFromSuperview]; self.toolbar = nil;
            // ★ 0.3.56：同 detach —— 只清 toolbar 会留下旧 barScroll，
            //   下一次 layoutChips 提前 return 时把锁卡死在 YES，
            //   重建出来的工具条一次都不排版，胶囊全叠在 x=0。
            self.barScroll = nil;
            self.petFace = nil;
            self.petLabel = nil;
            self.chipLayoutBusy = NO;
            [self.chips removeAllObjects];
            [self.badges removeAllObjects];
            self.overlayActive = NO;         // 工具条已销毁，浮层标记要跟着清
            UIResponder *r = self.currentResponder;
            if (r && r.isFirstResponder) [r reloadInputViews];
            // 浮层模式下 reloadInputViews 不会把工具条找回来，重建后补挂一次
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ [self attachToOverlayIfNeeded]; });
        } @catch (id e) { JBLog(@"reloadPrefs 异常: %@", e); }
    });
}

// ★ 0.3.49：面板高度不再固定 300。快捷输入码按条数算（三列紧凑卡片），
//   其余面板照旧 300，最后统一按「键盘顶边到状态栏之间还能用多高」夹一次。
//   目标是面板不越过屏幕中线去盖聊天内容。
- (CGFloat)panelHeight {
    CGFloat h = kPanelH;
    if ([self.openTab isEqualToString:@"quick"]) {
        NSUInteger n = [self shortcutMap].count;
        NSUInteger rows = n ? (n + 2) / 3 : 1;
        h = 44.0 + 10.0 + rows * 56.0 + 8.0;
        if (h < 132.0) h = 132.0;
    }
    CGFloat scrH = UIScreen.mainScreen.bounds.size.height;
    CGFloat kbY = self.keyboardFrame.origin.y;
    if (kbY <= 0 || kbY >= scrH) kbY = scrH - 291;
    CGFloat maxH = kbY - 44.0 - [self toolbarHeight] - 10.0;
    if (maxH > 0 && h > maxH) h = MAX(160.0, maxH);
    return h;
}

- (void)layoutBars {
    @try {
        if (self.hostMode) {
            UIView *host = JBKeyWindow();
            if (!host || !self.toolbar) return;
            CGFloat w = host.bounds.size.width;
            CGFloat kbY = self.keyboardFrame.origin.y;
            if (kbY <= 0 || kbY > host.bounds.size.height) kbY = host.bounds.size.height - 300;
            self.toolbar.frame = CGRectMake(0, kbY - [self toolbarHeight], w, [self toolbarHeight]);
            if (self.panel) {
                CGFloat ph = [self panelHeight];
                self.panel.frame = CGRectMake(0, kbY - [self toolbarHeight] - ph, w, ph);
                self.panelContent.frame = CGRectMake(0, 44, w, ph - 44);
            }
            return;
        }
        if (self.overlayActive) { [self layoutOverlay]; [self layoutPanelOverlay]; return; }
        [self layoutAccessory];
        [self layoutPanelOverlay];
    } @catch (id e) {}
}

#pragma mark - 工具条

// ★ 0.3.52：工具条唯一性保护。
//   真机有个别 App（AzTuT）里会出现「两条工具条叠在一起」：一条是 accessory 容器里
//   上一轮留下的旧条，另一条是浮层里新挂的。同一个 view 理论上一时间只能有一个父视图，
//   但换通道时容器的重建/复用在系统侧是异步的，旧条会有一小段时间还在树上。
//   这里直接扫整棵窗口树，把「不是当前 self.toolbar 的季伯工具条」全部摘掉。
static const NSInteger kJBToolbarTag = 0x4B4201;

- (void)stripDuplicateBarsIn:(UIView *)v {
    for (UIView *sub in [v.subviews copy]) {
        if (sub.tag == kJBToolbarTag && sub != self.toolbar) {
            [sub removeFromSuperview];
            JBLog(@"摘掉重复工具条");
            continue;
        }
        [self stripDuplicateBarsIn:sub];
    }
}

- (void)removeStrayToolbars {
    @try {
        if (!self.toolbar) return;
        self.toolbar.tag = kJBToolbarTag;
        for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
            if (![s isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)s).windows) [self stripDuplicateBarsIn:w];
        }
    } @catch (id e) {}
}

- (void)buildToolbar {
    BOOL dark = [self keyboardIsDark];
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 375, [self toolbarHeight])];
    // 跟随键盘底色（不是纯白/纯黑），看起来像键盘自带的一条工具栏
    bar.backgroundColor = [self keyboardBGColor];
    // 顶部不再加渐变细线（真机上就是一条紫色亮边，用户要求去掉）

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:bar.bounds];
    scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    scroll.showsHorizontalScrollIndicator = NO;
    [bar addSubview:scroll];
    self.barScroll = scroll;

    CGFloat x = 6;   // 0.3.53：与 layoutChips 用同一套偏移（6 / 34 / 70）
    // 小宠物：头像 + 等级/今日字数
    if (JBBoolPref(@"featPet", YES)) {
        self.petFace = [[UIImageView alloc] initWithFrame:CGRectMake(x, 5, 30, 30)];
        self.petFace.image = JBPetImage(JBPetKind(), NO);
        self.petFace.contentMode = UIViewContentModeScaleAspectFit;
        self.petFace.userInteractionEnabled = YES;
        [self.petFace addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(petTapped)]];
        [self.petFace addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(petLongPressed:)]];
        [scroll addSubview:self.petFace];
        x += 34;
        self.petLabel = [[UILabel alloc] initWithFrame:CGRectMake(x, 4, 66, 34)];
        self.petLabel.numberOfLines = 2;
        self.petLabel.adjustsFontSizeToFitWidth = YES;   // 0.3.51：区收窄了，字自动缩一点
        self.petLabel.minimumScaleFactor = 0.75;
        self.petLabel.font = [UIFont systemFontOfSize:10 weight:UIFontWeightMedium];
        self.petLabel.textColor = dark ? [UIColor whiteColor] : [UIColor darkGrayColor];
        [scroll addSubview:self.petLabel];
        x += 70;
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
    self.toolbarSigValue = [self toolbarSig];
    [self layoutChips];
    // 首次构建时容器可能按默认 42pt 定过高，双排要重新问一次高度
    if (self.accessoryContainer) {
        [self.accessoryContainer invalidateIntrinsicContentSize];
        [self scheduleReloadInputViews];
    }
    [self refreshChipStyles];
    [self refreshPetLabel];
}

- (CGFloat)toolbarHeight {
    // ★ 0.3.48：双排彻底删掉。
    //   真机上无论怎么算高度，承载工具条的那条输入栏都是系统给的固定高度，
    //   第二排必被裁在栏外（试过按实际排数反推高度、同步浮层窗口高度都没用）。
    //   现在恒为单排，按钮排不下就横向滑动，行为确定、不会再有半截内容。
    // ★ 0.3.57：高度可调（设置 → 按钮显示 → 工具条高度，36~48）。
    //   系统给 inputAccessoryView 的栏高有上限，超过 48 就会被裁，所以这里先夹住；
    //   浮层模式下没有这个限制，但为了两通道观感一致，也沿用同一个值。
    CGFloat h = JBDoublePref(@"toolbarHeight", kToolbarH);
    if (h < 36.0) h = 36.0;
    if (h > 48.0) h = 48.0;
    return h;
}

/// 工具条上的按钮（宠物 + 胶囊）按「按钮间距」「胶囊宽度」重新排一遍。
/// 以前间距固定 7pt、胶囊宽 30+字数*14 写死，想要宽一点/密一点只能改代码。
- (void)layoutChips {
    if (self.chipLayoutBusy) return;
    // ★★★★★ 0.3.56：置位之前先把「没东西可排」判掉。
    //   以前这两行写在置位之后，一旦 toolbar/barScroll 为 nil（reloadPrefs
    //   刚把 toolbar 置 nil、syncToolbar 重建到一半、浮层搬家途中），
    //   @try 里的 return 直接跳过了末尾的 self.chipLayoutBusy = NO，
    //   于是这个锁永远卡在 YES —— 之后每一次 layoutChips 都在第一行就 return，
    //   **所有胶囊永远停在 buildToolbar 给的初始 x=0**，十几个白胶囊叠成一坨，
    //   看上去就是截图里「通知」压着一团白块、后面的按钮全看不见。
    //   这是 0.3.53/0.3.54 反复「叠起来」的真正根因，那两次都在改占位判断，
    //   其实压根没排过版。
    if (!self.barScroll || !self.toolbar) return;
    self.chipLayoutBusy = YES;
    @try {
        UIScrollView *scroll = self.barScroll;
        if (!scroll || !self.toolbar) return;
        CGFloat barH = [self toolbarHeight];
        CGFloat gap = MAX(0.0, MIN(24.0, JBDoublePref(@"skinChipGap", 7.0)));
        CGFloat pad = MAX(18.0, MIN(60.0, JBDoublePref(@"skinChipPad", 30.0)));
        // 0.3.48：双排已删，这里固定单排

        // 工具条自身高度跟着单/双排走（面板与键盘按这个高度重排）
        self.toolbar.frame = CGRectMake(self.toolbar.frame.origin.x, self.toolbar.frame.origin.y,
                                        self.toolbar.frame.size.width, barH);
        scroll.frame = self.toolbar.bounds;

        CGFloat x = 6;
        // ★ 0.3.53：占位只看「真的画出来的东西」。
        //   以前只看 petFace，一旦头像不在（或重建中途）而字数标签还在，
        //   胶囊就从 6 起排、直接压在宠物字数/徽标上 —— 就是截图里的「叠起来」。
        BOOL hasFace = (self.petFace.superview != nil);
        // ★ 0.3.54：占位只看「宠物区在不在」，不看 label 有没有字。
        //   buildToolbar 里是先 layoutChips、后 refreshPetLabel 填字，
        //   0.3.53 拿 text.length 判断，第一次排的时候字还是空的 → 不给字区留位，
        //   胶囊从 40 起排，等字填上来正好被胶囊压住（截图里那一小片残字）。
        BOOL hasLabel = (self.petLabel.superview != nil);
        if (hasFace) {
            CGFloat faceY = 5;
            // ★ 0.3.38：这里必须用 bounds + center。宠物动作是给 petFace 改 transform，
            // 一旦在动画运行中给带非单位矩阵的视图赋 frame，UIKit 会把 transform 顶掉，
            // 表现就是「宠物一动不动」——每敲一个字都会走一遍 layout，动画全被这一步清掉。
            self.petFace.bounds = CGRectMake(0, 0, 30, 30);
            self.petFace.center = CGPointMake(x + 15.0, faceY + 16.0);
            x += 34;
            if (hasLabel) {
                self.petLabel.frame = CGRectMake(x, 4, 66, 34);
                x += 70;
            }
        } else if (hasLabel) {
            self.petLabel.frame = CGRectMake(x, 4, 66, 34);
            x += 70;
        }

        CGFloat avail = scroll.bounds.size.width > 0 ? scroll.bounds.size.width : UIScreen.mainScreen.bounds.size.width;
        CGFloat rowY = 7.0;
        CGFloat rowStartX = x;
        for (NSDictionary *tab in JBOrderedTabs()) {
            NSString *tid = tab[@"id"];
            UIButton *chip = self.chips[tid];
            if (!chip) continue;
            NSString *name = chip.currentTitle ?: tab[@"name"];
            // ★ 0.3.56：宽度按真实字形量，不再 name.length*14 一刀切。
            //   中文 12.5pt 实际约 12.5pt 宽，按 14 算偏宽；英文/数字更窄。
            //   以前「通知」只有两个字却和四个字的胶囊差不多宽，排出来很松。
            CGFloat tw = [name sizeWithAttributes:@{NSFontAttributeName: chip.titleLabel.font}].width;
            CGFloat w = MAX(46.0, tw + pad);
            // 双排：第一排摆满就换第二排（宠物只占第一排左侧）
            // 单排：排不下就继续往右排，靠横向滑动看后面的按钮
            chip.frame = CGRectMake(x, rowY, w, 28);
            chip.layer.cornerRadius = 14;
            UILabel *badge = self.badges[tid];
            badge.frame = CGRectMake(x + w - 9, rowY - 6, 16, 16);
            x += w + gap;
        }
        scroll.contentSize = CGSizeMake(MAX(x, rowStartX) + 4, barH);
        (void)rowStartX;
        // Zzz 跟着宠物头像走（同一坐标系），不用创建时的旧坐标
        // ★ 0.3.56：Zzz 改用 petFace 的 center 推算，不读 frame。
        //   宠物动画会给 petFace 设 transform，带非单位矩阵时 frame 是
        //   「包围盒」而不是真实位置，读出来会把 Zzz 甩到别处。
        if (self.petZzz.superview == scroll && self.petFace.superview == scroll) {
            CGPoint c = self.petFace.center;
            CGFloat half = self.petFace.bounds.size.width / 2.0;
            self.petZzz.frame = CGRectMake(c.x + half - 8, 2, 26, 14);
        }

        self.barRows = 1;

        // ★ 0.3.32：容器高度校准。
        //   真机现象：双排已经排出来了，但承载工具条的容器还是单排 42pt，
        //   第二排被裁在容器外看不见。系统只在 reloadInputViews 时重新问
        //   intrinsicContentSize，所以这里发现「容器现有高度 != 需要的高度」
        //   就主动失效并重排一次。
        UIView *sup = self.toolbar.superview;
        if (sup && self.accessoryContainer && sup == self.accessoryContainer) {
            CGFloat need = [self heightForContainer:(JBAccessoryContainerView *)self.accessoryContainer];
            if (fabs(sup.bounds.size.height - need) > 1.0) {
                JBLog(@"容器高度不符 现有=%.0f 需要=%.0f → 重排",
                      sup.bounds.size.height, need);
                [sup invalidateIntrinsicContentSize];
                [self scheduleReloadInputViews];
            }
        }
        scroll.showsVerticalScrollIndicator = NO;
        // ★ 0.3.56：排完自检一遍。任何一个胶囊的左边界小于上一个的右边界，
        //   说明排版又出问题了 —— 直接写进日志，不用等用户截图。
        CGFloat prevRight = -1;
        NSString *overlap = nil;
        for (NSDictionary *tab in JBOrderedTabs()) {
            UIButton *c = self.chips[tab[@"id"]];
            if (!c) continue;
            if (prevRight >= 0 && c.frame.origin.x < prevRight - 0.5) {
                overlap = [NSString stringWithFormat:@"%@ x=%.1f < prev右=%.1f",
                           tab[@"id"], c.frame.origin.x, prevRight];
                break;
            }
            prevRight = CGRectGetMaxX(c.frame);
        }
        if (overlap) JBLogForce(@"⚠️ 胶囊重叠 %@（这条出现就是排版没跑）", overlap);
        JBLog(@"layoutChips 单排 barH=%.0f chips宽=%.0f 可用宽=%.0f 胶囊=%lu",
              self.toolbar.frame.size.height, x, avail, (unsigned long)self.chips.count);
    } @catch (id e) { JBLog(@"layoutChips 异常: %@", e); }
    self.chipLayoutBusy = NO;
}

- (void)askHelperForPrefs {
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (now - self.lastPrefsAsk < 3.0) return;
    self.lastPrefsAsk = now;
    __weak typeof(self) weakSelf = self;
    JBLogForce(@"键盘请求最新设置");
    JBHelperRequestValue(@"prefs", ^(id value) {
        __strong typeof(weakSelf) self2 = weakSelf;
        if (!self2) return;
        if (![value isKindOfClass:[NSDictionary class]] || ![value count]) {
            JBLogForce(@"小助手没有应答（通道未通），沿用本进程旧设置");
            return;
        }
        JBMergePrefsCache((NSDictionary *)value);
        self2.lastSkinSig = nil;
        [self2 layoutChips];
        [self2 applySkin];
        [self2 refreshChipStyles];
        // ★ 0.3.16：这里原来漏了 syncToolbar，导致「设置里关掉的功能，
        //   小助手取到新配置后胶囊还挂在工具条上」（微信/豆包最明显的那个现象）。
        //   reloadPrefs 走的是同一套重建逻辑，但会连面板一起拆，
        //   键盘刚弹出时面板是关的，所以直接用 syncToolbar 更稳。
        [self2 syncToolbar];
        if (self2.openTab) [self2 rebuildPanelContent];
        JBLogForce(@"已取到最新设置(%lu 项) 胶囊=%lu",
                   (unsigned long)[(NSDictionary *)value count],
                   (unsigned long)self2.chips.count);
    });
}

- (NSString *)toolbarSig {
    NSMutableString *m = [NSMutableString string];
    for (NSDictionary *tab in JBOrderedTabs()) {
        if (!JBBoolPref(tab[@"feat"], YES)) continue;
        [m appendFormat:@"%@,", tab[@"id"]];
    }
    [m appendFormat:@"|pet=%d:%@|gap=%.1f|pad=%.1f|dark=%d|two=%d",
        (int)JBBoolPref(@"featPet", YES), JBPetKind(),
        JBDoublePref(@"skinChipGap", 7.0), JBDoublePref(@"skinChipPad", 30.0), (int)[self keyboardIsDark],
        0];
    return m;
}

/// 设置页刚关了某个功能时，工具条还是上次画好缓存的那份。
/// 比签名，不一样就只重建工具条，不动 accessory 容器和 App 原 accessory。
- (BOOL)syncToolbar {
    @try {
        if (!self.toolbar) return NO;
        NSString *sig = [self toolbarSig];
        if ([sig isEqualToString:(self.toolbarSigValue ?: @"")]) return NO;
        UIView *sup = self.toolbar.superview;
        [self.toolbar removeFromSuperview];
        self.toolbar = nil;
        self.barScroll = nil;
        self.petFace = nil;
        self.petLabel = nil;
        self.chips = [NSMutableDictionary dictionary];
        self.badges = [NSMutableDictionary dictionary];
        [self.petZzz removeFromSuperview];   // 0.3.53：重建时别留旧 Zzz
        self.petSleeping = NO;
        [self buildToolbar];
        if (self.barScroll) self.barScroll.contentOffset = CGPointZero;   // 0.3.53：复位
        if (sup) {
            // 双排时容器高度要跟着变，这里按新高度摆，再让系统重排输入视图
            CGFloat w = sup.bounds.size.width;
            CGFloat h = [self toolbarHeight];
            self.toolbar.frame = CGRectMake(0, MAX(0, sup.bounds.size.height - h), w, h);
            [sup addSubview:self.toolbar];
            [sup bringSubviewToFront:self.toolbar];
            [self layoutChips];
        }
        if (self.accessoryContainer) {
            [self.accessoryContainer invalidateIntrinsicContentSize];
            [self scheduleReloadInputViews];
        }
        JBLog(@"工具条已按最新开关重建 %@", sig);
        return YES;
    } @catch (id e) {
        JBLog(@"syncToolbar 异常: %@", e);
        return NO;
    }
}

- (void)refreshChipStyles {
    BOOL dark = [self keyboardIsDark];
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
    NSString *tid = sender.accessibilityIdentifier;
    for (NSDictionary *t in JBTabs()) {
        if ([t[@"id"] isEqualToString:tid] && [t[@"act"] boolValue]) {
            [self performEditAction:tid sender:sender];
            return;
        }
    }
    [self toggleTab:tid];
}

/// 复制 = 整框内容（不再依赖"先选中再复制"）；粘贴 / 全选仍走系统标准编辑动作。
- (void)performEditAction:(NSString *)tid sender:(UIButton *)sender {
    @try {
        id r = self.currentResponder;
        if (!r || ![r isFirstResponder]) {
            // ★ 0.3.46：浮层模式下没有 accessory 记下的 responder，必须全窗口找
            r = JBFindFirstResponderAnywhere();
            if (r) self.currentResponder = r;
        }
        if (!r) { JBLog(@"编辑动作 %@ 跳过：没有第一响应者", tid); return; }

        if ([tid isEqualToString:@"copy"]) {
            NSString *text = nil;
            // UITextInput 能拿到整段文字（含 UITextField/UITextView/WKContentView）
            if ([r conformsToProtocol:@protocol(UITextInput)]) {
                @try {
                    id<UITextInput> ti = (id<UITextInput>)r;
                    UITextRange *all = [ti textRangeFromPosition:ti.beginningOfDocument
                                                      toPosition:ti.endOfDocument];
                    if (all) text = [ti textInRange:all];
                } @catch (id e) { JBLog(@"复制读取整框异常: %@", e); }
            }
            if (!text.length && [r respondsToSelector:@selector(text)])
                text = [r valueForKey:@"text"];
            if (!text.length && [r respondsToSelector:@selector(attributedText)]) {
                @try {
                    NSAttributedString *at = [r valueForKey:@"attributedText"];
                    if ([at isKindOfClass:[NSAttributedString class]]) text = at.string;
                } @catch (id e) {}
            }
            if (![text isKindOfClass:[NSString class]] || !text.length) {
                JBLog(@"复制跳过：输入框里没有文字（%@）", NSStringFromClass([r class]));
                [self flashChip:sender];
                return;
            }
            [UIPasteboard generalPasteboard].string = text;
            JBLog(@"复制整框 %lu 字", (unsigned long)text.length);
            [self flashChip:sender];
            [self showToast:[NSString stringWithFormat:@"已复制 %lu 字", (unsigned long)text.length]];
            return;
        }

        // ★ 0.3.51：清空当前输入框（把光标前后两段都删掉，Undo 里还能撤回来）
        if ([tid isEqualToString:@"clear"]) {
            id<UITextDocumentProxy> px = [self proxy];
            NSString *before = px.documentContextBeforeInput ?: @"";
            NSString *after = px.documentContextAfterInput ?: @"";
            NSUInteger total = before.length + after.length;
            if (!total) {
                // proxy 拿不到内容时退一步：直接给输入框置空
                if ([r respondsToSelector:@selector(setText:)]) {
                    @try { [r setValue:@"" forKey:@"text"]; } @catch (id e) {}
                    [self flashChip:sender];
                    [self showToast:@"已清空输入框"];
                } else {
                    [self flashChip:sender];
                    [self showToast:@"输入框里是空的"];
                }
                return;
            }
            self.selfInserting = YES;
            if (after.length &&
                [px respondsToSelector:@selector(adjustTextPositionByCharacterOffset:)]) {
                [px adjustTextPositionByCharacterOffset:(NSInteger)after.length];
                for (NSUInteger i = 0; i < after.length; i++) [px deleteBackward];
            }
            for (NSUInteger i = 0; i < before.length; i++) [px deleteBackward];
            self.selfInserting = NO;
            JBLog(@"清空输入框 %lu 字", (unsigned long)total);
            [self flashChip:sender];
            [self showToast:[NSString stringWithFormat:@"已清空 %lu 字", (unsigned long)total]];
            return;
        }

        SEL sel = [tid isEqualToString:@"paste"] ? @selector(paste:)
                 : [tid isEqualToString:@"all"] ? @selector(selectAll:) : nil;
        if (!sel || ![r respondsToSelector:sel]) {
            JBLog(@"编辑动作 %@ 不支持：%@", tid, NSStringFromClass([r class]));
            return;
        }
        typedef void (*JBEditActionFn)(id, SEL, id);
        JBEditActionFn fn = (JBEditActionFn)[r methodForSelector:sel];
        if (fn) fn(r, sel, nil);
        [self flashChip:sender];
    } @catch (id e) { JBLog(@"编辑动作异常 %@: %@", tid, e); }
}

- (void)flashChip:(UIButton *)chip {
    if (!chip) return;
    UIColor *old = chip.backgroundColor;
    chip.backgroundColor = [JBPrimaryColor() colorWithAlphaComponent:0.28];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.18 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ chip.backgroundColor = old; });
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
            self.panelTitle.font = [UIFont boldSystemFontOfSize:16];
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
            // 头部与内容之间一条发丝线，层次清楚（面板不透明后需要这条线做分区）
            UIView *sep = [[UIView alloc] initWithFrame:CGRectMake(0, 43, 375, 0.5)];
            sep.tag = 778;
            sep.backgroundColor = (dark ? [UIColor colorWithWhite:1 alpha:0.08]
                                        : [UIColor colorWithWhite:0 alpha:0.07]);
            sep.autoresizingMask = UIViewAutoresizingFlexibleWidth;
            [self.panel addSubview:sep];
            self.panelContent = [[UIView alloc] init];
            [self.panel addSubview:self.panelTitle];
            [self.panel addSubview:self.panelSub];
            [self.panel addSubview:close];
            [self.panel addSubview:self.panelContent];
        }
        // ★ 0.3.36：面板必须完全不透明。
        //   以前 0.98 的透明底会透出底下 App 的输入框文字，看着像面板上叠了一层重影。
        self.panel.backgroundColor = dark ? [UIColor colorWithRed:0.110 green:0.110 blue:0.125 alpha:1.0]
                                          : [UIColor colorWithRed:0.953 green:0.953 blue:0.973 alpha:1.0];
        self.panel.layer.borderWidth = 0.5;
        self.panel.layer.borderColor = (dark ? [UIColor colorWithWhite:1 alpha:0.06]
                                             : [UIColor colorWithWhite:0 alpha:0.06]).CGColor;
        self.panelTitle.textColor = dark ? [UIColor whiteColor] : [UIColor blackColor];
        // 面板内容按展开后的尺寸建：先定 panelContent 尺寸再填内容
        CGFloat hostW = UIScreen.mainScreen.bounds.size.width;
        CGFloat hostPanelH = [self panelHeight];
        self.panelContent.frame = CGRectMake(0, 44, hostW, hostPanelH - 44);
        for (UIView *v in [self.panelContent.subviews copy]) [v removeFromSuperview];
        // ★ 0.3.51：先只画标题、把空面板摆上屏（点一下立刻有反应），内容下一轮再填。
        //   原来 buildPanelContent 里要读剪贴板、点通知图标、算快捷码，同步跑就是那一下卡。
        [self applyPanelHeader:tab];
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
        dispatch_async(dispatch_get_main_queue(), ^{
            if (![self.openTab isEqualToString:tab]) return;   // 期间关了/换页就不填了
            [self fillPanelContent:tab];
        });
        JBLogForce(@"panel open tab=%@ overlay=%d", tab, (int)!self.hostMode);
    } @catch (id e) {
        JBLogForce(@"toggleTab %@ 异常: %@", tab, e);
        [self closePanel];
    }
}

// ★ 0.3.51：骨架已经上屏，这里只负责把内容填进去并就地重排一次。
- (void)fillPanelContent:(NSString *)tab {
    @try {
        if (!self.panelContent) return;
        CGFloat w = UIScreen.mainScreen.bounds.size.width;
        CGFloat h = [self panelHeight];
        for (UIView *v in [self.panelContent.subviews copy]) [v removeFromSuperview];
        self.panelContent.frame = CGRectMake(0, 44, w, h - 44);
        [self buildPanelContent:tab into:self.panelContent];
        if (self.hostMode) [self layoutBars];
        else [self layoutPanelOverlay];
    } @catch (id e) { JBLogForce(@"fillPanelContent %@ 异常: %@", tab, e); }
}

// 面板开着就地重画内容：只清 panelContent 再重填，窗口不藏不显，不会闪。
- (void)rebuildPanelContent {
    @try {
        if (!self.openTab || !self.panel || !self.panelContent) return;
        CGFloat w = UIScreen.mainScreen.bounds.size.width;
        for (UIView *v in [self.panelContent.subviews copy]) [v removeFromSuperview];
        CGFloat rbH = [self panelHeight];
        self.panelContent.frame = CGRectMake(0, 44, w, rbH - 44);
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
        // 高度由 panelHeight 统一算（快捷输入码按条数走矮面板），这里不再固定 300
        CGFloat h = [self panelHeight];
        CGFloat y = kbY - [self toolbarHeight] - 10.0 - h;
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
        UIView *sepLine = [self.panel viewWithTag:778];
        sepLine.frame = CGRectMake(0, 43, wd, 0.5);
        UIButton *close = [self.panel viewWithTag:777];
        close.frame = CGRectMake(wd - 60, 4, 56, 36);
        // ★ 0.3.46：浮层模式下工具条窗口也在最上层。面板浮层的层级必须比它更高，
        //   否则面板下半截会被工具条窗口盖住（真机表现：面板点不动、只露一半）。
        if (self.overlayWindow && w.windowScene) {
            CGFloat top = 0;
            for (UIWindow *other in w.windowScene.windows)
                if (other != w) top = MAX(top, other.windowLevel);
            if (top + 1 > w.windowLevel) w.windowLevel = top + 1;
        }
    } @catch (id e) {}
}
- (void)startTimer {
    [self.timer invalidate];
    __weak typeof(self) weakSelf = self;
    // ★ 0.3.52：0.35 → 0.5 秒。这一拍里做的事（判断浮层、扫错别字、刷徽标）
    //   0.5 秒完全够用，加密只会白烧 CPU；真机整体变卡有一大半来自这种高频轻活。
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) {
        [weakSelf tick];
    }];
}

#pragma mark - 全局兜底浮层（0.3.46）
// 「有的 App 不显示工具条」的根治：accessory 通道挂不上时，改用独立窗口。
// 判断依据不是「哪个 App」，而是「系统有没有来找过我们要 accessory」——
// 只要没来，就说明这个 App 不走那条路，直接上浮层。

/// 该不该走浮层：
///  1) 本进程从来没被系统问过 inputAccessoryView —— 说明这个 App 不用那条路；
///  2) 问过但容器没挂到 window 上（App 把我们的返回值丢了）；
///  3) 输入框本身不是 UITextField/UITextView/WKContentView 这类标准控件。
- (BOOL)shouldUseOverlay {
    if (self.hostMode) return NO;                 // 旧宿主模式自己会挂，不冲突
    // 开关放最前：用户关掉这一项就立刻收，不要因为已经挂着就继续挂着
    if (!JBBoolPref(@"enabled", YES)) return NO;
    if (!JBBoolPref(@"featOverlayFallback", YES)) return NO;   // 设置里可关
    if ([self isSecureField]) return NO;          // 密码框不挂工具条
    if (!self.keyboardVisible) return NO;
    // 键盘刚弹的头 0.25 秒先让 accessory 通道走完，别抢
    if ([NSDate date].timeIntervalSince1970 - self.keyboardShownAt < 0.25) return NO;

    // ① accessory 通道这次通了，而且容器已经上屏 → 让位给 accessory，不用浮层。
    //    （放在 overlayActive 之前：通道一旦通了就立刻让位，绝不允许两条通道同时挂着。）
    if (self.accessoryRequested) {
        UIView *container = self.accessoryContainer;
        if (container && (container.window || container.superview)) return NO;
    }
    // ② 已经挂着就一直挂着，直到键盘收起 / 通道换了
    if (self.overlayActive) return YES;
    // ③ 系统压根没来要过，或要过但容器没上屏 → 这个 App 不吃 accessory，用浮层
    return YES;
}

- (void)ensureOverlayWindow {
    @try {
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
        if (!scene) return;
        // 已有的窗口属于别的 scene（分屏 / 换 App / 重建过场景）→ 丢掉重建，
        // 否则新界面上永远显示不出来。
        if (self.overlayWindow && self.overlayWindow.windowScene &&
            self.overlayWindow.windowScene != scene) {
            [self.toolbar removeFromSuperview];
            self.overlayWindow.hidden = YES;
            self.overlayWindow = nil;
            self.overlayActive = NO;
            JBLog(@"浮层窗口 scene 变了，重建");
        }
        if (self.overlayWindow) return;
        UIWindow *w = [[JBOverlayWindow alloc] initWithWindowScene:scene];
        w.frame = CGRectZero;
        // 必须高过键盘窗口，否则会被键盘盖住
        CGFloat top = 0;
        for (UIWindow *other in scene.windows) top = MAX(top, other.windowLevel);
        w.windowLevel = top + 2;
        w.backgroundColor = [UIColor clearColor];
        w.rootViewController = [[JBOverlayRootVC alloc] init];
        w.hidden = YES;
        // 不抢第一响应者、不参与键盘管理
        w.userInteractionEnabled = YES;
        self.overlayWindow = w;
        JBLogForce(@"全局浮层窗口已建 level=%.0f scene=%@", w.windowLevel, NSStringFromClass(scene.class));
    } @catch (id e) { JBLogForce(@"ensureOverlayWindow 异常: %@", e); }
}

/// 把工具条搬到指定宿主视图（两个通道之间搬家，不重建）
- (void)moveToolbarToHost:(UIView *)host {
    @try {
        if (!host || !self.toolbar) return;
        if (self.toolbar.superview == host) return;
        UIView *old = self.toolbar.superview;
        [self.toolbar removeFromSuperview];
        [host addSubview:self.toolbar];
        [host bringSubviewToFront:self.toolbar];
        // 搬走之后旧的 accessory 容器高度要重算，否则会留下一条 42pt 的空白
        if (old && old == self.accessoryContainer)
            [(JBAccessoryContainerView *)old invalidateIntrinsicContentSize];
    } @catch (id e) {}
}

- (void)layoutOverlay {
    @try {
        UIWindow *w = self.overlayWindow;
        if (!w || !self.toolbar) return;
        CGFloat scrW = UIScreen.mainScreen.bounds.size.width;
        CGFloat scrH = UIScreen.mainScreen.bounds.size.height;
        CGFloat h = self.toolbar.frame.size.height > 1 ? self.toolbar.frame.size.height
                                                       : [self toolbarHeight];
        CGFloat kbY = self.keyboardFrame.origin.y;
        // 键盘 frame 不是相对整屏时（部分 App 用了自定义容器）按屏幕底部兜底
        if (kbY <= 0 || kbY >= scrH) kbY = scrH - 291;
        CGFloat barY = kbY - h;                  // 工具条顶部（屏幕坐标）
        // ★ 0.3.57：浮层模式下以前无条件贴在键盘顶边，宿主自己还有一条输入栏
        //   （闲鱼那种「输入框 + 发送」一条）时就被整条盖住 —— 截图里输入栏被灰条压掉的元凶。
        //   这里按第一响应者的窗口坐标找输入栏上沿，工具条改贴到它上面。
        @try {
            UIResponder *r = self.currentResponder;
            if (r && [r isKindOfClass:UIView.class] && ((UIView *)r).window) {
                UIView *rv = (UIView *)r;
                CGRect rr = [rv convertRect:rv.bounds toView:nil];   // 转成窗口坐标
                // 只认「在键盘上方、又没跑到屏幕上半屏」的那种输入栏
                // 必须「紧贴键盘上方」（输入栏一般在键盘上沿 130pt 内），
                // 网页里跑到半屏的输入框不算，否则工具条会被甩到页面中间
                CGFloat gap = kbY - CGRectGetMaxY(rr);
                if (rr.origin.y > 44.0 + h && gap >= 0.0 && gap <= 130.0) {
                    CGFloat up = rr.origin.y - h - 2.0;
                    if (up < barY) barY = MAX(44.0, up);
                }
            }
        } @catch (id e) {}
        if (barY < 44) barY = 44;                // 别顶到刘海/状态栏
        // ★ 窗口严格等于工具条那一块，不多占一像素。
        //   窗口越大越容易和「面板浮层」重叠：面板底边就在工具条上方 10pt，
        //   窗口上沿只要往上多留几像素，面板下半截的点击就会先落到这一层上。
        // ★ 0.3.52：位置和尺寸都没变就直接返回。以前每 0.5 秒无条件重设一遍 frame，
        //   每次都触发整条工具条的布局（含 14 个胶囊），键盘一直弹着就一直重排。
        CGRect target = CGRectMake(0, barY, scrW, h);
        if (CGRectEqualToRect(w.frame, target) &&
            CGRectEqualToRect(self.toolbar.frame, CGRectMake(0, 0, scrW, h))) {
            if (self.openTab) [self layoutPanelOverlay];
            return;
        }
        w.frame = target;
        w.rootViewController.view.frame = CGRectMake(0, 0, scrW, h);
        self.toolbar.frame = CGRectMake(0, 0, scrW, h);
        self.toolbar.autoresizingMask = UIViewAutoresizingFlexibleWidth;
        if (self.barScroll) self.barScroll.frame = self.toolbar.bounds;
        if (!self.chipLayoutBusy) [self layoutChips];
        if (self.openTab) [self layoutPanelOverlay];
    } @catch (id e) { JBLog(@"layoutOverlay 异常: %@", e); }
}

- (void)attachToOverlayIfNeeded {
    @try {
        if (![self shouldUseOverlay]) {
            if (self.overlayActive) [self detachOverlay];
            return;
        }
        [self ensureOverlayWindow];
        UIWindow *w = self.overlayWindow;
        if (!w) return;
        if (!self.toolbar) [self buildToolbar];
        else [self syncToolbar];
        self.toolbar.hidden = NO;
        [self moveToolbarToHost:w.rootViewController.view];
        self.overlayActive = YES;
        self.visible = YES;
        w.hidden = NO;
        [self removeStrayToolbars];
        // 层级每次重算：键盘窗口可能在这之后才挂进来
        if (w.windowScene) {
            CGFloat top = 0;
            for (UIWindow *other in w.windowScene.windows)
                if (other != w) top = MAX(top, other.windowLevel);
            if (top + 2 > w.windowLevel) w.windowLevel = top + 2;
        }
        [self layoutOverlay];
        [self startTimer];
        JBLogForce(@"全局浮层已启用 responder=%@ kbY=%.0f", 
                   NSStringFromClass(self.currentResponder.class), self.keyboardFrame.origin.y);
    } @catch (id e) { JBLogForce(@"attachToOverlayIfNeeded 异常: %@", e); }
}

- (void)detachOverlay {
    @try {
        if (!self.overlayActive && !self.overlayWindow) return;
        self.overlayActive = NO;
        // ★ 不在这里摘工具条：窗口一隐藏它就自然不显示了。
        //   如果此刻 accessory 通道刚好接通，accessoryViewForResponder 里那句
        //   [container addSubview:self.toolbar] 会自动把它从浮层搬到容器里。
        //   这里强摘会让工具条短暂没有父视图（真机上就是「工具条闪一下没了」）。
        self.overlayWindow.hidden = YES;
        JBLog(@"全局浮层已收起");
    } @catch (id e) {}
}


- (void)tick {
    @try {
        if (!self.keyboardVisible && !self.hostMode && !self.overlayActive) return;
        if (!JBBoolPref(@"enabled", YES)) { [self detach]; return; }
        // 密码框在 accessory getter 处就只返回 App 原 accessory、工具条根本不上屏；
        // 这里再兜底：字段中途变密码框时关面板、不计数不存草稿。
        if ([self isSecureField]) { if (self.openTab) [self closePanel]; return; }

        // ★ 0.3.46：兜底浮层的重试。
        //   键盘刚弹的 0.12s 那一拍，App 可能还没把输入框挂到 window 上、
        //   键盘 frame 也可能还是 0，判断会误判成「该用浮层」。这里每秒复查一次：
        //   accessory 通道后来通了就自动收掉浮层，一直没通就补挂上。
        //   （tick 由 0.35s 定时器驱动，切换会在一秒内完成，用户看不出停滞。）
        if (!self.hostMode && self.keyboardVisible) {
            BOOL should = [self shouldUseOverlay];
            if (should && !self.overlayActive) [self attachToOverlayIfNeeded];
            else if (!should && self.overlayActive) [self detachOverlay];
            else if (self.overlayActive) [self layoutOverlay];   // 键盘高度变了要跟着挪
        }

        NSString *ctx = [self proxy].documentContextBeforeInput ?: @"";
        [self countTyping:ctx];
        if (JBBoolPref(@"featShortcut", YES)) [self checkShortcut:ctx];
        if (JBBoolPref(@"featDraft", YES)) [self saveDraftIfNeeded:NO];
        // 皮肤只作用于季伯工具条/面板自身（系统键盘层改不了输入法按键）。
        // 只在配色/透明度/圆角/字号真的变了才重刷：以前每 1.2 秒无条件刷一次，
        // 会把渐变层和圆角反复重建，看起来就是抽风一样的闪烁。
        if (JBBoolPref(@"featSkin", YES)) {
            NSString *sig = [NSString stringWithFormat:@"%d|%.0f|%.2f|%.2f|%d",
                (int)JBDoublePref(@"skinStyle", 0),
                JBDoublePref(@"skinCornerRadius", 12),
                JBDoublePref(@"skinOpacity", 0.92),
                JBDoublePref(@"skinFontScale", 1.0),
                (int)[self isDark]];
            if (![sig isEqualToString:self.lastSkinSig ?: @""]) {
                self.lastSkinSig = sig;
                self.lastSkinAt = [NSDate date].timeIntervalSince1970;
                [self applySkin];
            }
        }
        // 徽标（读共享文件，限流 3 秒一次 —— 数字没人盯着看那么细）
        if ([NSDate date].timeIntervalSince1970 - self.lastBadgeAt > 3.0) {
            self.lastBadgeAt = [NSDate date].timeIntervalSince1970;
            [self setBadge:@"code" count:JBBoolPref(@"featCode", YES) ? (NSInteger)[self validCodes].count : 0];
            [self setBadge:@"draft" count:JBBoolPref(@"featDraft", YES) ? (NSInteger)[self validDrafts].count : 0];
            [self setBadge:@"notif" count:JBBoolPref(@"featNotif", YES)
                ? [self unreadNotificationCount] : 0];
        }
        if (JBBoolPref(@"featTypo", YES) &&
            [NSDate date].timeIntervalSince1970 - self.lastTypoAt > 1.5 &&
            ![ctx isEqualToString:self.lastTypoScanCtx ?: @""]) {
            self.lastTypoAt = [NSDate date].timeIntervalSince1970;
            self.lastTypoScanCtx = ctx;
            self.cachedTypos = [self scanTypos:ctx];
        }
        [self setBadge:@"typo" count:(NSInteger)self.cachedTypos.count];
        // ★ 0.3.52：统计落盘 2s → 8s。每次落盘都要把各容器里的 stats.json 读一遍
        //   再合并写回，打字时每 2 秒做一次这就是卡顿的主因之一。
        if (self.statsDirty &&
            [NSDate date].timeIntervalSince1970 - self.lastStatsFlush > 8.0)
            [self saveStats];
        [self refreshPetLabel];
        [self updatePetMood];
    } @catch (id e) {
        JBLog(@"tick 异常: %@", e);
    }
}

#pragma mark - 打字统计小宠物

- (NSString *)todayKey {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyy-MM-dd";
    return [df stringFromDate:[NSDate date]];
}

- (void)loadStats {
    // ★ 0.3.29：三份来源取合并最大值，绝不直接覆盖。
    //   换 App 时新进程容器里那份 stats.json 往往是旧副本（today=0），
    //   以前直接拿它当准，表现就是「切个 App 今日字数清零」。
    id merged = nil;
    JBReloadSharedCache();                        // 先按跨目录合并值刷新缓存
    id a = JBSharedGet(@"stats");                 // 已跨目录合并
    if ([a isKindOfClass:[NSDictionary class]]) merged = a;
    id b = JBReadJSON(@"stats.json");             // 自己容器
    if ([b isKindOfClass:[NSDictionary class]]) merged = JBMergeStats(merged, b);
    id c = self.stats;                            // 内存里刚敲出来的
    if ([c isKindOfClass:[NSDictionary class]]) merged = JBMergeStats(merged, c);
    self.stats = merged ? [merged mutableCopy] : [NSMutableDictionary dictionary];
    if (!self.stats[@"total"]) self.stats[@"total"] = @0;
    if (!self.stats[@"today"]) self.stats[@"today"] = @0;
    if (self.petLevelSeen == 0) self.petLevelSeen = [self petLevel];
}

- (void)saveStats {
    self.statsDirty = NO;
    self.lastStatsFlush = [NSDate date].timeIntervalSince1970;
    // 先和盘上那份合并再落盘，避免把自己的旧副本写回去盖掉别人今天敲的字
    id onDisk = JBReadJSON(@"stats.json");
    id merged = JBMergeStats(onDisk, self.stats);
    if ([merged isKindOfClass:[NSDictionary class]]) self.stats = [merged mutableCopy];
    JBWriteJSON(@"stats.json", self.stats);
    JBSharedSet(@"stats", self.stats);
    // 写完回读全局合并值，本地内存别落后（否则下次又写回小值）
    id g = JBSharedGet(@"stats");
    if ([g isKindOfClass:[NSDictionary class]]) {
        id m2 = JBMergeStats(self.stats, g);
        if ([m2 isKindOfClass:[NSDictionary class]]) self.stats = [m2 mutableCopy];
    }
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
            NSString *tk = [self todayKey];
            if (![self.stats[@"date"] isEqualToString:tk]) {
                // 跨天只是把「今日」归到新的一天，累计与历史天数不动
                self.stats[@"date"] = tk;
                id days0 = self.stats[@"days"];
                self.stats[@"today"] = [days0 isKindOfClass:[NSDictionary class]]
                                     ? (days0[tk] ?: @0) : @0;
            }
            self.stats[@"today"] = @([self.stats[@"today"] integerValue] + added);
            self.stats[@"total"] = @([self.stats[@"total"] integerValue] + added);
            NSMutableDictionary *days = [self.stats[@"days"] isKindOfClass:[NSDictionary class]]
                                      ? [self.stats[@"days"] mutableCopy] : [NSMutableDictionary dictionary];
            days[tk] = self.stats[@"today"];
            self.stats[@"days"] = days;
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            self.combo = (now - self.lastTypeAt < 2.5) ? self.combo + added : added;
            self.lastTypeAt = now;
            for (NSInteger i = 0; i < MIN(added, 20); i++)
                [self.typeStamps addObject:@(now)];
            self.statsDirty = YES;   // 每敲一个字就写一次文件太重，合并到 tick 里落盘

            // 小动作：随机来一个（跳 / 点头 / 歪头 / 眨眼 / 抖一抖 / 鼓一下）
            if (JBBoolPref(@"featPetAnim", YES)) {
                NSArray<NSString *> *moves = @[@"jump", @"nod", @"tilt", @"blink", @"wiggle", @"pulse"];
                [self playPetAnim:moves[arc4random_uniform((uint32_t)moves.count)]];
            }

            // 技能：连击里程碑 + 升级庆祝
            if (JBBoolPref(@"featPetSkill", YES)) {
                NSInteger milestone = 0;
                for (NSNumber *m in @[@20, @50, @100, @200, @400])
                    if (self.combo >= m.integerValue) milestone = m.integerValue;
                if (milestone == 0) self.lastComboMilestone = 0;
                if (milestone > 0 && milestone != self.lastComboMilestone) {
                    self.lastComboMilestone = milestone;
                    [self celebratePet];
                    [self floatPetText:[NSString stringWithFormat:@"连击 ×%ld", (long)milestone]
                                 color:JBAccentColor()];
                }
                NSInteger lv = [self petLevel];
                if (self.petLevelSeen > 0 && lv > self.petLevelSeen) {
                    [self celebratePet];
                    [self floatPetText:[NSString stringWithFormat:@"升级到 Lv.%ld", (long)lv]
                                 color:JBPrimaryColor()];
                }
                self.petLevelSeen = lv;
            }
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
        NSString *t = [NSString stringWithFormat:@"Lv.%@ 连击x%ld\n今日 %@ 字",
                       s[@"level"], (long)combo, s[@"today"]];
        // ★ 0.3.53：跟 label 现在的内容比，别用外部签名比。
        //   0.3.52 用 stats 签名比，工具条重建后新 label 是空的、签名却没变，
        //   于是永远不补文字 —— 真机表现就是「不显示打字了」。
        if (![t isEqualToString:self.petLabel.text ?: @""])
            self.petLabel.text = t;
        self.petLabel.textColor = JBAccentColor();
        if (!self.petFace.highlighted) {
            self.petFace.highlighted = YES;
            self.petFace.image = JBPetImage(JBPetKind(), YES);
        }
    } else {
        NSString *t = [NSString stringWithFormat:@"Lv.%@\n今日 %@ 字", s[@"level"], s[@"today"]];
        if (![t isEqualToString:self.petLabel.text ?: @""])
            self.petLabel.text = t;
        BOOL dark = [self isDark];
        self.petLabel.textColor = dark ? [UIColor whiteColor] : [UIColor darkGrayColor];
        if (self.petFace.highlighted) {
            self.petFace.highlighted = NO;
            self.petFace.image = JBPetImage(JBPetKind(), NO);
        }
    }
    // ★ 0.3.54：文字从空变成有（或反过来）时补排一次，字区/胶囊位置永远是一致的
    if (self.petLabel.text.length != self.lastPetLabelLen) {
        self.lastPetLabelLen = self.petLabel.text.length;
        [self layoutChips];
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
        JBSetPrefValue(@"petKind", next);   // 走统一写入口，顺带广播给别的 App
        self.petFace.image = JBPetImage(next, NO);
        [self showToast:[NSString stringWithFormat:@"小宠物换成%@（长按继续换）", JBPetName(next)]];
    } @catch (id e) { JBLog(@"petLongPressed 异常: %@", e); }
}

- (void)bouncePet {
    [self playPetAnim:@"jump"];
}

/// 小宠物当前是否允许动（设置里的「宠物动作」开关）
- (BOOL)petAnimEnabled { return JBBoolPref(@"featPetAnim", YES); }

/// 宠物小动作：每次敲字按概率随机来一个，太频繁就跳过（0.3 秒内只动一次）。
- (void)playPetAnim:(NSString *)kind {
    if (!self.petFace) return;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (![kind isEqualToString:@"celebrate"] && now - self.lastPetAnimAt < 0.30) return;
    self.lastPetAnimAt = now;
    UIImageView *face = self.petFace;
    [face.layer removeAllAnimations];

    if ([kind isEqualToString:@"jump"]) {
        [UIView animateWithDuration:0.10 animations:^{
            face.transform = CGAffineTransformMakeTranslation(0, -6);
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.12 animations:^{
                face.transform = CGAffineTransformMakeScale(1.10, 0.92);
            } completion:^(BOOL f2) {
                [UIView animateWithDuration:0.14 animations:^{
                    face.transform = CGAffineTransformIdentity;
                }];
            }];
        }];
    } else if ([kind isEqualToString:@"spin"]) {
        [UIView animateWithDuration:0.12 animations:^{
            face.transform = CGAffineTransformMakeRotation(0.22);
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.16 animations:^{
                face.transform = CGAffineTransformMakeRotation(-0.16);
            } completion:^(BOOL f2) {
                [UIView animateWithDuration:0.12 animations:^{
                    face.transform = CGAffineTransformIdentity;
                }];
            }];
        }];
    } else if ([kind isEqualToString:@"tilt"]) {
        [UIView animateWithDuration:0.16 animations:^{
            face.transform = CGAffineTransformMakeRotation(-0.20);
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.20 animations:^{
                face.transform = CGAffineTransformIdentity;
            }];
        }];
    } else if ([kind isEqualToString:@"nod"]) {
        [UIView animateWithDuration:0.09 animations:^{
            face.transform = CGAffineTransformMakeTranslation(0, 4);
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.13 animations:^{
                face.transform = CGAffineTransformIdentity;
            }];
        }];
    } else if ([kind isEqualToString:@"blink"]) {
        [UIView animateWithDuration:0.07 animations:^{
            face.transform = CGAffineTransformMakeScale(1.0, 0.25);
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.10 animations:^{
                face.transform = CGAffineTransformIdentity;
            }];
        }];
    } else if ([kind isEqualToString:@"wiggle"]) {
        [UIView animateKeyframesWithDuration:0.30 delay:0 options:0 animations:^{
            [UIView addKeyframeWithRelativeStartTime:0.00 relativeDuration:0.30 animations:^{
                face.transform = CGAffineTransformMakeRotation(0.14);
            }];
            [UIView addKeyframeWithRelativeStartTime:0.35 relativeDuration:0.30 animations:^{
                face.transform = CGAffineTransformMakeRotation(-0.14);
            }];
            [UIView addKeyframeWithRelativeStartTime:0.70 relativeDuration:0.30 animations:^{
                face.transform = CGAffineTransformIdentity;
            }];
        } completion:nil];
    } else if ([kind isEqualToString:@"pulse"]) {
        [UIView animateWithDuration:0.14 animations:^{
            face.transform = CGAffineTransformMakeScale(1.22, 1.22);
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.18 animations:^{
                face.transform = CGAffineTransformIdentity;
            }];
        }];
    } else if ([kind isEqualToString:@"celebrate"]) {
        face.layer.shadowColor = JBAccentColor().CGColor;
        face.layer.shadowRadius = 8;
        face.layer.shadowOpacity = 0.9;
        face.layer.shadowOffset = CGSizeZero;
        [UIView animateWithDuration:0.18 animations:^{
            face.transform = CGAffineTransformMakeScale(1.35, 1.35);
        } completion:^(BOOL f) {
            [UIView animateWithDuration:0.28 animations:^{
                face.transform = CGAffineTransformIdentity;
                face.layer.shadowOpacity = 0.0;
            }];
        }];
    }
}

/// 宠物头顶飘一行小字（连击、升级、手速提示），1 秒后淡出移除。
- (void)floatPetText:(NSString *)text color:(UIColor *)color {
    if (!self.petFace || !text.length) return;
    UIView *host = self.petFace.superview ?: self.toolbar;
    if (!host) return;
    UILabel *lab = [[UILabel alloc] init];
    lab.text = text;
    lab.font = [UIFont boldSystemFontOfSize:11];
    lab.textColor = color ?: JBAccentColor();
    lab.textAlignment = NSTextAlignmentCenter;
    [lab sizeToFit];
    CGRect f = lab.frame;
    CGPoint origin = [self.petFace convertPoint:CGPointMake(self.petFace.bounds.size.width / 2.0, 0) toView:host];
    f.origin = CGPointMake(origin.x - f.size.width / 2.0, origin.y - f.size.height - 2);
    lab.frame = f;
    lab.alpha = 0;
    [host addSubview:lab];
    [UIView animateWithDuration:0.18 animations:^{
        lab.alpha = 1;
        lab.transform = CGAffineTransformMakeTranslation(0, -6);
    } completion:^(BOOL done) {
        [UIView animateWithDuration:0.55 delay:0.35 options:0 animations:^{
            lab.alpha = 0;
            lab.transform = CGAffineTransformMakeTranslation(0, -18);
        } completion:^(BOOL done2) {
            [lab removeFromSuperview];
        }];
    }];
}

- (void)celebratePet {
    [self playPetAnim:@"celebrate"];
    if (!self.petFace) return;
    self.petFace.highlighted = YES;
    self.petFace.image = JBPetImage(JBPetKind(), YES);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.1 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        self.petFace.highlighted = NO;
        self.petFace.image = JBPetImage(JBPetKind(), NO);
        [self refreshPetLabel];
    });
}

/// 45 秒没敲字就让宠物打瞌睡（半透明 + Zzz），一敲字立刻醒。
- (void)updatePetMood {
    if (!self.petFace) return;
    if (!JBBoolPref(@"featPetAnim", YES)) {
        self.petFace.alpha = 1.0;
        [self.petZzz removeFromSuperview];
        self.petSleeping = NO;
        return;
    }
    NSTimeInterval idle = [NSDate date].timeIntervalSince1970 - self.lastTypeAt;
    if (idle > 45.0 && !self.petSleeping) {
        self.petSleeping = YES;
        [UIView animateWithDuration:0.3 animations:^{ self.petFace.alpha = 0.45; }];
        UILabel *zzz = [[UILabel alloc] initWithFrame:CGRectMake(0, 0, 26, 14)];
        zzz.text = @"Zzz";
        zzz.font = [UIFont boldSystemFontOfSize:10];
        zzz.textColor = JBPrimaryColor();
        // ★ 0.3.53：Zzz 和胶囊挂同一个父视图、同一套坐标。
        //   以前挂 petFace.superview，工具条重建后两边父视图不同步，
        //   Zzz 就漂在胶囊上面（截图里压在「通知」胶囊上的紫色 Zzz）。
        UIView *host = self.petFace.superview ?: self.barScroll ?: self.toolbar;
        [host addSubview:zzz];
        self.petZzz = zzz;
        [self layoutChips];
    } else if (idle <= 6.0 && self.petSleeping) {
        self.petSleeping = NO;
        [self.petZzz removeFromSuperview];
        [UIView animateWithDuration:0.2 animations:^{ self.petFace.alpha = 1.0; }];
        [self playPetAnim:@"pulse"];
    }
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

- (NSArray<NSDictionary *> *)validNotifications {
    id shared = JBSharedGet(@"notifications");
    NSArray *all = [shared isKindOfClass:[NSArray class]] ? shared : JBReadJSON(@"notifications.json");
    if (![all isKindOfClass:[NSArray class]]) return @[];
    double keepDays = JBDoublePref(@"notifKeepDays", 7);
    if (keepDays < 1) keepDays = 7;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *n in all) {
        if (![n isKindOfClass:[NSDictionary class]]) continue;
        if (now - [n[@"time"] doubleValue] < keepDays * 86400) [out addObject:n];
    }
    return [[out reverseObjectEnumerator] allObjects];
}

- (NSInteger)unreadNotificationCount {
    double lastSeen = [JBSharedGet(@"notifSeen") doubleValue];
    NSInteger count = 0;
    for (NSDictionary *n in [self validNotifications])
        if ([n[@"time"] doubleValue] > lastSeen) count++;
    return count;
}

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
        if (!force && now - self.lastDraftSaveAt < 6.0) return;   // 0.3.52：2s → 6s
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
// ★ 0.3.46：整体不注入的进程。
//   短信（com.apple.MobileSMS）= 真机铁证「打开就闪退」：它的输入区是
//   iMessage 那条 App 抽屉（accessoryViewController），UIKit 把这条 VC 挂在自己
//   的输入栈上并依赖它的生命周期；我们把 VC getter 改成返回 nil 之后，UIKit 拿不到
//   那个 VC，输入栈重建时直接崩。这个 App 不值得冒险，直接整进程退出。
static BOOL JBIsBlockedProcess(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    static NSArray<NSString *> *blocked = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        blocked = @[
            @"com.apple.MobileSMS",            // 短信：accessoryVC 被接管后闪退
            @"com.apple.MobileSMS.MessagesNotificationExtension",
        ];
    });
    return [blocked containsObject:bid];
}

// 只有这些进程允许把 App 的 inputAccessoryViewController「换成 nil + 合并 view」。
// 别的 App 一律原样返回它自己的 VC —— 0.3.40 那版对所有 App 都这么干，
// 短信就是这么崩的；这条捷径只对「本来就没工具条」的闲鱼和 WKWebView 才用。
static BOOL JBAllowAccessoryVCTakeover(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
    return [bid isEqualToString:@"com.taobao.idlefish"];
}

// ★ 0.3.46：闲鱼专属探针。键盘一弹就把真正的第一响应者类名写进日志，
//   这样下一版能精确 hook 到类，不用再猜「它到底是不是 UITextView」。
static UIResponder *JBFindFirstResponderIn(UIView *v) {
    if (v.isFirstResponder) return v;
    for (UIView *s in v.subviews) {
        UIResponder *r = JBFindFirstResponderIn(s);
        if (r) return r;
    }
    return nil;
}

static void JBProbeIdlefishResponder(void) {
    @try {
        UIResponder *fr = nil;
        for (UIScene *sc in UIApplication.sharedApplication.connectedScenes) {
            if (![sc isKindOfClass:UIWindowScene.class]) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                fr = JBFindFirstResponderIn(w);
                if (fr) break;
            }
            if (fr) break;
        }
        if (!fr) { JBLogForce(@"闲鱼探针：没找到第一响应者"); return; }
        BOOL hasAcc = [fr respondsToSelector:@selector(inputAccessoryView)];
        BOOL hasVC  = [fr respondsToSelector:@selector(inputAccessoryViewController)];
        JBLogForce(@"闲鱼探针：第一响应者=%@ hasAccessory=%d hasAccessoryVC=%d 是UITextField=%d 是UITextView=%d 是UITextInput=%d",
                   NSStringFromClass(fr.class), (int)hasAcc, (int)hasVC,
                   (int)[fr isKindOfClass:UITextField.class],
                   (int)[fr isKindOfClass:UITextView.class],
                   (int)[fr conformsToProtocol:@protocol(UITextInput)]);
        BOOL accNil = !hasAcc || ![fr valueForKey:@"inputAccessoryView"];
        JBLogForce(@"闲鱼探针：自带 accessory=%d（0 表示它自己在用一条 accessory）",
                   (int)!accNil);
    } @catch (id e) { JBLogForce(@"闲鱼探针异常：%@", e); }
}

static BOOL JBShouldRunInProcess(void) {
    static BOOL should = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
        NSString *path = NSBundle.mainBundle.bundlePath ?: @"";
        should = ![bid isEqualToString:@"com.apple.springboard"] &&
                 ![bid isEqualToString:@"com.apple.Preferences"] &&
                 ![path hasSuffix:@".appex"] &&
                 !JBIsBlockedProcess();
    });
    return should;
}

static UIView *JBAccessoryForResponder(UIResponder *responder, UIView *original) {
    @try {
        // ★ 0.3.57：这条判断是微信发红包/转账闪退的根治。
        //   真机崩溃报告（WeChat 8.0.72, 0.3.56 arm64e）主线程栈：
        //     objc_storeWeak → weak_register_no_lock → _objc_fatal
        //   调用链是 UIKit/微信在拆一个输入框时又回头问它的 inputAccessoryView，
        //   我们的 hook 拿着「正在 dealloc 的 field」去建 weak 引用（currentResponder），
        //   libobjc 判定非法直接 abort。输入框已经脱离窗口层级时本来也不需要工具条，
        //   这里直接原样还回去，连 weak 都不碰。
        if (!responder) return original;
        if ([responder isKindOfClass:UIView.class]) {
            UIView *rv = (UIView *)responder;
            // ★ 0.3.58：0.3.57 这里只看「没 window 也没 superview」就放走，
            //   结果把「刚创建好、还没加进视图层级就已经 becomeFirstResponder」的输入框
            //   也一起挡了 —— 大量 App（含 SwiftUI/自绘输入框）正是这个时机来问 accessory，
            //   表现就是「只有微信有工具条，别的 App 全没了」。
            //   真正在析构的输入框连第一响应者都已经不是了，补上这一条才算「已脱离」。
            if (!rv.window && !rv.superview && !rv.isFirstResponder) {
                JBLog(@"accessory skip 已脱离窗口的输入框 %@", NSStringFromClass(rv.class));
                return original;
            }
        }
        // 每个进程只写一次：证明 hook 真的被系统调到了（还是没注入/没触发）
        static BOOL loggedFirstHook = NO;
        if (!loggedFirstHook) {
            loggedFirstHook = YES;
            JBLogForce(@"首个 inputAccessoryView 回调 app=%@ responder=%@ hadOriginal=%d",
                       NSBundle.mainBundle.bundleIdentifier ?: @"",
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
- (UIViewController *)inputAccessoryViewController {
    UIViewController *vc = %orig;
    @try {
        if (!JBShouldRunInProcess()) return vc;
        if (!JBBoolPref(@"enabled", YES)) return vc;      // 总开关关：原样还回去
        BOOL secure = [(UITextField *)self isSecureTextEntry];
        if (vc && !secure && JBAllowAccessoryVCTakeover()) {
            objc_setAssociatedObject(self, kJBAccessoryVCKey, vc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return nil;   // 改走 inputAccessoryView，我们在容器里合并它的 view
        }
    } @catch (id e) { JBLog(@"UITextField accessoryVC hook 异常: %@", e); }
    return vc;
}
%end

%hook UITextView
- (UIView *)inputAccessoryView {
    return JBAccessoryForResponder(self, %orig);
}
- (UIViewController *)inputAccessoryViewController {
    UIViewController *vc = %orig;
    @try {
        if (!JBShouldRunInProcess()) return vc;
        if (!JBBoolPref(@"enabled", YES)) return vc;
        if (vc && JBAllowAccessoryVCTakeover()) {
            objc_setAssociatedObject(self, kJBAccessoryVCKey, vc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return nil;
        }
    } @catch (id e) { JBLog(@"UITextView accessoryVC hook 异常: %@", e); }
    return vc;
}
%end

// ★ 0.3.40：有些 App（尤其 SwiftUI 的 .toolbar(placement: .keyboard)、聊天类自定义
//   accessory）不是设 inputAccessoryView，而是设 inputAccessoryViewController。
//   UIKit 一旦看到 VC 就完全跳过 inputAccessoryView 的 getter，我们的 hook 根本不触发，
//   表现就是「这个 App 没有工具条」。这里把 VC 记下来、返回 nil 让 UIKit 走 view 这条路，
//   再把它的 view 合进我们的容器里（不丢 App 原来那条栏）。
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

#pragma mark - 闲鱼专用：自定义输入类补挂（0.3.44）

// 闲鱼（com.taobao.idlefish）的聊天输入框是自绘的，在自己的子类里重写了
// inputAccessoryView，基类 hook 会被完全绕开 —— 注入了也没有工具条。
// 0.3.43 试过「所有 App 全类扫描」，风险太大已撤回；这一版只在这一个进程里补挂，
// 其它 App 的行为与 0.3.42 完全一致。

static BOOL JBIsIdlefishProcess(void) {
    static BOOL idle = NO;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";
        idle = [bid isEqualToString:@"com.taobao.idlefish"];
    });
    return idle;
}

static UIView *JBIdlefishAccessory(id self, SEL _cmd);
static UIViewController *JBIdlefishAccessoryVC(id self, SEL _cmd);

static IMP JBIdlefishOriginalIMP(id obj, SEL sel) {
    @try {
        for (Class c = object_getClass(obj); c; c = class_getSuperclass(c)) {
            Method m = class_getInstanceMethod(c, sel);
            if (!m) break;
            IMP imp = method_getImplementation(m);
            if (imp && imp != (IMP)JBIdlefishAccessory && imp != (IMP)JBIdlefishAccessoryVC) return imp;
        }
    } @catch (id e) {}
    return NULL;
}

static UIView *JBIdlefishAccessory(id self, SEL _cmd) {
    IMP orig = JBIdlefishOriginalIMP(self, _cmd);
    UIView *o = orig ? ((UIView *(*)(id, SEL))orig)(self, _cmd) : nil;
    @try {
        if ([self isKindOfClass:[UIResponder class]])
            return JBAccessoryForResponder((UIResponder *)self, o);
    } @catch (id e) {}
    return o;
}

static UIViewController *JBIdlefishAccessoryVC(id self, SEL _cmd) {
    IMP orig = JBIdlefishOriginalIMP(self, _cmd);
    UIViewController *vc = orig ? ((UIViewController *(*)(id, SEL))orig)(self, _cmd) : nil;
    @try {
        if (vc && JBBoolPref(@"enabled", YES)) {
            objc_setAssociatedObject(self, kJBAccessoryVCKey, vc, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            return nil;
        }
    } @catch (id e) {}
    return vc;
}

// 只在闲鱼进程里跑；把挂上的类名写进日志，方便以后收窄到具体某一个类
static void JBHookIdlefishInputClasses(void) {
    if (!JBIsIdlefishProcess()) return;
    @try {
        int n = objc_getClassList(NULL, 0);
        if (n <= 0) return;
        Class *list = (Class *)malloc(sizeof(Class) * (size_t)n);
        if (!list) return;
        n = objc_getClassList(list, n);
        NSMutableArray<NSString *> *names = [NSMutableArray array];
        for (int i = 0; i < n; i++) {
            Class cls = list[i];
            if (!cls) continue;
            const char *cname = class_getName(cls);
            if (!cname) continue;
            if (cls == [UITextField class] || cls == [UITextView class]) continue;
            if (strcmp(cname, "WKContentView") == 0) continue;
            if (![cls isSubclassOfClass:[UIView class]] &&
                ![cls isSubclassOfClass:[UIViewController class]]) continue;
            if (!class_getInstanceMethod(cls, @selector(selectedTextRange))) continue;

            unsigned int mc = 0;
            Method *methods = class_copyMethodList(cls, &mc);
            BOOL declaresAcc = NO, declaresVC = NO;
            for (unsigned int k = 0; k < mc; k++) {
                SEL sel = method_getName(methods[k]);
                if (sel_isEqual(sel, @selector(inputAccessoryView))) declaresAcc = YES;
                else if (sel_isEqual(sel, @selector(inputAccessoryViewController))) declaresVC = YES;
            }
            if (methods) free(methods);
            if (!declaresAcc && !declaresVC) continue;

            if (declaresAcc) {
                Method m = class_getInstanceMethod(cls, @selector(inputAccessoryView));
                if (m && method_getImplementation(m) != (IMP)JBIdlefishAccessory)
                    method_setImplementation(m, (IMP)JBIdlefishAccessory);
            }
            if (declaresVC) {
                Method m = class_getInstanceMethod(cls, @selector(inputAccessoryViewController));
                if (m && method_getImplementation(m) != (IMP)JBIdlefishAccessoryVC)
                    method_setImplementation(m, (IMP)JBIdlefishAccessoryVC);
            }
            [names addObject:[NSString stringWithUTF8String:cname]];
        }
        free(list);
        if (names.count) JBLogForce(@"闲鱼输入类补挂：%@", [names componentsJoinedByString:@", "]);
        else JBLogForce(@"闲鱼输入类补挂：没找到自定义输入类（可能走的是系统基类或网页输入）");
    } @catch (id e) {
        JBLogForce(@"闲鱼输入类补挂异常: %@", e);
    }
}

static void JBPrefsChangedCallback(CFNotificationCenterRef center, void *observer,
                                   CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    // 0.3.16：Darwin 通知的 userInfo 拿不到（系统不传），只能当响铃用。
    // 真正的数据由小助手回灌到本进程容器，这里只负责「重读 + 重排」。
    [[JBKeyboardManager shared] reloadPrefs];
}

// 小助手灌完数据后喊的这一声：重读容器里的 prefs.json，工具条就地重排
static void JBPrefsPushedCallback(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    JBReloadPrefsCache();
    JBReloadSharedCache();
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
            if (JBIsBlockedProcess()) return;   // 0.3.46：短信等进程彻底不进
            BOOL run = JBShouldRunInProcess();
            if (appLike) {
                JBLogForce(@"季伯键盘本体 ctor 进入 app=%@ run=%d dir=%@", bid, (int)run, JBSharedDir());
            } else if (!run) {
                return;   // 守护进程/appex：不加载界面、不刷日志
            }
            if (!run) return;
            JBLogForce(@"季伯键盘本体加载（系统键盘层 %@）app=%@ sharedDir=%@ filter=显式 Bundles 名单", JBVersionString(),
                       bid, JBSharedDir());
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                JBPrefsChangedCallback, (__bridge CFStringRef)JBPrefsChangedNotif,
                NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                JBPrefsPushedCallback, (__bridge CFStringRef)JBPrefsPushedNotif,
                NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                JBPrefsPushedCallback, (__bridge CFStringRef)JBSharedPushedNotif,
                NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
            JBHookWKContentView();
            NSString *jbb = NSBundle.mainBundle.bundleIdentifier ?: @"";
            if ([jbb isEqualToString:@"com.taobao.idlefish"]) {
                [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardDidShowNotification
                                                                  object:nil queue:nil
                                                              usingBlock:^(NSNotification *n) {
                    JBProbeIdlefishResponder();
                }];
            }
            // ★ 0.3.44：只给闲鱼补挂自定义输入类（两次，覆盖懒加载）
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ JBHookIdlefishInputClasses(); });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ JBHookIdlefishInputClasses(); });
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
