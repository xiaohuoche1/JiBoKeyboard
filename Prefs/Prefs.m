#import <UIKit/UIKit.h>
#import "Preferences/PSListController.h"
#import "Preferences/PSSpecifier.h"
#import "../Shared/JBShared.h"
#import "../Shared/JBPet.h"

// 季伯键盘设置页：设置 → 季伯键盘

static NSString *const JBAuthorRepo = @"https://xiaohuoche1.github.io/jibo-repo/";
static const NSInteger JBQQGroupUin = 934601686;

#pragma mark - 视觉基调

// 0.3.47：设置页统一一套颜色。
// 分组标题/开关/链接行都用同一个强调色，危险操作单独用红，
// 不再让系统默认的灰标题灰开关把整页看得像半成品。
static UIColor *JBTintColor(void) {
    return [UIColor colorWithRed:0.361 green:0.365 blue:0.839 alpha:1.0];   // #5C5DD6
}
static UIColor *JBDangerColor(void) {
    return [UIColor colorWithRed:0.878 green:0.251 blue:0.251 alpha:1.0];   // #E04040
}
static UIColor *JBSubColor(void) {
    return [UIColor secondaryLabelColor];
}


static void JBWritePref(NSString *key, id value) {
    // 写缓存 + 全局文件 + 带载荷的 Darwin 广播：App 里的键盘立刻同步
    JBSetPrefValue(key, value);
}

#pragma mark - 单行文本设置（如「不记录的 App」）

@interface JBLineEditorController : UIViewController <UITextFieldDelegate>
@property (nonatomic, copy) NSString *prefKey;
@property (nonatomic, copy) NSString *hint;
@property (nonatomic, strong) UITextField *field;
@end

@implementation JBLineEditorController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                      target:self action:@selector(save)];
    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16, 90, self.view.bounds.size.width - 32, 60)];
    hint.numberOfLines = 0;
    hint.font = [UIFont systemFontOfSize:12.5];
    hint.textColor = [UIColor grayColor];
    hint.text = self.hint;
    [self.view addSubview:hint];

    self.field = [[UITextField alloc] initWithFrame:CGRectMake(16, 160, self.view.bounds.size.width - 32, 44)];
    self.field.borderStyle = UITextBorderStyleRoundedRect;
    self.field.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.field.autocorrectionType = UITextAutocorrectionTypeNo;
    self.field.keyboardType = UIKeyboardTypeASCIICapable;
    self.field.returnKeyType = UIReturnKeyDone;
    self.field.delegate = self;
    self.field.text = JBStringPref(self.prefKey) ?: @"";
    [self.view addSubview:self.field];
    [self.field becomeFirstResponder];
}
- (BOOL)textFieldShouldReturn:(UITextField *)tf { [self save]; return YES; }
- (void)save {
    NSString *v = [self.field.text stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    JBWritePref(self.prefKey, v ?: @"");
    [self.navigationController popViewControllerAnimated:YES];
}
@end

#pragma mark - 数值调节（带标题、当前值）

// 系统的 PSSliderCell 在真机上标题不显示、初值还错（显示 0.0 / 18.0 这种），
// 所以数值项统一改成「列表里显示当前值 → 点进二级页拖滑块」，标题和数值都看得见。
@interface JBValueSliderController : UIViewController
@property (nonatomic, copy) NSString *prefKey;
@property (nonatomic, copy) NSString *unit;          // 如 天 / 条 / %（可空）
@property (nonatomic, assign) double minV, maxV, defV;
@property (nonatomic, assign) BOOL percent;          // YES：0.3~1 显示成 30%~100%
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UISlider *slider;
@end

@implementation JBValueSliderController
- (BOOL)integerOnly { return !self.percent; }   // 天 / 条 这类只取整
- (NSString *)displayValue:(double)v {
    if (self.percent) return [NSString stringWithFormat:@"%.0f%%", v * 100.0];
    double shown = [self integerOnly] ? round(v) : v;
    if (![self integerOnly] && fabs(v - floor(v)) > 0.001)
        return [NSString stringWithFormat:@"%.1f%@", shown, self.unit ?: @""];
    return [NSString stringWithFormat:@"%.0f%@", shown, self.unit ?: @""];
}
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.edgesForExtendedLayout = UIRectEdgeNone;   // ★ 0.3.39：不钻到导航栏下面，否则大号数值压到「返回」和标题上
    if (!self.title.length) self.title = @"调节";

    UIView *card = [[UIView alloc] initWithFrame:CGRectZero];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    card.layer.cornerRadius = 12;
    [self.view addSubview:card];

    UILabel *cap = [[UILabel alloc] initWithFrame:CGRectZero];
    cap.translatesAutoresizingMaskIntoConstraints = NO;
    cap.text = self.title;
    cap.font = [UIFont systemFontOfSize:13];
    cap.textColor = [UIColor secondaryLabelColor];
    [card addSubview:cap];

    self.valueLabel = [[UILabel alloc] initWithFrame:CGRectZero];
    self.valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.valueLabel.font = [UIFont boldSystemFontOfSize:32];
    self.valueLabel.textColor = JBPrimaryColor();
    self.valueLabel.adjustsFontSizeToFitWidth = YES;
    self.valueLabel.minimumScaleFactor = 0.6;
    [card addSubview:self.valueLabel];

    UISlider *sl = [[UISlider alloc] initWithFrame:CGRectZero];
    sl.translatesAutoresizingMaskIntoConstraints = NO;
    sl.minimumValue = (float)self.minV;
    sl.maximumValue = (float)self.maxV;
    sl.continuous = YES;
    double cur = JBDoublePref(self.prefKey, self.defV);
    sl.value = (float)MIN(MAX(cur, self.minV), self.maxV);
    sl.tintColor = JBPrimaryColor();
    [sl addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [card addSubview:sl];
    self.slider = sl;

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectZero];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    hint.numberOfLines = 0;
    hint.font = [UIFont systemFontOfSize:12.5];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.text = [NSString stringWithFormat:@"范围 %.0f ~ %.0f%@，默认 %.0f%@。拖动即时生效，回到上一页会显示当前值。",
                 self.minV, self.maxV, self.unit ?: @"", self.defV, self.unit ?: @""];
    [self.view addSubview:hint];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:safe.topAnchor constant:16],
        [card.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:16],
        [card.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-16],

        [cap.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [cap.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [cap.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

        [self.valueLabel.topAnchor constraintEqualToAnchor:cap.bottomAnchor constant:2],
        [self.valueLabel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [self.valueLabel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],

        [sl.topAnchor constraintEqualToAnchor:self.valueLabel.bottomAnchor constant:14],
        [sl.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [sl.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
        [sl.heightAnchor constraintEqualToConstant:32],
        [card.bottomAnchor constraintEqualToAnchor:sl.bottomAnchor constant:20],

        [hint.topAnchor constraintEqualToAnchor:card.bottomAnchor constant:12],
        [hint.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:18],
        [hint.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-18],
    ]];

    self.valueLabel.text = [self displayValue:sl.value];
}
- (void)sliderChanged:(UISlider *)sl {
    double v = (double)sl.value;
    if ([self integerOnly]) v = round(v);   // 17.5 天这种没意义的中间值直接收成整数
    self.valueLabel.text = [self displayValue:v];
    JBWritePref(self.prefKey, @(v));
}
@end

#pragma mark - 按钮排序

/// 与 Tweak.x 里 JBTabs() 的 id/显示名保持一致
static NSArray<NSArray<NSString *> *> *JBChipTable(void) {
    // id / 设置页标题 / 功能开关 key
    return @[@[@"copy",    @"复制（选中内容）",             @"featCopy"],
             @[@"paste",   @"粘贴",                       @"featPaste"],
             @[@"all",     @"全选",                       @"featSelectAll"],
             @[@"quick",   @"快捷输入码",                 @"featShortcut"],
             @[@"clip",    @"剪贴板历史",                 @"featClip"],
             @[@"code",    @"验证码 / 取件码",            @"featCode"],
             @[@"notif",   @"通知历史",                   @"featNotif"],
             @[@"ocr",     @"取字（图片转文字）",          @"featOCR"],
             @[@"meme",    @"表情（大字生成）",            @"featMeme"],
             @[@"draft",   @"草稿保险箱",                 @"featDraft"],
             @[@"typo",    @"错别字检查",                 @"featTypo"],
             @[@"special", @"小键盘（车牌/金额/日期）",     @"featSpecial"],
             @[@"doodle",  @"涂鸦板",                    @"featDoodle"],
             @[@"skin",    @"美化（工具条配色）",          @"featSkin"]];
}

/// 已保存的自定义顺序 + 表里新增但没存过的项（补在末尾）
static NSArray<NSString *> *JBSavedChipOrder(void) {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    id saved = JBPrefs()[@"chipOrder"];
    if ([saved isKindOfClass:[NSArray class]]) {
        for (NSString *tid in (NSArray *)saved) {
            for (NSArray<NSString *> *row in JBChipTable())
                if ([row[0] isEqualToString:tid] && ![ids containsObject:tid]) [ids addObject:tid];
        }
    }
    for (NSArray<NSString *> *row in JBChipTable())
        if (![ids containsObject:row[0]]) [ids addObject:row[0]];
    return ids;
}

@interface JBChipOrderController : UITableViewController
@property (nonatomic, strong) NSMutableArray<NSString *> *ids;
@end

@implementation JBChipOrderController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"按钮顺序";
    self.tableView.editing = YES;
    self.navigationItem.rightBarButtonItem =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemSave
                                                      target:self action:@selector(saveOrder)];
    self.ids = [JBSavedChipOrder() mutableCopy];
}

- (void)saveOrder {
    JBWritePref(@"chipOrder", self.ids);
    [self.navigationController popViewControllerAnimated:YES];
}

- (NSString *)nameForID:(NSString *)tid {
    for (NSArray<NSString *> *row in JBChipTable())
        if ([row[0] isEqualToString:tid]) return row[1];
    return tid;
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return self.ids.count;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"chipOrderCell"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault
                                   reuseIdentifier:@"chipOrderCell"];
    c.textLabel.text = [self nameForID:self.ids[ip.row]];
    c.showsReorderControl = YES;
    c.selectionStyle = UITableViewCellSelectionStyleNone;
    return c;
}

- (UITableViewCellEditingStyle)tableView:(UITableView *)tv
           editingStyleForRowAtIndexPath:(NSIndexPath *)ip {
    return UITableViewCellEditingStyleNone;   // 只拖动排序，不给删除
}

- (BOOL)tableView:(UITableView *)tv canMoveRowAtIndexPath:(NSIndexPath *)ip { return YES; }

- (void)tableView:(UITableView *)tv moveRowAtIndexPath:(NSIndexPath *)from
      toIndexPath:(NSIndexPath *)to {
    NSString *tid = self.ids[from.row];
    [self.ids removeObjectAtIndex:from.row];
    [self.ids insertObject:tid atIndex:to.row];
}

@end

#pragma mark - 快捷输入码编辑器

@interface JBShortcutEditorController : UIViewController
@property (nonatomic, strong) UITextView *textView;
@end

@implementation JBShortcutEditorController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"快捷输入码";
    self.view.backgroundColor = [UIColor systemBackgroundColor];
    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(16, 100, self.view.bounds.size.width - 32, 64)];
    hint.numberOfLines = 0;
    hint.font = [UIFont systemFontOfSize:13];
    hint.textColor = [UIColor grayColor];
    hint.text = @"一行一条，格式：码=展开内容\n例：dz=广东省深圳市…  sjh=13812345678\n变量：{date} 日期  {time} 时间  {week} 星期";
    [self.view addSubview:hint];
    self.textView = [[UITextView alloc]
        initWithFrame:CGRectMake(16, 170, self.view.bounds.size.width - 32, 300)];
    self.textView.font = [UIFont monospacedSystemFontOfSize:15 weight:UIFontWeightRegular];
    self.textView.layer.cornerRadius = 12;
    self.textView.layer.borderWidth = 1;
    self.textView.layer.borderColor = [UIColor colorWithWhite:0.85 alpha:1].CGColor;
    self.textView.autocorrectionType = UITextAutocorrectionTypeNo;
    self.textView.autocapitalizationType = UITextAutocapitalizationTypeNone;
    NSString *raw = JBStringPref(@"shortcutCodes");
    self.textView.text = raw.length ? raw :
        @"dz=请在这里填你的地址\nsjh=请在这里填你的手机号\nrq={date}\nsj={time}\nxq={week}";
    [self.view addSubview:self.textView];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc]
        initWithTitle:@"保存" style:UIBarButtonItemStyleDone
               target:self action:@selector(save)];
}
- (void)save {
    JBWritePref(@"shortcutCodes", self.textView.text ?: @"");
    [self.navigationController popViewControllerAnimated:YES];
}
@end

#pragma mark - 设置主页

@interface JiBoKeyboardRootController : PSListController
@property (nonatomic, copy) NSArray<NSString *> *jbSections;   // 每个 section 的标题（空串=不画标题）
@end

#pragma mark - 顶部概览卡（版本 + 宠物等级 + 今日/累计字数）

@interface JBOverviewCell : PSTableCell
@property (nonatomic, strong) UILabel *jbTitleL;
@property (nonatomic, strong) UILabel *jbSubL;
@property (nonatomic, strong) UILabel *jbStatsL;
@property (nonatomic, strong) UIView *card;
@property (nonatomic, strong) UIView *accentBar;
@end

@implementation JBOverviewCell

- (instancetype)initWithStyle:(UITableViewCellStyle)style
               reuseIdentifier:(NSString *)reuseIdentifier
                    specifier:(PSSpecifier *)specifier {
    self = [super initWithStyle:style reuseIdentifier:reuseIdentifier specifier:specifier];
    if (!self) return nil;
    @try {
        self.backgroundColor = [UIColor clearColor];
        self.contentView.backgroundColor = [UIColor clearColor];
        self.selectionStyle = UITableViewCellSelectionStyleNone;

        self.card = [[UIView alloc] init];
        self.card.translatesAutoresizingMaskIntoConstraints = NO;
        self.card.layer.cornerRadius = 14;
        self.card.layer.cornerCurve = kCACornerCurveContinuous;
        self.card.backgroundColor = [JBTintColor() colorWithAlphaComponent:0.09];
        self.card.layer.borderWidth = 0.5;
        self.card.layer.borderColor = [JBTintColor() colorWithAlphaComponent:0.22].CGColor;
        [self.contentView addSubview:self.card];

        self.accentBar = [[UIView alloc] init];
        self.accentBar.translatesAutoresizingMaskIntoConstraints = NO;
        self.accentBar.backgroundColor = JBTintColor();
        self.accentBar.layer.cornerRadius = 2;
        [self.card addSubview:self.accentBar];

        self.jbTitleL = [[UILabel alloc] init];
        self.jbTitleL.translatesAutoresizingMaskIntoConstraints = NO;
        self.jbTitleL.font = [UIFont systemFontOfSize:19 weight:UIFontWeightSemibold];
        self.jbTitleL.textColor = [UIColor labelColor];
        [self.card addSubview:self.jbTitleL];

        self.jbSubL = [[UILabel alloc] init];
        self.jbSubL.translatesAutoresizingMaskIntoConstraints = NO;
        self.jbSubL.font = [UIFont systemFontOfSize:12.5];
        self.jbSubL.textColor = JBSubColor();
        self.jbSubL.numberOfLines = 2;
        [self.card addSubview:self.jbSubL];

        self.jbStatsL = [[UILabel alloc] init];
        self.jbStatsL.translatesAutoresizingMaskIntoConstraints = NO;
        self.jbStatsL.font = [UIFont monospacedDigitSystemFontOfSize:12.5 weight:UIFontWeightMedium];
        self.jbStatsL.textColor = JBTintColor();
        [self.card addSubview:self.jbStatsL];

        CGFloat pad = 14;
        [NSLayoutConstraint activateConstraints:@[
            [self.card.topAnchor constraintEqualToAnchor:self.contentView.topAnchor constant:4],
            [self.card.bottomAnchor constraintEqualToAnchor:self.contentView.bottomAnchor constant:-8],
            [self.card.leadingAnchor constraintEqualToAnchor:self.contentView.leadingAnchor constant:16],
            [self.card.trailingAnchor constraintEqualToAnchor:self.contentView.trailingAnchor constant:-16],

            [self.accentBar.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:pad],
            [self.accentBar.topAnchor constraintEqualToAnchor:self.card.topAnchor constant:pad],
            [self.accentBar.widthAnchor constraintEqualToConstant:4],
            [self.accentBar.heightAnchor constraintEqualToConstant:20],

            [self.jbTitleL.leadingAnchor constraintEqualToAnchor:self.accentBar.trailingAnchor constant:8],
            [self.jbTitleL.centerYAnchor constraintEqualToAnchor:self.accentBar.centerYAnchor],
            [self.jbTitleL.trailingAnchor constraintLessThanOrEqualToAnchor:self.card.trailingAnchor constant:-pad],

            [self.jbStatsL.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:pad],
            [self.jbStatsL.trailingAnchor constraintLessThanOrEqualToAnchor:self.card.trailingAnchor constant:-pad],
            [self.jbStatsL.topAnchor constraintEqualToAnchor:self.jbTitleL.bottomAnchor constant:8],

            [self.jbSubL.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:pad],
            [self.jbSubL.trailingAnchor constraintLessThanOrEqualToAnchor:self.card.trailingAnchor constant:-pad],
            [self.jbSubL.topAnchor constraintEqualToAnchor:self.jbStatsL.bottomAnchor constant:5],
            [self.jbSubL.bottomAnchor constraintEqualToAnchor:self.card.bottomAnchor constant:-pad],
        ]];
    } @catch (id e) {}
    return self;
}

- (void)refreshCellContentsWithSpecifier:(PSSpecifier *)specifier {
    [super refreshCellContentsWithSpecifier:specifier];
    @try {
        NSString *title = [specifier propertyForKey:@"jbTitle"];
        NSString *stats = [specifier propertyForKey:@"jbStats"];
        NSString *sub   = [specifier propertyForKey:@"jbSub"];
        self.jbTitleL.text = title.length ? title : @"季伯键盘";
        self.jbStatsL.text = stats ?: @"";
        self.jbSubL.text = sub ?: @"";
    } @catch (id e) {}
}

@end


#pragma mark - 小宠物形象选择

@interface JBPetPickerController : UITableViewController
@end

@implementation JBPetPickerController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"小宠物形象";
}
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)JBPetTable().count;
}
- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *c = [tv dequeueReusableCellWithIdentifier:@"petCell"];
    if (!c) c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
                                   reuseIdentifier:@"petCell"];
    NSArray<NSString *> *row = JBPetTable()[ip.row];
    c.textLabel.text = row[1];
    c.detailTextLabel.text = row[2];
    c.imageView.image = JBPetImage(row[0], NO);   // 与工具条同一套矢量画法
    c.imageView.contentMode = UIViewContentModeScaleAspectFit;
    c.accessoryType = [row[0] isEqualToString:JBPetKind()] ? UITableViewCellAccessoryCheckmark
                                                           : UITableViewCellAccessoryNone;
    return c;
}
- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    JBWritePref(@"petKind", JBPetTable()[ip.row][0]);
    [tv reloadData];
    [self.navigationController popViewControllerAnimated:YES];
}
@end

@implementation JiBoKeyboardRootController

/// PSLinkCell 只有在 detail 指了二级控制器时才会跳页，我们这种「自己开页」的行会被吞掉触摸。
/// 所以在选中回调里拦下来，直接按 jbKey 打开数值调节页。
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    PSSpecifier *sp = nil;
    @try { sp = [self specifierAtIndexPath:indexPath]; } @catch (id e) {}
    if (sp && [[sp propertyForKey:@"jbValueRow"] boolValue]) {
        [tableView deselectRowAtIndexPath:indexPath animated:YES];
        NSString *push = [sp propertyForKey:@"jbRowPush"];
        if ([push isKindOfClass:[NSString class]] && push.length) {
            SEL sel = NSSelectorFromString(push);
            if ([self respondsToSelector:sel]) {
                IMP imp = [self methodForSelector:sel];
                void (*fn)(id, SEL, id) = (void (*)(id, SEL, id))imp;
                fn(self, sel, sp);
                return;
            }
        }
        [self openValueSlider:sp];
        return;
    }
    [super tableView:tableView didSelectRowAtIndexPath:indexPath];
}


- (PSSpecifier *)switchSpec:(NSString *)name key:(NSString *)key def:(BOOL)def {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self
        set:@selector(setValue:specifier:) get:@selector(getValue:)
        detail:nil cell:PSSwitchCell edit:nil];
    [s setProperty:key forKey:@"jbKey"];
    [s setProperty:@(def) forKey:@"jbDefault"];
    // 标准 PSSwitchCell 要显式指明偏好域，否则它会写 bundle 自己的域，
    // 键盘本体读 com.jibo.jibokeyboard 拿不到新值（表现为开关关了但工具条还在）。
    [s setProperty:JBPrefsDomain forKey:@"defaults"];
    return s;
}

- (PSSpecifier *)editSpec:(NSString *)name key:(NSString *)key placeholder:(NSString *)ph {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self
        set:@selector(setValue:specifier:) get:@selector(getValue:)
        detail:nil cell:PSEditTextCell edit:nil];
    [s setProperty:key forKey:@"jbKey"];
    [s setProperty:@"" forKey:@"jbDefault"];
    if (ph) [s setProperty:ph forKey:@"placeholder"];
    [s setProperty:JBPrefsDomain forKey:@"defaults"];
    return s;
}

/// 数值项在列表里直接显示当前值，点进去是带标题的滑块页（代替标题渲染不出来的 PSSliderCell）
- (PSSpecifier *)valueSpec:(NSString *)name key:(NSString *)key
                       min:(double)min max:(double)max def:(double)def
                      unit:(NSString *)unit percent:(BOOL)percent {
    NSString *shown = [self shownValueForKey:key def:def unit:unit percent:percent];
    PSSpecifier *sp = [PSSpecifier preferenceSpecifierNamed:
            [NSString stringWithFormat:@"%@（%@）", name, shown]
        target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
    [sp setProperty:key forKey:@"jbKey"];
    [sp setProperty:@(min) forKey:@"jbMin"];
    [sp setProperty:@(max) forKey:@"jbMax"];
    [sp setProperty:@(def) forKey:@"jbDef"];
    [sp setProperty:unit ?: @"" forKey:@"jbUnit"];
    [sp setProperty:@(percent) forKey:@"jbPercent"];
    [sp setProperty:@YES forKey:@"jbValueRow"];   // 标记：自己跳页，别交给 PSLinkCell 找 detail
    sp->action = @selector(openValueSlider);
    return sp;
}

- (NSString *)shownValueForKey:(NSString *)key def:(double)def unit:(NSString *)unit percent:(BOOL)percent {
    double v = JBDoublePref(key, def);
    if (percent) return [NSString stringWithFormat:@"%.0f%%", v * 100.0];
    return [NSString stringWithFormat:@"%.0f%@", round(v), unit ?: @""];   // 17.5 天 → 18 天
}

- (PSSpecifier *)buttonSpec:(NSString *)name action:(SEL)action {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self
        set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
    s->action = action;
    return s;
}

/// 危险操作（清空/重置）：文字标红，跟普通按钮区分开
- (PSSpecifier *)dangerButtonSpec:(NSString *)name action:(SEL)action {
    PSSpecifier *s = [self buttonSpec:name action:action];
    [s setProperty:@YES forKey:@"jbDanger"];
    return s;
}

/// 纯跳转行：PSLinkCell 没配 detail 时点不动，所以带 jbRowPush 标记，
/// 由本控制器的 didSelectRowAtIndexPath 统一处理
- (PSSpecifier *)pushSpec:(NSString *)name subtitle:(NSString *)sub push:(SEL)sel {
    PSSpecifier *s = [PSSpecifier preferenceSpecifierNamed:name target:self
        set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
    s->action = sel;
    [s setProperty:@YES forKey:@"jbValueRow"];
    [s setProperty:NSStringFromSelector(sel) forKey:@"jbRowPush"];
    if (sub) [s setProperty:sub forKey:@"jbRowSub"];
    return s;
}

/// 全部版本的更新内容（点「更新记录」进去看，别再整段摊在设置页里占屏）
- (void)openChangelog:(PSSpecifier *)sp {
    NSMutableString *body = [NSMutableString string];
    for (NSDictionary *e in JBChangelogAll()) {
        NSString *ver = e[@"ver"] ?: @"";
        [body appendFormat:@"■ %@%@\n", ver, [ver isEqualToString:JBVersionString()] ? @"（当前）" : @""];
        for (NSString *it in e[@"items"]) [body appendFormat:@"· %@\n", it];
        [body appendString:@"\n"];
    }
    UIViewController *vc = [[UIViewController alloc] init];
    vc.title = @"更新记录";
    vc.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    UITextView *tv = [[UITextView alloc] initWithFrame:CGRectZero];
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    tv.editable = NO;
    tv.alwaysBounceVertical = YES;
    tv.backgroundColor = [UIColor clearColor];
    tv.textContainerInset = UIEdgeInsetsMake(14, 14, 24, 14);
    NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
    ps.lineSpacing = 4.0;
    tv.attributedText = [[NSAttributedString alloc] initWithString:body attributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:13.5],
        NSForegroundColorAttributeName: [UIColor labelColor],
        NSParagraphStyleAttributeName: ps,
    }];
    [vc.view addSubview:tv];
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.topAnchor],
        [tv.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:vc.view.bottomAnchor],
    ]];
    [self.navigationController pushViewController:vc animated:YES];
}

- (PSSpecifier *)group:(NSString *)name footer:(NSString *)footer {
    PSSpecifier *g = [PSSpecifier groupSpecifierWithName:name];
    if (footer) [g setProperty:footer forKey:PSFooterTextGroupKey];
    return g;
}

- (void)maybeShowUpdateNotice {
    if (!self.view.window) return;
    if (self.presentedViewController) return;
    NSDictionary *p = JBPrefs();
    if (![p isKindOfClass:[NSDictionary class]]) p = @{};
    id flag = p[@"updNotice"];
    if (flag && ![flag boolValue]) return;                 // 用户关了就不再弹
    NSString *ver = JBVersionString();
    NSString *seen = JBStringPref(@"updSeen");
    if ([seen isKindOfClass:[NSString class]] && [seen isEqualToString:ver]) return;
    NSString *text = JBChangelogText(ver);
    UIAlertController *ac = [UIAlertController
        alertControllerWithTitle:[NSString stringWithFormat:@"季伯键盘已更新到 %@", ver]
                         message:text
                  preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"知道了" style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        JBSetPrefValue(@"updSeen", ver);
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (NSString *)statsHeaderText {
    id shared = JBSharedGet(@"stats");   // 键盘在别的沙盒里写，只能走共享域
    NSDictionary *s = [shared isKindOfClass:[NSDictionary class]] ? shared : JBReadJSON(@"stats.json");
    NSInteger today = [s[@"today"] integerValue];
    NSInteger total = [s[@"total"] integerValue];
    NSArray<NSNumber *> *marks = @[@0, @200, @600, @1500, @3000, @6000, @12000, @25000, @50000, @100000];
    NSInteger lv = 1;
    for (NSNumber *m in marks) if (total >= m.integerValue) lv = [marks indexOfObject:m] + 1;
    return [NSString stringWithFormat:@"小宠物 Lv.%ld · 今日 %ld 字 · 累计 %ld 字",
            (long)lv, (long)today, (long)total];
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    NSMutableArray *specs = [NSMutableArray array];
    NSMutableArray<NSString *> *sections = [NSMutableArray array];

    // ---------- 0 概览卡（不再用一整段文字当标题） ----------
    [sections addObject:@""];                       // 这一节不画标题，卡片自己就是头
    PSSpecifier *ov = [PSSpecifier preferenceSpecifierNamed:@"" target:self set:nil get:nil
                                                       detail:nil cell:PSStaticTextCell edit:nil];
    [ov setProperty:@"JBOverviewCell" forKey:@"cellClass"];
    [ov setProperty:@"季伯键盘" forKey:@"jbTitle"];
    [ov setProperty:[NSString stringWithFormat:@"版本 %@ · 作者 季伯腾", JBVersionString()]
             forKey:@"jbSub"];
    [ov setProperty:[self statsHeaderText] forKey:@"jbStats"];
    [specs addObject:ov];

    // ---------- 1 总开关 ----------
    [sections addObject:@"总开关"];
    [specs addObject:[self group:@"总开关" footer:
        @"关掉后工具条、面板、宠物全部退出，设置保留。改完不用注销，键盘再弹一次就生效。"]];
    [specs addObject:[self switchSpec:@"启用季伯键盘" key:@"enabled" def:YES]];

    // ---------- 2 工具条 ----------
    [sections addObject:@"工具条"];
    [specs addObject:[self group:@"工具条" footer:
        @"「按钮顺序」拖动即改键盘上胶囊的排列次序；列表里的开关决定哪些按钮出现。"
         "工具条底色自动跟随输入法（系统键盘灰 / 深灰），不用手动选。"]];
    [specs addObject:[self switchSpec:@"全局生效（App 没挂上时自动用浮层兜底）"
                                  key:@"featOverlayFallback" def:YES]];
    [specs addObject:[self switchSpec:@"工具条双排（一排放不下换两排）" key:@"skinTwoRow" def:NO]];
    PSSpecifier *order = [PSSpecifier preferenceSpecifierNamed:@"按钮顺序（拖动调整）" target:self
        set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
    order->action = @selector(openChipOrder);
    [specs addObject:order];
    PSSpecifier *edit = [PSSpecifier preferenceSpecifierNamed:@"编辑快捷输入码" target:self
        set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
    edit->action = @selector(openShortcutEditor);
    [specs addObject:edit];

    // ---------- 3 按钮显示 ----------
    [sections addObject:@"按钮显示"];
    [specs addObject:[self group:@"按钮显示" footer:
        @"「复制 / 粘贴 / 全选」是直接动作，点一下作用于当前输入框（复制＝整框复制）；"
         "其余按钮点开面板。"]];
    for (NSString *tid in JBSavedChipOrder()) {
        for (NSArray<NSString *> *row in JBChipTable()) {
            if (![row[0] isEqualToString:tid]) continue;
            [specs addObject:[self switchSpec:row[1] key:row[2] def:YES]];
            break;
        }
    }

    // ---------- 4 小宠物 ----------
    [sections addObject:@"小宠物"];
    [specs addObject:[self group:@"小宠物" footer:
        @"打字就长经验，连击会蹦一下。今日字数按天记，换 App、重装、换宠物都不会清零。"]];
    [specs addObject:[self switchSpec:@"打字统计小宠物" key:@"featPet" def:YES]];
    [specs addObject:[self switchSpec:@"宠物动作（跳/点头/歪头/眨眼）" key:@"featPetAnim" def:YES]];
    [specs addObject:[self switchSpec:@"宠物技能（连击、升级特效）" key:@"featPetSkill" def:YES]];
    PSSpecifier *pet = [PSSpecifier preferenceSpecifierNamed:
            [NSString stringWithFormat:@"小宠物形象（%@）", JBPetName(JBPetKind())]
        target:self set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
    pet->action = @selector(openPetPicker);
    [specs addObject:pet];

    // ---------- 5 通知历史 ----------
    [sections addObject:@"通知历史"];
    [specs addObject:[self group:@"通知历史" footer:
        @"通知只存本机，只能记录装上之后来的通知；App 隐藏了预览的只能记到标题。"]];
    [specs addObject:[self valueSpec:@"保留天数" key:@"notifKeepDays" min:1 max:30 def:7 unit:@" 天" percent:NO]];
    [specs addObject:[self valueSpec:@"最多条数" key:@"notifMaxCount" min:50 max:500 def:200 unit:@" 条" percent:NO]];
    [specs addObject:[self switchSpec:@"敏感内容打码显示" key:@"notifMaskSensitive" def:YES]];
    PSSpecifier *excl = [PSSpecifier preferenceSpecifierNamed:@"不记录的 App" target:self
        set:nil get:nil detail:nil cell:PSLinkCell edit:nil];
    excl->action = @selector(openNotifExcludeEditor);
    [specs addObject:excl];

    // ---------- 6 数据与清理（危险操作统一红色，按「从小到大」排） ----------
    [sections addObject:@"数据与清理"];
    [specs addObject:[self group:@"数据与清理" footer:
        [NSString stringWithFormat:@"清理只删对应功能的数据，不动设置与打字统计。\n日志：%@/JiBoKeyboard.log",
         JBSharedDir()]]];
    [specs addObject:[self dangerButtonSpec:@"重置打字统计" action:@selector(resetStats)]];
    [specs addObject:[self dangerButtonSpec:@"清空草稿" action:@selector(clearDrafts)]];
    [specs addObject:[self dangerButtonSpec:@"清空验证码记录" action:@selector(clearCodes)]];
    [specs addObject:[self dangerButtonSpec:@"清空剪贴板历史" action:@selector(clearClipboard)]];
    [specs addObject:[self dangerButtonSpec:@"清空通知历史" action:@selector(clearNotifications)]];
    [specs addObject:[self switchSpec:@"调试日志（排障用）" key:@"debugLog" def:NO]];

    // ---------- 7 更新内容 ----------
    [sections addObject:@"更新内容"];
    [specs addObject:[self group:@"更新内容" footer:
        @"每次更新后第一次打开本页会弹一次新版说明；想回看历史改动点上面那一行。"]];
    [specs addObject:[self pushSpec:@"查看更新记录" subtitle:nil push:@selector(openChangelog:)]];
    [specs addObject:[self switchSpec:@"更新后弹说明" key:@"updNotice" def:YES]];

    // ---------- 8 关于与支持（软件源固定置底） ----------
    [sections addObject:@"关于与支持"];
    [specs addObject:[self group:@"关于与支持" footer:
        [NSString stringWithFormat:@"季伯软件源（所有季伯插件都从这一个源更新）：\n%@\n作者 / 维护者：季伯腾",
         JBAuthorRepo]]];
    [specs addObject:[self buttonSpec:@"赞助一下（喝杯饮料）" action:@selector(showSponsor)]];
    [specs addObject:[self buttonSpec:[NSString stringWithFormat:@"加入 QQ 群（%ld）", (long)JBQQGroupUin]
                               action:@selector(joinQQGroup)]];
    [specs addObject:[self buttonSpec:@"打开季伯软件源（Sileo / Zebra）"
                               action:@selector(openAuthorRepo)]];

    self.jbSections = sections;
    _specifiers = specs;
    return _specifiers;
}

#pragma mark - 视觉：分组标题 / 开关着色 / 危险按钮 / 概览卡高度

- (UIView *)tableView:(UITableView *)tv viewForHeaderInSection:(NSInteger)section {
    NSString *title = (section >= 0 && section < (NSInteger)self.jbSections.count)
                        ? self.jbSections[section] : @"";
    if (!title.length) {   // 概览卡那一节：不画标题，只留一点上边距
        UIView *blank = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tv.bounds.size.width, 6)];
        return blank;
    }
    UIView *box = [[UIView alloc] initWithFrame:CGRectMake(0, 0, tv.bounds.size.width, 30)];
    UILabel *l = [[UILabel alloc] initWithFrame:CGRectMake(20, 6, tv.bounds.size.width - 40, 20)];
    l.text = title;
    l.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    l.textColor = JBTintColor();
    [box addSubview:l];
    return box;
}

- (CGFloat)tableView:(UITableView *)tv heightForHeaderInSection:(NSInteger)section {
    NSString *title = (section >= 0 && section < (NSInteger)self.jbSections.count)
                        ? self.jbSections[section] : @"";
    return title.length ? 30.0 : 6.0;
}

- (CGFloat)tableView:(UITableView *)tv heightForRowAtIndexPath:(NSIndexPath *)ip {
    PSSpecifier *sp = nil;
    @try { sp = [self specifierAtIndexPath:ip]; } @catch (id e) {}
    if (sp && [sp propertyForKey:@"jbTitle"]) return 92.0;
    @try { return [super tableView:tv heightForRowAtIndexPath:ip]; } @catch (id e) {}
    return UITableViewAutomaticDimension;
}

/// 把每个 cell 里的 UISwitch 换成强调色；危险按钮行文字变红。
- (void)tableView:(UITableView *)tv willDisplayCell:(UITableViewCell *)cell
                                            forRowAtIndexPath:(NSIndexPath *)ip {
    @try {
        PSSpecifier *sp = nil;
        @try { sp = [self specifierAtIndexPath:ip]; } @catch (id e) {}
        for (UIView *v in cell.contentView.subviews)
            if ([v isKindOfClass:[UISwitch class]]) ((UISwitch *)v).onTintColor = JBTintColor();
        if (sp && [[sp propertyForKey:@"jbDanger"] boolValue]) {
            if ([cell respondsToSelector:@selector(textLabel)])
                cell.textLabel.textColor = JBDangerColor();
        }
    } @catch (id e) {}
}

- (void)tableView:(UITableView *)tv willDisplayFooterView:(UIView *)view forSection:(NSInteger)section {
    @try {
        UITableViewHeaderFooterView *hv = (UITableViewHeaderFooterView *)view;
        if ([hv respondsToSelector:@selector(textLabel)]) {
            hv.textLabel.font = [UIFont systemFontOfSize:12.5];
            hv.textLabel.textColor = JBSubColor();
        }
    } @catch (id e) {}
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 更新说明：等页面出来再弹，避免和 reloadSpecifiers 抢主线程
    __weak typeof(self) weakNotice = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        @try { [weakNotice maybeShowUpdateNotice]; } @catch (id e) { }
    });
    // 回到设置页：先用本地最新副本立即出界面（不留白），再请小助手补推一次
    JBReloadPrefsCache();
    _specifiers = nil;
    [self reloadSpecifiers];
    __weak typeof(self) weakSelf = self;
    JBHelperRequestValue(@"prefs", ^(id value) {
        // ★ 设置 App 一崩用户连关都关不掉，所以这里层层防御：
        //   任何一步出问题都只记录日志，绝不让异常冒到主线程 runloop。
        @try {
            __strong typeof(weakSelf) ws = weakSelf;
            if (!ws) return;
            if (!value || ![value isKindOfClass:[NSDictionary class]]) return;
            NSDictionary *dict = [value copy];
            if (!dict.count) return;
            JBMergePrefsCache(dict);
            ws->_specifiers = nil;
            [ws reloadSpecifiers];
        } @catch (id e) { }
    });
    JBHelperRequestValue(@"stats", ^(id value) {
        @try {
            if (!value) return;
            JBMergeSharedCache(@"stats", value);
            __strong typeof(weakSelf) ws = weakSelf;
            if (!ws) return;
            ws->_specifiers = nil;
            [ws reloadSpecifiers];
        } @catch (id e) { }
    });
}

- (id)getValue:(PSSpecifier *)spec {
    @try {
        NSString *key = [spec propertyForKey:@"jbKey"];
        if (!key.length) return nil;
        NSDictionary *p = JBPrefs();
        id v = [p isKindOfClass:[NSDictionary class]] ? p[key] : nil;
        if (v == [NSNull null]) v = nil;
        return v ?: [spec propertyForKey:@"jbDefault"];
    } @catch (id e) {
        return [spec propertyForKey:@"jbDefault"];
    }
}

- (void)setValue:(id)value specifier:(PSSpecifier *)spec {
    NSString *key = nil;
    @try { key = [spec propertyForKey:@"jbKey"]; } @catch (id e) { return; }
    if (!key) return;
    // 写：缓存 + 自己容器 prefs.json（__v+1）+ 响一声让小助手回灌所有 App
    JBWritePref(key, value);
    // 开关/滑块这类单值项改完，工具条要立刻反映 —— 不用等用户退出去重进
    if ([key hasPrefix:@"feat"] || [key isEqualToString:@"enabled"]) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.05 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) ws = weakSelf;
            if (!ws) return;
            ws->_specifiers = nil;
            [ws reloadSpecifiers];
        });
    }
}

- (void)openNotifExcludeEditor {
    JBLineEditorController *c = [[JBLineEditorController alloc] initWithNibName:nil bundle:nil];
    c.prefKey = @"notifExcludeApps";
    c.hint = @"填不想记录通知的 App 的 bundle id，多个用逗号分隔。\n例：com.alipay.iphoneclient, com.tencent.xin";
    c.title = @"不记录的 App";
    [self.navigationController pushViewController:c animated:YES];
}

- (void)openValueSlider:(PSSpecifier *)sp {
    JBValueSliderController *c = [[JBValueSliderController alloc] initWithNibName:nil bundle:nil];
    NSString *name = [sp name] ?: @"调节";
    NSRange r = [name rangeOfString:@"（"];
    if (r.location != NSNotFound) name = [name substringToIndex:r.location];
    c.title = name;
    c.prefKey = [sp propertyForKey:@"jbKey"];
    c.minV = [[sp propertyForKey:@"jbMin"] doubleValue];
    c.maxV = [[sp propertyForKey:@"jbMax"] doubleValue];
    c.defV = [[sp propertyForKey:@"jbDef"] doubleValue];
    NSString *u = [sp propertyForKey:@"jbUnit"];
    c.unit = [u isKindOfClass:[NSString class]] && u.length ? u : nil;
    c.percent = [[sp propertyForKey:@"jbPercent"] boolValue];
    [self.navigationController pushViewController:c animated:YES];
}

- (void)openPetPicker {
    JBPetPickerController *c = [[JBPetPickerController alloc] initWithStyle:UITableViewStyleGrouped];
    [self.navigationController pushViewController:c animated:YES];
}

- (void)openChipOrder {
    JBChipOrderController *c = [[JBChipOrderController alloc] initWithStyle:UITableViewStyleGrouped];
    [self.navigationController pushViewController:c animated:YES];
}

- (void)openShortcutEditor {
    [self.navigationController pushViewController:[[JBShortcutEditorController alloc] init]
                                         animated:YES];
}

- (void)clearDrafts { JBWriteJSON(@"drafts.json", @{}); JBSharedSet(@"drafts", @{}); }
- (void)clearCodes { JBWriteJSON(@"codes.json", @[]); JBSharedSet(@"codes", @[]); }
- (void)clearClipboard { JBWriteJSON(@"clipboard.json", @[]); JBSharedSet(@"clipboard", @[]); }
- (void)clearNotifications { JBWriteJSON(@"notifications.json", @[]); JBSharedSet(@"notifications", @[]); }
- (void)resetStats {
    // ★ 0.3.26：stats 改成「只增不减」合并后，普通写 0 会被合并逻辑顶回去，
    //   这里显式带 __reset 标记，共享层才会真的清零。
    NSDictionary *zero = @{@"date": @"", @"today": @0, @"total": @0, @"__reset": @YES};
    JBWriteJSON(@"stats.json", zero);
    JBSharedSet(@"stats", zero);
    _specifiers = nil;
    [self reloadSpecifiers];
}

#pragma mark - 提示

- (void)alertText:(NSString *)text {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"季伯键盘"
                                                               message:text
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"知道了"
                                          style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

#pragma mark - 作者源（Sileo / Zebra / Cydia）

// Sileo 认 sileo://source/<地址>，Zebra 认 zbra://sources/add/<地址>，Cydia 只认分享链。
// 三个挨个试，谁装了谁接住。Preferences 进程没声明 scheme 白名单，canOpenURL 一律返回 NO，
// 所以直接发，靠 openURL 完成回调判断到底成没成。
- (void)openAuthorRepo {
    NSArray<NSString *> *links = @[
        [@"sileo://source/" stringByAppendingString:JBAuthorRepo],
        [@"zbra://sources/add/" stringByAppendingString:JBAuthorRepo],
        [@"cydia://url/https://cydia.saurik.com/api/share#?source=" stringByAppendingString:JBAuthorRepo],
    ];
    [self tryStoreLink:links index:0];
}

- (void)tryStoreLink:(NSArray<NSString *> *)links index:(NSInteger)i {
    UIApplication *app = UIApplication.sharedApplication;
    if (i >= (NSInteger)links.count || !app) {
        [self alertText:[@"这台机上没找到 Sileo / Zebra / Cydia。\n源地址：\n"
                        stringByAppendingString:JBAuthorRepo]];
        return;
    }
    NSURL *url = [NSURL URLWithString:links[i]];
    if (!url) { [self tryStoreLink:links index:i + 1]; return; }
    __weak typeof(self) weakSelf = self;
    [app openURL:url options:@{} completionHandler:^(BOOL ok) {
        if (!ok) [weakSelf tryStoreLink:links index:i + 1];
    }];
}

#pragma mark - 赞助面板

// 半透明蒙层 + 圆角卡片 + 收款码；SponsorQR.png 缺失时降级成文字提示。
- (void)showSponsor {
    UIViewController *vc = [[UIViewController alloc] init];
    vc.modalPresentationStyle = UIModalPresentationOverFullScreen;
    vc.view.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];

    UIControl *backdrop = [[UIControl alloc] initWithFrame:vc.view.bounds];
    backdrop.backgroundColor = [UIColor clearColor];
    [backdrop addTarget:self action:@selector(closeSponsorPanel)
       forControlEvents:UIControlEventTouchUpInside];
    backdrop.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [vc.view addSubview:backdrop];

    UIView *card = [[UIView alloc] init];
    card.backgroundColor = [UIColor secondarySystemBackgroundColor];
    card.layer.cornerRadius = 16.0;
    card.layer.masksToBounds = YES;
    card.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view addSubview:card];

    UILabel *title = [[UILabel alloc] init];
    title.text = @"赞助一下（喝杯饮料）";
    title.font = [UIFont boldSystemFontOfSize:17];
    title.textAlignment = NSTextAlignmentCenter;
    title.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:title];

    UIImage *qrImage = [UIImage imageNamed:@"SponsorQR.png"
                                  inBundle:[NSBundle bundleForClass:[self class]]
             compatibleWithTraitCollection:nil];
    UIImageView *qr = [[UIImageView alloc] initWithImage:qrImage];
    qr.contentMode = UIViewContentModeScaleAspectFit;
    qr.layer.cornerRadius = 8.0;
    qr.layer.masksToBounds = YES;
    qr.hidden = (qrImage == nil);
    qr.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:qr];

    UILabel *hint = [[UILabel alloc] init];
    hint.text = qrImage ? @"微信扫一扫上面的二维码即可赞助，也可以截图后从相册选图付款"
                        : @"本包里没带收款码（SponsorQR.png）。\n进 QQ 群找群主，或直接找季伯腾赞助。";
    hint.font = [UIFont systemFontOfSize:13];
    hint.textColor = [UIColor secondaryLabelColor];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.numberOfLines = 0;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:hint];

    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    [close setTitle:@"关闭" forState:UIControlStateNormal];
    close.titleLabel.font = [UIFont systemFontOfSize:15];
    [close addTarget:self action:@selector(closeSponsorPanel)
    forControlEvents:UIControlEventTouchUpInside];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:close];

    NSMutableArray *constraints = [NSMutableArray arrayWithArray:@[
        [card.centerXAnchor constraintEqualToAnchor:vc.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:vc.view.centerYAnchor],
        [card.widthAnchor constraintEqualToConstant:300.0],

        [title.topAnchor constraintEqualToAnchor:card.topAnchor constant:16.0],
        [title.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16.0],
        [title.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16.0],

        [qr.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:12.0],
        [qr.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],

        [hint.topAnchor constraintEqualToAnchor:qr.bottomAnchor constant:10.0],
        [hint.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:20.0],
        [hint.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-20.0],

        [close.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:6.0],
        [close.centerXAnchor constraintEqualToAnchor:card.centerXAnchor],
        [close.heightAnchor constraintEqualToConstant:40.0],
        [close.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-10.0],
    ]];
    if (qrImage) {
        [constraints addObjectsFromArray:@[
            [qr.widthAnchor constraintEqualToConstant:200.0],
            [qr.heightAnchor constraintEqualToConstant:272.0],
        ]];
    } else {
        [constraints addObject:[qr.heightAnchor constraintEqualToConstant:0.0]];
    }
    [NSLayoutConstraint activateConstraints:constraints];

    [self presentViewController:vc animated:YES completion:nil];
}

- (void)closeSponsorPanel {
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - QQ 群

- (void)joinQQGroup {
    NSString *deep = [NSString stringWithFormat:
        @"mqqapi://card/show_pslcard?src_type=internal&version=1&uin=%ld&card_type=group&source=qrcode",
        (long)JBQQGroupUin];
    NSURL *qq = [NSURL URLWithString:deep];
    __weak typeof(self) weakSelf = self;
    if (qq && [UIApplication.sharedApplication respondsToSelector:
               @selector(openURL:options:completionHandler:)]) {
        [UIApplication.sharedApplication openURL:qq options:@{}
                               completionHandler:^(BOOL ok) {
            if (!ok) [weakSelf openQQGroupWeb];
        }];
    } else {
        [self openQQGroupWeb];
    }
}

- (void)openQQGroupWeb {
    NSURL *web = [NSURL URLWithString:
        [NSString stringWithFormat:@"https://qun.qq.com/?groupuin=%ld", (long)JBQQGroupUin]];
    if (web) [UIApplication.sharedApplication openURL:web options:@{} completionHandler:nil];
}

@end
