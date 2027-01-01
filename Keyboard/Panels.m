#import "JBManager.h"
#import "JBDoodleView.h"
#import <Vision/Vision.h>
#import <objc/runtime.h>
#import <dlfcn.h>

// 九个展开面板。面板容器（标题/副标题/关闭）在 Tweak.x，这里只填内容。

static const void *kJBDataKey = &kJBDataKey;
static NSString *gOCRResult = nil;
static NSString *gNotifFilter = @"all";   // 通知面板筛选：all/code/express/bank/other
static NSInteger gMemeStyle = 0;      // 0 渐变 1 纯色 2 深色
static NSInteger gSpecialMode = 0;    // 0 车牌 1 金额 2 日期
static JBDoodleView *gDoodle = nil;

static BOOL JBDark(UIView *v) {
    return v.traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark;
}
static UIColor *JBCardBG(UIView *v) {
    // ★ 0.3.36：卡片一律实色，不再用半透明白叠在面板上（会和底下的 App 内容混色）
    return JBDark(v) ? [UIColor colorWithRed:0.173 green:0.173 blue:0.180 alpha:1.0]
                     : [UIColor whiteColor];
}
static UIColor *JBCardBorder(UIView *v) {
    return JBDark(v) ? [UIColor colorWithWhite:1 alpha:0.10]
                     : [UIColor colorWithWhite:0 alpha:0.08];
}
static UIColor *JBTextColor(UIView *v) {
    return JBDark(v) ? [UIColor whiteColor] : [UIColor blackColor];
}

#pragma mark - App 名字与图标（通知卡片用）

// 通知记录里只存 bundle id（section）。卡片上不再直接显示一长串 com.xxx，
// 改成「App 图标 + App 显示名」；图标拿不到就画一个首字母色块，绝不留空白。
// 全程 @try：宿主 App 里这些私有类在不在都不影响面板本身。
static NSMutableDictionary *gBidNameCache = nil;
static NSMutableDictionary *gBidIconCache = nil;

static void JBLoadAppServices(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // LSApplicationProxy 在私有框架里，宿主 App 不一定已经加载
        dlopen("/System/Library/PrivateFrameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
        dlopen("/System/Library/Frameworks/MobileCoreServices.framework/MobileCoreServices", RTLD_LAZY);
        dlopen("/System/Library/PrivateFrameworks/LaunchServices.framework/LaunchServices", RTLD_LAZY);
    });
}

static id JBLSProxyFor(NSString *bid) {
    JBLoadAppServices();
    Class cls = NSClassFromString(@"LSApplicationProxy");
    if (!cls) return nil;
    SEL sel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (![cls respondsToSelector:sel]) return nil;
    typedef id (*JBBidFn)(id, SEL, NSString *);
    JBBidFn fn = (JBBidFn)[cls methodForSelector:sel];
    return fn ? fn(cls, sel, bid) : nil;
}

static NSString *JBFallbackName(NSString *bid) {
    if (!bid.length) return nil;
    NSArray *parts = [bid componentsSeparatedByString:@"."];
    NSString *core = parts.count >= 2 ? parts[1] : parts.lastObject;
    if (parts.count >= 3 &&
        ([core isEqualToString:@"com"] || [core isEqualToString:@"cn"] ||
         [core isEqualToString:@"net"] || [core isEqualToString:@"org"] ||
         [core isEqualToString:@"io"]))
        core = parts[2];
    if (!core.length) return bid;
    return [core stringByReplacingCharactersInRange:NSMakeRange(0, 1)
                                          withString:[[core substringToIndex:1] uppercaseString]];
}

static NSString *JBAppNameForBundle(NSString *bid) {
    if (!bid.length) return nil;
    // 0) 小助手在 SpringBoard 里查到的系统显示名（中文名最准，优先）
    @try {
        id m = JBSharedGet(@"appnames");
        if ([m isKindOfClass:[NSDictionary class]]) {
            id v = m[bid];
            if ([v isKindOfClass:[NSString class]] && [v length]) return v;
        }
    } @catch (id e) {}
    // 1) 常见 App 硬编码（沙盒里查不到时的第一道保险）
    static NSDictionary *known = nil;
    static dispatch_once_t knownOnce;
    dispatch_once(&knownOnce, ^{
        known = @{@"com.tencent.xin": @"微信", @"com.tencent.mqq": @"QQ",
                  @"com.ss.iphone.ugc.Aweme": @"抖音", @"com.xingin.discover": @"小红书",
                  @"com.taobao.taobao4iphone": @"淘宝", @"com.apple.mobilesafari": @"Safari",
                  @"com.apple.MobileSMS": @"信息", @"com.bot.doubao": @"豆包",
                  @"com.sina.weibo": @"微博", @"com.alipay.iphoneclient": @"支付宝"};
    });
    if (known[bid]) return known[bid];
    if (!gBidNameCache) gBidNameCache = [NSMutableDictionary dictionary];
    id hit = gBidNameCache[bid];
    if (hit) return [hit isKindOfClass:[NSNull class]] ? JBFallbackName(bid) : hit;
    NSString *name = nil;
    @try {
        id p = JBLSProxyFor(bid);
        if (p) {
            for (NSString *selName in @[@"localizedName", @"itemName", @"bundleDisplayName"]) {
                SEL s = NSSelectorFromString(selName);
                if (![p respondsToSelector:s]) continue;
                typedef id (*JBSelfFn)(id, SEL);
                JBSelfFn fn = (JBSelfFn)[p methodForSelector:s];
                id v = fn ? fn(p, s) : nil;
                if ([v isKindOfClass:[NSString class]] && [v length]) { name = v; break; }
            }
        }
    } @catch (id e) {}
    gBidNameCache[bid] = name.length ? name : (id)[NSNull null];
    return name.length ? name : JBFallbackName(bid);
}

static UIImage *JBAppIconForBundle(NSString *bid) {
    if (!bid.length) return nil;
    if (!gBidIconCache) gBidIconCache = [NSMutableDictionary dictionary];
    id hit = gBidIconCache[bid];
    if (hit) return [hit isKindOfClass:[NSNull class]] ? nil : hit;
    UIImage *img = nil;
    @try {
        JBLoadAppServices();
        SEL sel = NSSelectorFromString(@"_applicationIconImageForBundleIdentifier:format:scale:");
        if ([[UIImage class] respondsToSelector:sel]) {
            typedef id (*JBIconFn)(id, SEL, NSString *, NSInteger, double);
            JBIconFn fn = (JBIconFn)[[UIImage class] methodForSelector:sel];
            id v = fn([UIImage class], sel, bid, 2, 3.0);
            if ([v isKindOfClass:[UIImage class]]) img = v;
        }
    } @catch (id e) {}
    gBidIconCache[bid] = img ?: (id)[NSNull null];
    return img;
}

// 首字母色块：拿不到真图标时用，保证卡片左侧永远有点东西
static UIImage *JBLetterIcon(NSString *name, CGFloat size) {
    NSString *base = name.length ? name : @"?";
    NSString *ch = [[base substringToIndex:1] uppercaseString];
    CGFloat hues[5] = {0.58, 0.36, 0.05, 0.75, 0.93};
    NSUInteger h = [base hash];
    UIColor *bg = [UIColor colorWithHue:hues[h % 5] saturation:0.55 brightness:0.85 alpha:1];
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc]
        initWithSize:CGSizeMake(size, size)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size, size)
                                                        cornerRadius:size * 0.22];
        [bg setFill];
        [p fill];
        NSDictionary *attrs = @{NSFontAttributeName: [UIFont boldSystemFontOfSize:size * 0.52],
                                NSForegroundColorAttributeName: [UIColor whiteColor]};
        CGSize ts = [ch sizeWithAttributes:attrs];
        [ch drawAtPoint:CGPointMake((size - ts.width) / 2.0, (size - ts.height) / 2.0)
         withAttributes:attrs];
    }];
}

static void JBWritePref(NSString *key, id value) {
    // 写缓存 + 全局文件 + 带载荷的 Darwin 广播：别的 App 的键盘立刻同步
    JBSetPrefValue(key, value);
}

@interface JBKeyboardManager (Panels)
@end

@implementation JBKeyboardManager (Panels)

#pragma mark - 通用控件

- (UIScrollView *)scrollIn:(UIView *)content {
    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:content.bounds];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.showsVerticalScrollIndicator = NO;
    [content addSubview:sv];
    return sv;
}

- (UIButton *)cardButton:(NSString *)title sub:(NSString *)sub
                   frame:(CGRect)frame action:(SEL)action data:(id)data {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = frame;
    b.backgroundColor = JBCardBG(self.panelContent);
    b.layer.cornerRadius = 12;
    b.layer.borderWidth = 1;
    b.layer.borderColor = JBCardBorder(self.panelContent).CGColor;
    b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
    b.contentEdgeInsets = UIEdgeInsetsMake(6, 12, 6, 10);
    b.titleLabel.numberOfLines = 2;
    NSString *text = sub.length ? [NSString stringWithFormat:@"%@\n%@", title, sub] : title;
    NSMutableAttributedString *attr = [[NSMutableAttributedString alloc] initWithString:text];
    [attr addAttributes:@{NSFontAttributeName: [UIFont boldSystemFontOfSize:14],
                          NSForegroundColorAttributeName: JBTextColor(self.panelContent)}
                  range:NSMakeRange(0, title.length)];
    if (sub.length) {
        UIColor *subColor = JBDark(self.panelContent)
            ? [UIColor colorWithWhite:0.68 alpha:1.0] : [UIColor colorWithWhite:0.42 alpha:1.0];
        [attr addAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:11.5],
                              NSForegroundColorAttributeName: subColor}
                      range:NSMakeRange(title.length + 1, sub.length)];
    }
    [b setAttributedTitle:attr forState:UIControlStateNormal];
    if (data) objc_setAssociatedObject(b, kJBDataKey, data, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UILabel *)emptyLabel:(NSString *)text in:(UIView *)content {
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectInset(content.bounds, 20, 30)];
    l.text = text;
    l.numberOfLines = 0;
    l.textAlignment = NSTextAlignmentCenter;
    l.font = [UIFont systemFontOfSize:13];
    l.textColor = [UIColor grayColor];
    [content addSubview:l];
    return l;
}

- (UIButton *)primaryButton:(NSString *)title frame:(CGRect)frame action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = frame;
    b.backgroundColor = JBPrimaryColor();
    b.layer.cornerRadius = 12;
    [b setTitle:title forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:14];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

#pragma mark - 入口

static NSDictionary *JBPanelMetaTable(void) {
    static NSDictionary *meta = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        meta = @{
            @"quick":   @[@"快捷输入码", @"打码自动展开，也可点选上屏 · 在设置里编辑"],
            @"clip":    @[@"剪贴板历史", @"点一条直接上屏 · 长按删除这一条"],
            @"code":    @[@"验证码 / 取件码", @"来自短信与通知 · 点一下填入输入框"],
            @"notif":   @[@"通知历史", @"划掉的通知也能在这找回 · 点码上屏，点普通通知复制，长按删除"],
            @"ocr":     @[@"复制图片提取文字", @"识别剪贴板里的图片文字"],
            @"meme":    @[@"大字表情生成", @"一句话变表情图 · 生成后长按粘贴发送"],
            @"draft":   @[@"草稿保险箱", @"按 App 保存 · 24 小时自动删 · 点一下恢复"],
            @"typo":    @[@"错别字检查", @"点一下修正"],
            @"special": @[@"专用小键盘", @"车牌 / 金额 / 日期"],
            @"doodle":  @[@"手写涂鸦板", @"画完生成图片 · 长按粘贴发送"],
            @"skin":    @[@"工具条配色", @"改工具条/面板颜色，改不了输入法按键本身"],
        };
    });
    return meta;
}

// ★ 0.3.51：标题/副标题单独拿出来先画。面板骨架先上屏，内容下一轮再填，
//   点胶囊就不会因为「拼内容」那一下卡住才弹出来。
- (void)applyPanelHeader:(NSString *)tab {
    NSArray *m = JBPanelMetaTable()[tab];
    self.panelTitle.text = m.count > 0 ? m[0] : tab;
    self.panelSub.text = m.count > 1 ? m[1] : @"";
}

- (void)buildPanelContent:(NSString *)tab into:(UIView *)content {
    NSDictionary *meta = JBPanelMetaTable();
    self.panelTitle.text = meta[tab][0] ?: tab;
    self.panelSub.text = meta[tab][1] ?: @"";
    if ([tab isEqualToString:@"quick"]) [self buildQuick:content];
    else if ([tab isEqualToString:@"clip"]) [self buildClip:content];
    else if ([tab isEqualToString:@"code"]) [self buildCode:content];
    else if ([tab isEqualToString:@"notif"]) [self buildNotif:content];
    else if ([tab isEqualToString:@"ocr"]) [self buildOCR:content];
    else if ([tab isEqualToString:@"meme"]) [self buildMeme:content];
    else if ([tab isEqualToString:@"draft"]) [self buildDraft:content];
    else if ([tab isEqualToString:@"typo"]) [self buildTypo:content];
    else if ([tab isEqualToString:@"special"]) [self buildSpecial:content];
    else if ([tab isEqualToString:@"doodle"]) [self buildDoodle:content];
    else if ([tab isEqualToString:@"skin"]) [self buildSkin:content];
}

#pragma mark - 快捷输入码

- (void)buildQuick:(UIView *)content {
    NSDictionary *map = [self shortcutMap];
    NSArray<NSString *> *codes = [map.allKeys sortedArrayUsingSelector:@selector(compare:)];
    if (!codes.count) {
        [self emptyLabel:@"还没有快捷输入码\n去 设置 → 季伯键盘 → 快捷输入码 添加" in:content];
        return;
    }
    // ★ 0.3.49：两列大卡片在这个面板里太占高度，7 条就顶到 300pt、把聊天内容整块盖住。
    //   改成三列紧凑卡片（高度 48、行距 56），面板高度跟着条数走，最多只占屏幕下半截。
    UIScrollView *sv = [self scrollIn:content];
    CGFloat w = content.bounds.size.width;
    CGFloat pad = 10, gap = 8;
    CGFloat colW = (w - pad * 2 - gap * 2) / 3.0;
    CGFloat y = pad;
    const CGFloat kCardH = 48, kPitch = 56;
    for (NSUInteger i = 0; i < codes.count; i++) {
        NSString *code = codes[i];
        NSString *preview = [self expandShortcutValue:map[code]];
        if (preview.length > 14) preview = [[preview substringToIndex:14] stringByAppendingString:@"…"];
        NSUInteger row = i / 3, col = i % 3;
        CGRect f = CGRectMake(pad + col * (colW + gap), y + row * kPitch, colW, kCardH);
        [sv addSubview:[self cardButton:code sub:preview frame:f
                                 action:@selector(quickTapped:) data:code]];
    }
    NSUInteger rows = (codes.count + 2) / 3;
    sv.contentSize = CGSizeMake(w, y + rows * kPitch + 4);
}

- (void)quickTapped:(UIButton *)sender {
    NSString *code = objc_getAssociatedObject(sender, kJBDataKey);
    NSString *value = [self shortcutMap][code];
    if (value) [self insertText:[self expandShortcutValue:value]];
    // ★ 0.3.49：上屏后自动收起面板（原来留在这儿继续挡着对话内容）
    [self closePanel];
}

#pragma mark - 剪贴板历史

- (NSArray *)clipboardList {
    id raw = JBSharedGet(@"clipboard");
    if (![raw isKindOfClass:[NSArray class]]) raw = JBReadJSON(@"clipboard.json");
    return [raw isKindOfClass:[NSArray class]] ? raw : @[];
}

- (void)buildClip:(UIView *)content {
    // 剪贴板由小助手（SpringBoard）记录，宿主 App 读不到全局目录 → 要一份最新的
    __weak typeof(self) weakSelf = self;
    JBHelperRequestValue(@"clipboard", ^(id value) {
        if (![value isKindOfClass:[NSArray class]]) return;
        id old = JBSharedGet(@"clipboard");
        if ([old isKindOfClass:[NSArray class]] && [old isEqual:value]) return;
        JBMergeSharedCache(@"clipboard", value);
        __strong typeof(weakSelf) ws = weakSelf;
        if (!ws) return;
        if (![ws.openTab isEqualToString:@"clip"]) return;
        [ws rebuildPanelContent];
    });

    NSArray *list = [self clipboardList];
    if (!list.count) {
        [self emptyLabel:@"还没有剪贴板历史\n复制文字后会自动出现在这里（只记最近 20 条）\n开关：设置 → 季伯键盘 → 工具条按钮 → 剪贴板历史" in:content];
        return;
    }
    UIScrollView *sv = [self scrollIn:content];
    CGFloat w = content.bounds.size.width, y = 10;
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm";
    for (NSDictionary *c in list) {
        NSString *text = [c isKindOfClass:[NSDictionary class]] ? c[@"text"] : nil;
        if (![text isKindOfClass:[NSString class]] || !text.length) continue;
        NSString *flat = [text stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
        NSString *title = flat.length > 26 ? [[flat substringToIndex:26] stringByAppendingString:@"…"] : flat;
        NSString *sub = [NSString stringWithFormat:@"%@ · %lu 字",
            [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:[c[@"time"] doubleValue]]],
            (unsigned long)text.length];
        UIButton *card = [self cardButton:title sub:sub frame:CGRectMake(12, y, w - 24, 52)
                                   action:@selector(clipTapped:) data:c];
        [card addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(clipLongPressed:)]];
        [sv addSubview:card];
        y += 62;
    }
    [sv addSubview:[self cardButton:@"清空剪贴板历史" sub:nil
                              frame:CGRectMake(12, y, w - 24, 44)
                             action:@selector(clipClear:) data:nil]];
    sv.contentSize = CGSizeMake(w, y + 54);
}

- (void)clipTapped:(UIButton *)sender {
    NSDictionary *c = objc_getAssociatedObject(sender, kJBDataKey);
    NSString *text = [c isKindOfClass:[NSDictionary class]] ? c[@"text"] : nil;
    if (![text isKindOfClass:[NSString class]] || !text.length) return;
    [self insertText:text];
    [self closePanel];
}

- (void)clipLongPressed:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    NSDictionary *target = objc_getAssociatedObject(gr.view, kJBDataKey);
    if (![target isKindOfClass:[NSDictionary class]]) return;
    NSArray *list = [self clipboardList];
    NSMutableArray *kept = [NSMutableArray array];
    BOOL removed = NO;
    for (NSDictionary *c in list) {
        if ([c isKindOfClass:[NSDictionary class]] &&
            [c[@"time"] doubleValue] == [target[@"time"] doubleValue]) { removed = YES; continue; }
        [kept addObject:c];
    }
    if (!removed) return;
    JBSharedSet(@"clipboard", kept);
    [self showToast:@"已删除这条记录"];
    [self rebuildPanelContent];
}

- (void)clipClear:(UIButton *)sender {
    JBSharedSet(@"clipboard", @[]);
    [self showToast:@"剪贴板历史已清空"];
    [self rebuildPanelContent];
}

#pragma mark - 验证码 / 取件码

- (void)buildCode:(UIView *)content {
    // 验证码是小助手写的，沙盒里读不到 → 直接要一份最新的再重画。
    // ★ 只有在「内容真的变了」且面板还停在验证码页时才重建，否则
    //   buildCode → 请求 → 回调 → rebuild → buildCode 会无限递归。
    __weak typeof(self) weakSelf = self;
    JBHelperRequestValue(@"codes", ^(id value) {
        if (![value isKindOfClass:[NSArray class]]) return;
        id old = JBSharedGet(@"codes");
        if ([old isKindOfClass:[NSArray class]] && [old isEqual:value]) return;
        JBMergeSharedCache(@"codes", value);
        __strong typeof(weakSelf) ws = weakSelf;
        if (!ws) return;
        if (![ws.openTab isEqualToString:@"code"]) return;
        [ws rebuildPanelContent];
    });
    NSArray<NSDictionary *> *codes = [self validCodes];
    if (!codes.count) {
        [self emptyLabel:@"暂无验证码 / 取件码\n短信或通知到了会自动出现在这里（验证码 10 分钟内有效）" in:content];
        return;
    }
    UIScrollView *sv = [self scrollIn:content];
    CGFloat w = content.bounds.size.width, y = 10;
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm";
    for (NSDictionary *c in codes) {
        NSString *typeName = [c[@"type"] isEqualToString:@"pickup"] ? @"取件码"
                           : [c[@"type"] isEqualToString:@"meal"] ? @"取餐码" : @"验证码";
        NSString *sub = [NSString stringWithFormat:@"%@ · %@ · %@",
                         typeName, c[@"source"] ?: @"通知",
                         [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:[c[@"time"] doubleValue]]]];
        [sv addSubview:[self cardButton:c[@"code"] sub:sub
                                  frame:CGRectMake(12, y, w - 24, 56)
                                 action:@selector(codeTapped:) data:c[@"code"]]];
        y += 66;
    }
    UIButton *clear = [self cardButton:@"清空记录" sub:nil
                                 frame:CGRectMake(12, y, w - 24, 44)
                                action:@selector(codeClear:) data:nil];
    [sv addSubview:clear];
    sv.contentSize = CGSizeMake(w, y + 54);
}

#pragma mark - 通知历史

- (NSString *)notifCategoryName:(NSString *)cat {
    if ([cat isEqualToString:@"code"]) return @"验证码";
    if ([cat isEqualToString:@"express"]) return @"快递";
    if ([cat isEqualToString:@"bank"]) return @"银行";
    return @"其他";
}

/// 敏感打码：4 位以上连续数字换成 ••••（只影响显示，点按上屏/复制仍是原文）
- (NSString *)notifMasked:(NSString *)text category:(NSString *)cat {
    if (!text.length || !JBBoolPref(@"notifMaskSensitive", YES)) return text ?: @"";
    if (![cat isEqualToString:@"code"] && ![cat isEqualToString:@"bank"]) return text;
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"[0-9]{4,}" options:0 error:nil];
    return [re stringByReplacingMatchesInString:text options:0
        range:NSMakeRange(0, text.length) withTemplate:@"••••"];
}

- (void)buildNotif:(UIView *)content {
    __weak typeof(self) weakSelf = self;
    JBHelperRequestValue(@"notifications", ^(id value) {
        if (![value isKindOfClass:[NSArray class]]) return;
        id old = JBSharedGet(@"notifications");
        if ([old isKindOfClass:[NSArray class]] && [old isEqual:value]) return;
        JBMergeSharedCache(@"notifications", value);
        __strong typeof(weakSelf) ws = weakSelf;
        if (!ws) return;
        if (![ws.openTab isEqualToString:@"notif"]) return;
        [ws rebuildPanelContent];
    });
    // ★ 0.3.25：顺便问小助手要一份「bundle id → 中文显示名」，
    //   老记录（当时没存名字）也能立刻显示中文名，不用等新通知。
    JBHelperRequestValue(@"appnames", ^(id value) {
        if (![value isKindOfClass:[NSDictionary class]]) return;
        id oldNames = JBSharedGet(@"appnames");
        if ([oldNames isKindOfClass:[NSDictionary class]] && [oldNames isEqual:value]) return;
        JBMergeSharedCache(@"appnames", value);
        __strong typeof(weakSelf) ws = weakSelf;
        if (!ws) return;
        if (![ws.openTab isEqualToString:@"notif"]) return;
        [ws rebuildPanelContent];
    });
    // 打开面板即算已读，徽标清零。
    // ★ 只在「确实有未读」时写：buildNotif 会被 rebuildPanelContent 反复调用，
    //   无条件写会让 notifSeen 每次都变 → 触发广播 → 小助手回灌 → 再重建，形成环。
    double seen = [JBSharedGet(@"notifSeen") doubleValue];
    BOOL hasUnread = NO;
    for (NSDictionary *n in [self validNotifications])
        if ([n[@"time"] doubleValue] > seen) { hasUnread = YES; break; }
    if (hasUnread) JBSharedSet(@"notifSeen", @([NSDate date].timeIntervalSince1970));

    CGFloat w = content.bounds.size.width;
    NSArray<NSArray<NSString *> *> *filters = @[@[@"all", @"全部"], @[@"code", @"验证码"],
                                               @[@"express", @"快递"], @[@"bank", @"银行"],
                                               @[@"other", @"其他"]];
    CGFloat x = 12;
    for (NSArray<NSString *> *f in filters) {
        CGFloat fw = f[1].length > 2 ? 66 : 52;
        UIButton *chip = [self cardButton:f[1] sub:nil frame:CGRectMake(x, 8, fw, 34)
                                   action:@selector(notifFilterTapped:) data:f[0]];
        if ([gNotifFilter isEqualToString:f[0]]) {
            chip.backgroundColor = [self themePrimaryColor];
            [chip setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        }
        [content addSubview:chip];
        x += fw + 8;
    }

    NSMutableArray<NSDictionary *> *list = [NSMutableArray array];
    for (NSDictionary *n in [self validNotifications])
        if ([gNotifFilter isEqualToString:@"all"] ||
            [n[@"category"] isEqualToString:gNotifFilter]) [list addObject:n];

    if (!list.count) {
        UILabel *l = [self emptyLabel:@"暂无通知记录\n只能记录装上之后来的通知，划掉的也能在这里找回" in:content];
        CGRect fr = l.frame; fr.origin.y += 30; l.frame = fr;
        return;
    }

    UIScrollView *sv = [[UIScrollView alloc] initWithFrame:
        CGRectMake(0, 50, w, content.bounds.size.height - 50)];
    sv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    sv.showsVerticalScrollIndicator = NO;
    [content addSubview:sv];

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm";
    CGFloat y = 4;
    for (NSDictionary *n in list) {
        NSString *bid = [n[@"section"] isKindOfClass:[NSString class]] ? n[@"section"] : @"";
        NSString *stored = [n[@"app"] isKindOfClass:[NSString class]] ? n[@"app"] : @"";
        NSString *appName = stored.length ? stored : JBAppNameForBundle(bid);
        BOOL hasTitle = [n[@"title"] length] > 0;
        NSString *title = hasTitle ? n[@"title"] : (appName ?: @"通知");
        NSString *msg = [self notifMasked:n[@"message"] category:n[@"category"]];
        if (msg.length > 60) msg = [[msg substringToIndex:60] stringByAppendingString:@"…"];
        // 标题本身是正文时，把 App 名放到副标题开头，信息不丢也不重复
        NSString *head = hasTitle && appName.length ? [appName stringByAppendingString:@" · "] : @"";
        NSString *sub = [NSString stringWithFormat:@"%@%@ · %@%@",
            head,
            [self notifCategoryName:n[@"category"]],
            [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:[n[@"time"] doubleValue]]],
            msg.length ? [@" · " stringByAppendingString:msg] : @""];
        UIButton *card = [self cardButton:title sub:sub frame:CGRectMake(12, y, w - 24, 56)
                                   action:@selector(notifTapped:) data:n];
        // 左侧留出图标位（文字整体右移），图标 28pt，与两行文字居中对齐
        card.contentEdgeInsets = UIEdgeInsetsMake(6, 48, 6, 10);
        UIImage *icon = JBAppIconForBundle(bid) ?: JBLetterIcon(appName ?: title, 28);
        if (icon) {
            UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake(12, 14, 28, 28)];
            iv.image = icon;
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.layer.cornerRadius = 6.5;
            iv.clipsToBounds = YES;
            iv.userInteractionEnabled = NO;
            [card addSubview:iv];
        }
        [card addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
            initWithTarget:self action:@selector(notifLongPressed:)]];
        [sv addSubview:card];
        y += 66;
    }
    [sv addSubview:[self cardButton:@"清空全部通知记录" sub:nil
                              frame:CGRectMake(12, y, w - 24, 44)
                             action:@selector(notifClear:) data:nil]];
    sv.contentSize = CGSizeMake(w, y + 54);
}

- (void)notifFilterTapped:(UIButton *)sender {
    gNotifFilter = objc_getAssociatedObject(sender, kJBDataKey) ?: @"all";
    [self rebuildPanelContent];   // 就地重画，不要 toggle 两次（会闪）
}

- (void)notifTapped:(UIButton *)sender {
    NSDictionary *n = objc_getAssociatedObject(sender, kJBDataKey);
    if (![n isKindOfClass:[NSDictionary class]]) return;
    NSString *text = [NSString stringWithFormat:@"%@ %@", n[@"title"] ?: @"", n[@"message"] ?: @""];
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:
        @"(?:验证码|校验码|动态码|安全码|取件码|取餐码)[^0-9A-Za-z]{0,10}([0-9A-Za-z][0-9A-Za-z\\-]{2,14})"
        options:0 error:nil];
    NSTextCheckingResult *m = [re firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
    if (m && m.numberOfRanges > 1) {
        [self insertText:[text substringWithRange:[m rangeAtIndex:1]]];
        [self closePanel];
        return;
    }
    [UIPasteboard generalPasteboard].string =
        [NSString stringWithFormat:@"%@\n%@", n[@"title"] ?: @"", n[@"message"] ?: @""];
    [self showToast:@"已复制通知全文"];
    [self closePanel];   // 0.3.49：点了一条就收起，不再停在面板里
}

- (void)notifLongPressed:(UILongPressGestureRecognizer *)gr {
    if (gr.state != UIGestureRecognizerStateBegan) return;
    NSDictionary *target = objc_getAssociatedObject(gr.view, kJBDataKey);
    if (![target isKindOfClass:[NSDictionary class]]) return;
    id shared = JBSharedGet(@"notifications");
    NSMutableArray *all = [shared isKindOfClass:[NSArray class]] ? [shared mutableCopy] : nil;
    if (!all) all = [JBReadJSON(@"notifications.json") mutableCopy] ?: [NSMutableArray array];
    for (NSDictionary *n in [all copy]) {
        if ([n isKindOfClass:[NSDictionary class]] &&
            [n[@"time"] doubleValue] == [target[@"time"] doubleValue] &&
            [n[@"title"] isEqualToString:(target[@"title"] ?: @"")]) [all removeObject:n];
    }
    JBSharedSet(@"notifications", all);
    JBWriteJSON(@"notifications.json", all);
    [self showToast:@"已删除这条通知"];
    [self rebuildPanelContent];
}

- (void)notifClear:(UIButton *)sender {
    JBSharedSet(@"notifications", @[]);
    JBWriteJSON(@"notifications.json", @[]);
    [self showToast:@"通知历史已清空"];
    [self rebuildPanelContent];
}

- (void)codeTapped:(UIButton *)sender {
    NSString *code = objc_getAssociatedObject(sender, kJBDataKey);
    if (code) { [self insertText:code]; [self closePanel]; }
}

- (void)codeClear:(UIButton *)sender {
    JBWriteJSON(@"codes.json", @[]);
    JBSharedSet(@"codes", @[]);
    [self rebuildPanelContent];
}

#pragma mark - 图片取字 OCR

- (void)buildOCR:(UIView *)content {
    CGFloat w = content.bounds.size.width;
    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectMake(12, 10, w - 24, 104)];
    tv.editable = NO;
    tv.font = [UIFont systemFontOfSize:14];
    tv.textColor = JBTextColor(content);
    tv.backgroundColor = JBCardBG(content);
    tv.layer.cornerRadius = 12;
    tv.text = gOCRResult.length ? gOCRResult
        : @"先复制一张带文字的图片（截图/照片长按复制），再点下面识别。";
    tv.tag = 501;
    [content addSubview:tv];
    CGFloat bw = (w - 48) / 3.0;
    [content addSubview:[self primaryButton:@"识别剪贴板图片"
                                      frame:CGRectMake(12, 126, bw, 42)
                                     action:@selector(ocrRecognize:)]];
    [content addSubview:[self cardButton:@"上屏" sub:nil
                                   frame:CGRectMake(24 + bw, 126, bw, 42)
                                  action:@selector(ocrInsert:) data:nil]];
    [content addSubview:[self cardButton:@"复制文字" sub:nil
                                   frame:CGRectMake(36 + bw * 2, 126, bw, 42)
                                  action:@selector(ocrCopy:) data:nil]];
}

- (void)ocrRecognize:(UIButton *)sender {
    UIImage *img = [UIPasteboard generalPasteboard].image;
    UITextView *tv = [self.panelContent viewWithTag:501];
    if (!img || !img.CGImage) {
        tv.text = @"剪贴板里没有图片。先去复制一张截图或照片，再回来点识别。";
        return;
    }
    tv.text = @"识别中…";
    VNRecognizeTextRequest *req = [[VNRecognizeTextRequest alloc]
        initWithCompletionHandler:^(VNRequest *request, NSError *error) {
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            for (VNRecognizedTextObservation *obs in request.results) {
                NSString *s = [obs topCandidates:1].firstObject.string;
                if (s.length) [lines addObject:s];
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                gOCRResult = [lines componentsJoinedByString:@"\n"];
                UITextView *t = [self.panelContent viewWithTag:501];
                t.text = gOCRResult.length ? gOCRResult : @"没识别到文字，换一张清晰点的图试试。";
                JBLog(@"OCR 完成 lines=%lu", (unsigned long)lines.count);
            });
        }];
    req.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
    // revision 3 是 iOS 16 才有的常量，iOS 15 上只能用 2（这里只用来查支持的语种）。
    // 不用 @available：它会引入 ___isOSVersionAtLeast，Linux 工具链链接不到。
    NSInteger osMajor = NSProcessInfo.processInfo.operatingSystemVersion.majorVersion;
    NSUInteger rev = (osMajor >= 16) ? 3 : 2;
    NSArray<NSString *> *supported = [VNRecognizeTextRequest
        supportedRecognitionLanguagesForTextRecognitionLevel:VNRequestTextRecognitionLevelAccurate
                                                    revision:rev error:nil];
    NSMutableArray<NSString *> *langs = [NSMutableArray array];
    for (NSString *l in @[@"zh-Hans", @"en-US"])
        if (!supported.count || [supported containsObject:l]) [langs addObject:l];
    req.recognitionLanguages = langs.count ? langs : @[@"en-US"];
    req.usesLanguageCorrection = YES;
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc]
        initWithCGImage:img.CGImage options:@{}];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *err = nil;
        [handler performRequests:@[req] error:&err];
        if (err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                UITextView *t = [self.panelContent viewWithTag:501];
                t.text = [NSString stringWithFormat:@"识别失败：%@", err.localizedDescription];
            });
            JBLog(@"OCR 失败: %@", err);
        }
    });
}

- (void)ocrInsert:(UIButton *)sender {
    if (gOCRResult.length) { [self insertText:gOCRResult]; [self closePanel]; }
    else [self showToast:@"先识别图片"];
}

- (void)ocrCopy:(UIButton *)sender {
    if (gOCRResult.length) {
        [UIPasteboard generalPasteboard].string = gOCRResult;
        [self showToast:@"已复制文字"];
    } else [self showToast:@"先识别图片"];
}

#pragma mark - 大字表情

- (NSString *)lastSentence {
    NSString *ctx = [self proxy].documentContextBeforeInput ?: @"";
    NSCharacterSet *seps = [NSCharacterSet characterSetWithCharactersInString:@"。！？!?\n"];
    NSArray<NSString *> *parts = [ctx componentsSeparatedByCharactersInSet:seps];
    for (NSString *p in [parts reverseObjectEnumerator]) {
        NSString *t = [p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        if (t.length) return t.length > 30 ? [t substringFromIndex:t.length - 30] : t;
    }
    return @"这设计可以";
}

// 大字表情背景：0~7 两色渐变，白字都够对比度
static NSArray<UIColor *> *JBMemePalette(NSInteger style) {
    switch (style) {
        case 0: return @[[UIColor colorWithRed:0.42 green:0.50 blue:1.0 alpha:1],
                         [UIColor colorWithRed:0.68 green:0.35 blue:1.0 alpha:1]]; // 蓝紫
        case 1: return @[[UIColor colorWithRed:0.10 green:0.76 blue:0.85 alpha:1],
                         [UIColor colorWithRed:0.15 green:0.45 blue:0.95 alpha:1]]; // 青蓝
        case 2: return @[[UIColor colorWithRed:1.0 green:0.45 blue:0.75 alpha:1],
                         [UIColor colorWithRed:0.65 green:0.35 blue:1.0 alpha:1]];  // 粉紫
        case 3: return @[[UIColor colorWithRed:1.0 green:0.62 blue:0.20 alpha:1],
                         [UIColor colorWithRed:0.95 green:0.30 blue:0.35 alpha:1]]; // 落日
        case 4: return @[[UIColor colorWithRed:0.15 green:0.85 blue:0.65 alpha:1],
                         [UIColor colorWithRed:0.10 green:0.60 blue:0.85 alpha:1]]; // 薄荷
        case 5: return @[[UIColor colorWithRed:0.20 green:0.21 blue:0.25 alpha:1],
                         [UIColor colorWithRed:0.32 green:0.33 blue:0.40 alpha:1]]; // 深灰
        case 6: return @[[UIColor colorWithRed:0.05 green:0.05 blue:0.07 alpha:1],
                         [UIColor colorWithRed:0.12 green:0.12 blue:0.15 alpha:1]]; // 纯黑
        default: return @[[UIColor colorWithRed:1.0 green:0.35 blue:0.55 alpha:1],
                          [UIColor colorWithRed:0.85 green:0.20 blue:0.75 alpha:1]]; // 玫红
    }
}

- (void)buildMeme:(UIView *)content {
    CGFloat w = content.bounds.size.width;
    // 用标签不用输入框：键盘扩展里子输入框抢焦点会把键盘搞乱。
    // 文字取输入框最后一句，想改就先在输入框打好再打开面板。
    UILabel *tf = [[UILabel alloc] initWithFrame:CGRectMake(12, 10, w - 24, 44)];
    tf.text = [self lastSentence];
    tf.font = [UIFont boldSystemFontOfSize:16];
    tf.textAlignment = NSTextAlignmentCenter;
    tf.textColor = JBTextColor(content);
    tf.backgroundColor = JBCardBG(content);
    tf.layer.cornerRadius = 12;
    tf.layer.masksToBounds = YES;
    tf.tag = 601;
    [content addSubview:tf];
    NSArray<NSString *> *styles = @[@"蓝紫", @"青蓝", @"粉紫", @"落日",
                                    @"薄荷", @"深灰", @"纯黑", @"玫红"];
    // 四列两行：八种背景一屏放下，不用横向滚
    CGFloat bw = (w - 24 - 3 * 8) / 4.0;
    for (NSUInteger i = 0; i < styles.count; i++) {
        NSUInteger col = i % 4, row = i / 4;
        UIButton *b = [self cardButton:styles[i] sub:nil
                                 frame:CGRectMake(12 + col * (bw + 8), 64 + row * 46, bw, 40)
                                action:@selector(memeStyleTapped:) data:@(i)];
        // 选中态用它自己的渐变色系标示，比「已选」小字更直观
        if (gMemeStyle == (NSInteger)i) {
            b.backgroundColor = JBMemePalette((NSInteger)i).firstObject;
            [b setAttributedTitle:[[NSAttributedString alloc]
                initWithString:styles[i] attributes:@{
                    NSFontAttributeName: [UIFont boldSystemFontOfSize:14],
                    NSForegroundColorAttributeName: [UIColor whiteColor]}]
                        forState:UIControlStateNormal];
        }
        [content addSubview:b];
    }
    [content addSubview:[self primaryButton:@"生成到剪贴板"
                                      frame:CGRectMake(12, 164, w - 24, 42)
                                     action:@selector(memeGenerate:)]];
}

- (void)memeStyleTapped:(UIButton *)sender {
    gMemeStyle = [objc_getAssociatedObject(sender, kJBDataKey) integerValue];
    [self rebuildPanelContent];
}

- (void)memeGenerate:(UIButton *)sender {
    UILabel *tf = [self.panelContent viewWithTag:601];
    NSString *text = tf.text.length ? tf.text : @"季伯键盘";
    CGSize size = CGSizeMake(900, 900);
    UIGraphicsBeginImageContextWithOptions(size, YES, 1.0);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    NSArray<UIColor *> *pal = JBMemePalette(gMemeStyle);
    CAGradientLayer *g = [CAGradientLayer layer];
    g.frame = CGRectMake(0, 0, size.width, size.height);
    g.startPoint = CGPointMake(0, 0);
    g.endPoint = CGPointMake(1, 1);
    g.colors = @[(id)pal.firstObject.CGColor, (id)pal.lastObject.CGColor];
    [g renderInContext:ctx];
    // 字号自适应：越短越大
    CGFloat fontSize = text.length <= 4 ? 220 : text.length <= 8 ? 160 :
                       text.length <= 14 ? 110 : 76;
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.alignment = NSTextAlignmentCenter;
    ps.lineSpacing = 16;
    NSDictionary *attrs = @{NSFontAttributeName: [UIFont boldSystemFontOfSize:fontSize],
                            NSForegroundColorAttributeName: [UIColor whiteColor],
                            NSParagraphStyleAttributeName: ps};
    CGRect rect = CGRectInset(CGRectMake(0, 0, size.width, size.height), 60, 60);
    CGSize textSize = [text boundingRectWithSize:rect.size
                                         options:NSStringDrawingUsesLineFragmentOrigin
                                      attributes:attrs context:nil].size;
    CGRect drawRect = CGRectMake(rect.origin.x, (size.height - textSize.height) / 2.0,
                                 rect.size.width, textSize.height);
    [text drawInRect:drawRect withAttributes:attrs];
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    if (img) {
        [UIPasteboard generalPasteboard].image = img;
        [self showToast:@"已生成，长按输入框粘贴发送"];
        JBLog(@"大字表情已生成 style=%ld len=%lu", (long)gMemeStyle, (unsigned long)text.length);
    }
}

#pragma mark - 草稿保险箱

- (NSString *)friendlyAppName:(NSString *)bundleId {
    NSDictionary *known = @{
        @"com.tencent.xin": @"微信", @"com.tencent.mqq": @"QQ",
        @"com.ss.iphone.ugc.Aweme": @"抖音", @"com.xingin.discover": @"小红书",
        @"com.apple.mobilesafari": @"Safari", @"com.apple.MobileSMS": @"信息",
        @"com.taobao.taobao4iphone": @"淘宝", @"unknown": @"未知应用",
    };
    return known[bundleId] ?: bundleId;
}

- (void)buildDraft:(UIView *)content {
    NSArray<NSDictionary *> *drafts = [self validDrafts];
    if (!drafts.count) {
        [self emptyLabel:@"暂无草稿\n打字时会自动保存没发出去的内容，回来点一下恢复" in:content];
        return;
    }
    UIScrollView *sv = [self scrollIn:content];
    CGFloat w = content.bounds.size.width, y = 10;
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"MM-dd HH:mm";
    for (NSDictionary *d in drafts) {
        NSString *preview = d[@"text"];
        if (preview.length > 40) preview = [[preview substringToIndex:40] stringByAppendingString:@"…"];
        NSString *title = [NSString stringWithFormat:@"%@ · %@",
                           [self friendlyAppName:d[@"app"]],
                           [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:[d[@"time"] doubleValue]]]];
        [sv addSubview:[self cardButton:title sub:preview
                                  frame:CGRectMake(12, y, w - 92, 56)
                                 action:@selector(draftTapped:) data:d]];
        [sv addSubview:[self cardButton:@"删除" sub:nil
                                  frame:CGRectMake(w - 72, y, 60, 56)
                                 action:@selector(draftDelete:) data:d[@"app"]]];
        y += 66;
    }
    sv.contentSize = CGSizeMake(w, y + 6);
}

- (void)draftTapped:(UIButton *)sender {
    NSDictionary *d = objc_getAssociatedObject(sender, kJBDataKey);
    if ([d[@"text"] length]) { [self insertText:d[@"text"]]; [self closePanel]; }
}

- (void)draftDelete:(UIButton *)sender {
    NSString *app = objc_getAssociatedObject(sender, kJBDataKey);
    id shared = JBSharedGet(@"drafts");
    if (![shared isKindOfClass:[NSDictionary class]]) shared = JBReadJSON(@"drafts.json");
    NSMutableDictionary *drafts = [shared mutableCopy] ?: [NSMutableDictionary dictionary];
    [drafts removeObjectForKey:app];
    JBWriteJSON(@"drafts.json", drafts);
    JBSharedSet(@"drafts", drafts);
    [self rebuildPanelContent];
}

#pragma mark - 错别字

- (void)buildTypo:(UIView *)content {
    NSArray<NSDictionary *> *list = [self typoSuggestions];
    if (!list.count) {
        [self emptyLabel:@"没查出错别字\n的地得 / 在再 / 做作 / 帐账这类会提示在这里" in:content];
        return;
    }
    UIScrollView *sv = [self scrollIn:content];
    CGFloat w = content.bounds.size.width, y = 10;
    for (NSDictionary *s in list) {
        NSString *title = [NSString stringWithFormat:@"%@  →  %@", s[@"wrong"], s[@"right"]];
        [sv addSubview:[self cardButton:title sub:@"点一下修正"
                                  frame:CGRectMake(12, y, w - 24, 52)
                                 action:@selector(typoTapped:) data:s]];
        y += 62;
    }
    sv.contentSize = CGSizeMake(w, y + 6);
}

- (void)typoTapped:(UIButton *)sender {
    NSDictionary *s = objc_getAssociatedObject(sender, kJBDataKey);
    if (s) [self applyTypoFix:s];
    [self closePanel];   // 0.3.49：修完就收起
}

#pragma mark - 专用小键盘

- (void)buildSpecial:(UIView *)content {
    CGFloat w = content.bounds.size.width;
    UISegmentedControl *seg = [[UISegmentedControl alloc]
        initWithItems:@[@"车牌", @"金额", @"日期"]];
    seg.frame = CGRectMake(12, 8, w - 24, 34);
    seg.selectedSegmentIndex = gSpecialMode;
    [seg addTarget:self action:@selector(specialModeChanged:)
  forControlEvents:UIControlEventValueChanged];
    [content addSubview:seg];

    NSArray<NSString *> *keys;
    NSInteger cols;
    if (gSpecialMode == 0) {
        keys = @[@"京",@"津",@"沪",@"渝",@"冀",@"豫",@"云",@"辽",@"黑",@"湘",
                 @"皖",@"鲁",@"新",@"苏",@"浙",@"赣",@"鄂",@"桂",@"甘",@"晋",
                 @"蒙",@"陕",@"吉",@"闽",@"贵",@"粤",@"青",@"藏",@"川",@"宁",@"琼",
                 @"A",@"B",@"C",@"D",@"E",@"F",@"G",@"H",@"J",@"K",
                 @"L",@"M",@"N",@"P",@"Q",@"R",@"S",@"T",@"U",@"V",
                 @"W",@"X",@"Y",@"Z",@"0",@"1",@"2",@"3",@"4",@"5",
                 @"6",@"7",@"8",@"9",@"·",@"新能源",@"删除",@"关闭"];
        cols = 8;
    } else if (gSpecialMode == 1) {
        keys = @[@"1",@"2",@"3",@"¥",@"万",
                 @"4",@"5",@"6",@"千",@"元",
                 @"7",@"8",@"9",@"百",@"角",
                 @".",@"0",@"00",@"整",@"删除"];
        cols = 5;
    } else {
        keys = @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",
                 @"8",@"9",@"0",@"-",@"/",@":",@"年",
                 @"月",@"日",@"时",@"分",@"今天",@"明天",@"现在",
                 @"删除",@"关闭"];
        cols = 7;
    }
    UIScrollView *sv = [[UIScrollView alloc]
        initWithFrame:CGRectMake(0, 50, w, content.bounds.size.height - 50)];
    sv.showsVerticalScrollIndicator = NO;
    [content addSubview:sv];
    CGFloat gap = 6, kw = (w - 24 - gap * (cols - 1)) / cols, kh = 40;
    CGFloat y = 4;
    for (NSUInteger i = 0; i < keys.count; i++) {
        CGRect f = CGRectMake(12 + (i % cols) * (kw + gap), y, kw, kh);
        UIButton *b = [self cardButton:keys[i] sub:nil frame:f
                                action:@selector(specialKeyTapped:) data:keys[i]];
        b.contentHorizontalAlignment = UIControlContentHorizontalAlignmentCenter;
        b.contentEdgeInsets = UIEdgeInsetsZero;
        b.titleLabel.adjustsFontSizeToFitWidth = YES;
        b.titleLabel.minimumScaleFactor = 0.6;
        [sv addSubview:b];
        if (i % cols == (NSUInteger)cols - 1) y += kh + gap;
    }
    if (keys.count % cols) y += kh + gap;
    sv.contentSize = CGSizeMake(w, y + 8);
}

- (void)specialModeChanged:(UISegmentedControl *)seg {
    gSpecialMode = seg.selectedSegmentIndex;
    [self rebuildPanelContent];
}

- (void)specialKeyTapped:(UIButton *)sender {
    NSString *key = objc_getAssociatedObject(sender, kJBDataKey);
    if ([key isEqualToString:@"删除"]) {
        @try { [[self proxy] deleteBackward]; } @catch (id e) {}
        return;
    }
    if ([key isEqualToString:@"关闭"]) { [self closePanel]; return; }
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    if ([key isEqualToString:@"今天"] || [key isEqualToString:@"明天"]) {
        df.dateFormat = @"yyyy年M月d日";
        NSDate *d = [NSDate dateWithTimeIntervalSinceNow:
                     [key isEqualToString:@"明天"] ? 86400 : 0];
        [self insertText:[df stringFromDate:d]];
        return;
    }
    if ([key isEqualToString:@"现在"]) {
        df.dateFormat = @"HH:mm";
        [self insertText:[df stringFromDate:[NSDate date]]];
        return;
    }
    [self insertText:key];
}

#pragma mark - 手写涂鸦

- (void)buildDoodle:(UIView *)content {
    CGFloat w = content.bounds.size.width, h = content.bounds.size.height;
    // ★ 0.3.25：画板改成「撑满剩余高度」，只在下面留两行控件的位置。
    //   原来固定 104pt，手机上只够划一横，画不了东西。
    CGFloat bottomH = 96;
    CGFloat canvasH = MAX(150, h - bottomH - 8);
    gDoodle = [[JBDoodleView alloc] initWithFrame:CGRectMake(12, 8, w - 24, canvasH)];
    gDoodle.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [content addSubview:gDoodle];
    gDoodle.layer.cornerRadius = 12;
    gDoodle.layer.borderWidth = 1;
    gDoodle.layer.borderColor = [UIColor colorWithWhite:JBDark(content) ? 0.35 : 0.88 alpha:1].CGColor;

    // 调色：六个色点，横排
    NSArray<UIColor *> *colors = @[JBPrimaryColor(), JBAccentColor(),
        [UIColor colorWithRed:0.13 green:0.63 blue:0.44 alpha:1],
        [UIColor colorWithRed:1 green:0.35 blue:0.30 alpha:1],
        [UIColor colorWithRed:0.98 green:0.75 blue:0.10 alpha:1],
        [UIColor blackColor]];
    CGFloat y1 = 8 + canvasH + 8;
    CGFloat x = 12;
    for (UIColor *c in colors) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(x, y1, 30, 30);
        b.backgroundColor = c;
        b.layer.cornerRadius = 15;
        b.layer.borderWidth = 2;
        b.layer.borderColor = [UIColor colorWithWhite:0.85 alpha:1].CGColor;
        objc_setAssociatedObject(b, kJBDataKey, c, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [b addTarget:self action:@selector(doodleColor:) forControlEvents:UIControlEventTouchUpInside];
        [content addSubview:b];
        x += 36;
    }
    // 撤销 / 清空 / 生成：底部一排三等分
    CGFloat bw = (w - 24 - 16) / 3.0, y2 = y1 + 36;
    [content addSubview:[self cardButton:@"撤销" sub:nil
                                   frame:CGRectMake(12, y2, bw, 38)
                                  action:@selector(doodleUndo:) data:nil]];
    [content addSubview:[self cardButton:@"清空" sub:nil
                                   frame:CGRectMake(20 + bw, y2, bw, 38)
                                  action:@selector(doodleClear:) data:nil]];
    [content addSubview:[self primaryButton:@"生成"
                                      frame:CGRectMake(28 + bw * 2, y2, bw, 38)
                                     action:@selector(doodleExport:)]];
}

- (void)doodleColor:(UIButton *)sender {
    gDoodle.strokeColor = objc_getAssociatedObject(sender, kJBDataKey);
}
- (void)doodleUndo:(UIButton *)sender { [gDoodle undoStroke]; }
- (void)doodleClear:(UIButton *)sender { [gDoodle clearAll]; }
- (void)doodleExport:(UIButton *)sender {
    UIImage *img = [gDoodle exportImage];
    if (!img) { [self showToast:@"先画点什么"]; return; }
    [UIPasteboard generalPasteboard].image = img;
    [self showToast:@"已生成，长按输入框粘贴发送"];
}

#pragma mark - 皮肤美化面板

- (void)buildSkin:(UIView *)content {
    CGFloat w = content.bounds.size.width;
    NSArray<NSString *> *styles = @[@"蓝紫", @"深空灰", @"青蓝", @"粉白", @"橙红"];
    NSArray<NSArray<UIColor *> *> *grads = @[
        @[JBPrimaryColor(), JBAccentColor()],
        @[[UIColor colorWithRed:0.13 green:0.13 blue:0.17 alpha:1],
          [UIColor colorWithWhite:0.35 alpha:1]],
        @[[UIColor colorWithRed:0.10 green:0.76 blue:0.65 alpha:1],
          [UIColor colorWithRed:0.18 green:0.48 blue:1.00 alpha:1]],
        @[[UIColor colorWithRed:1 green:0.85 blue:0.91 alpha:1],
          [UIColor whiteColor]],
        @[[UIColor colorWithRed:1 green:0.54 blue:0.24 alpha:1],
          [UIColor colorWithRed:1 green:0.31 blue:0.31 alpha:1]],
    ];
    NSInteger cur = (NSInteger)JBDoublePref(@"skinStyle", 0);
    CGFloat sw = (w - 72) / 5.0;
    for (NSUInteger i = 0; i < styles.count; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
        b.frame = CGRectMake(12 + i * (sw + 12), 10, sw, 46);
        CAGradientLayer *g = [CAGradientLayer layer];
        g.frame = b.bounds;
        g.colors = @[(id)grads[i][0].CGColor, (id)grads[i][1].CGColor];
        g.startPoint = CGPointMake(0, 0); g.endPoint = CGPointMake(1, 1);
        g.cornerRadius = 12;
        [b.layer insertSublayer:g atIndex:0];
        b.layer.cornerRadius = 12;
        b.layer.masksToBounds = YES;
        b.layer.borderWidth = (cur == (NSInteger)i) ? 3 : 0;
        b.layer.borderColor = JBAccentColor().CGColor;
        [b setTitle:styles[i] forState:UIControlStateNormal];
        [b setTitleColor:(i == 3 ? [UIColor darkGrayColor] : [UIColor whiteColor])
                forState:UIControlStateNormal];
        b.titleLabel.font = [UIFont boldSystemFontOfSize:12];
        objc_setAssociatedObject(b, kJBDataKey, @(i), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        [b addTarget:self action:@selector(skinStyleTapped:) forControlEvents:UIControlEventTouchUpInside];
        [content addSubview:b];
    }
    [self skinSlider:content y:70 title:@"面板圆角" key:@"skinCornerRadius"
                 min:0 max:20 value:JBDoublePref(@"skinCornerRadius", 12)];
    [self skinSlider:content y:112 title:@"工具条透明度" key:@"skinOpacity"
                 min:0.3 max:1.0 value:JBDoublePref(@"skinOpacity", 0.92)];
    [self skinSlider:content y:154 title:@"字体大小" key:@"skinFontScale"
                 min:0.8 max:1.4 value:JBDoublePref(@"skinFontScale", 1.0)];
    [self skinSlider:content y:196 title:@"按钮间距" key:@"skinChipGap"
                 min:0 max:24 value:JBDoublePref(@"skinChipGap", 7)];
    [self skinSlider:content y:238 title:@"按钮宽度" key:@"skinChipPad"
                 min:18 max:60 value:JBDoublePref(@"skinChipPad", 30)];
}

- (void)skinSlider:(UIView *)content y:(CGFloat)y title:(NSString *)title
               key:(NSString *)key min:(double)min max:(double)max value:(double)value {
    CGFloat w = content.bounds.size.width;
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(12, y, 90, 20)];
    l.text = title;
    l.font = [UIFont systemFontOfSize:12.5];
    l.textColor = JBTextColor(content);
    [content addSubview:l];
    UISlider *s = [[UISlider alloc] initWithFrame:CGRectMake(104, y, w - 116, 20)];
    s.minimumValue = min; s.maximumValue = max; s.value = value;
    s.minimumTrackTintColor = JBPrimaryColor();
    objc_setAssociatedObject(s, kJBDataKey, key, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [s addTarget:self action:@selector(skinSliderChanged:)
        forControlEvents:UIControlEventValueChanged];
    [content addSubview:s];
}

- (void)skinStyleTapped:(UIButton *)sender {
    JBWritePref(@"skinStyle", objc_getAssociatedObject(sender, kJBDataKey));
    [self applySkin];
    // 就地重画：以前是 toggle 两次（关→开），面板会闪一下；
    // 而且 JBWritePref 会发偏好变更通知，重载逻辑会把整块面板拆掉。
    [self rebuildPanelContent];
}

- (void)skinSliderChanged:(UISlider *)sender {
    NSString *key = objc_getAssociatedObject(sender, kJBDataKey);
    JBWritePref(key, @(sender.value));
    if ([key isEqualToString:@"skinChipGap"] || [key isEqualToString:@"skinChipPad"])
        [self layoutChips];        // 间距/宽度是布局参数，不改皮肤也得重排
    [self applySkin];
}

@end
