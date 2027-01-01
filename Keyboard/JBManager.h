#import <UIKit/UIKit.h>
#import "../Shared/JBShared.h"

NS_ASSUME_NONNULL_BEGIN

@class JBDoodleView;

/// 季伯键盘管理器：工具条 + 面板 + 十个功能的调度。
/// 0.3.0 起走系统键盘层：注入宿主 App（com.apple.UIKit 过滤），
/// 工具条作为 inputAccessoryView 挂在任意键盘上方，不再注入输入法扩展。
@interface JBKeyboardManager : NSObject

+ (instancetype)shared;
@property (nonatomic, weak, nullable) UIInputViewController *controller; // 旧路线遗留，0.3.0 不再使用
@property (nonatomic, weak, nullable) UIResponder *currentResponder;       // 当前输入框
@property (nonatomic, strong, nullable) UIView *accessoryContainer;        // [原 accessory + 工具条 + 面板]
@property (nonatomic, weak, nullable) UIView *originalAccessory;           // App 自己的 accessory，绝不丢弃
@property (nonatomic, strong, nullable) UIView *toolbar;
@property (nonatomic, strong, nullable) UIView *panel;
@property (nonatomic, copy, nullable) NSString *openTab;   // 当前展开的面板 id
@property (nonatomic, assign) BOOL selfInserting;           // 自己上屏时不计数/不触发快捷码
@property (nonatomic, strong, nullable) UILabel *panelTitle;
@property (nonatomic, strong, nullable) UILabel *panelSub;
@property (nonatomic, strong, nullable) UIView *panelContent;

/// 系统键盘层入口：系统向输入框要 inputAccessoryView 时调用。
/// 返回容器视图（原 accessory 在上、季伯工具条在下、面板展开时在工具条下）；
/// 总开关关/密码框时由调用方直接返回 original，不进这里。
- (UIView *)accessoryViewForResponder:(UIResponder *)responder original:(UIView *)original;
- (void)noteKeyboardWillShow:(CGRect)frame;
- (void)noteKeyboardWillHide;
- (void)willDisappear;
- (void)layoutBars;
- (CGFloat)panelHeight;                // 当前面板该用多高（按 tab 与键盘位置算）
- (void)detach;
- (void)reloadPrefs;
- (void)tick;                       // 轮询：计数/快捷码/徽标/草稿/皮肤
- (id<UITextDocumentProxy> _Nullable)proxy;
- (BOOL)isSecureField;
- (void)insertText:(NSString *)text; // 统一上屏入口（带 selfInserting 保护）
- (void)showToast:(NSString *)text;
- (void)toggleTab:(NSString *)tab;
- (void)closePanel;
- (void)rebuildPanelContent;   // 面板开着就地重画内容（调美化参数时用，不开关面板）
- (void)refreshChipStyles;
- (NSArray<NSDictionary *> *)validNotifications;   // 通知历史（新→旧）
- (NSInteger)unreadNotificationCount;
- (void)layoutChips;           // 按钮间距/胶囊宽度/顺序变了就地重排

// 数据（Panels.m 用）
- (NSDictionary<NSString *, NSString *> *)shortcutMap;      // code -> 原始值（含 {date} 等变量）
- (NSString *)expandShortcutValue:(NSString *)value;        // 变量替换
- (NSArray<NSDictionary *> *)validCodes;                    // 未过期的验证码/取件码
- (NSArray<NSDictionary *> *)validDrafts;                   // 未过期草稿（新→旧）
- (NSArray<NSDictionary *> *)typoSuggestions;               // 当前输入框错别字建议
- (void)applyTypoFix:(NSDictionary *)suggestion;
- (NSDictionary *)petStats;                                 // today/level/combo/speed/total

@end

// Panels.m / Skin.m 实现（放在分类里声明：主类接口里声明再在分类实现会触发
// -Wobjc-protocol-method-implementation，theos 默认 -Werror 直接编译失败）
@interface JBKeyboardManager (PanelsAndSkin)
- (void)buildPanelContent:(NSString *)tab into:(UIView *)content;
- (void)applyPanelHeader:(NSString *)tab;   // 只画标题/副标题（骨架阶段）
- (void)applySkin;
- (UIColor *)themePrimaryColor;  // 当前配色主题主色（选中胶囊等）
- (UIColor *)themeAccentColor;   // 当前配色主题点缀色（徽标/宠物头像）
@end

NS_ASSUME_NONNULL_END
