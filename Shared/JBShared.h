#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 偏好域名 / Darwin 通知名（设置页、键盘本体、SpringBoard 小助手三处必须一致）
extern NSString *const JBPrefsDomain;        // com.jibo.jibokeyboard
extern NSString *const JBPrefsChangedNotif;  // com.jibo.jibokeyboard/prefsChanged

/// 共享数据目录：优先 /var/mobile/Library/JiBoKeyboard，
/// 键盘扩展沙盒写不进去时依次退到容器 Documents、临时目录。
/// 返回的目录保证已创建（创建失败时返回临时目录）。
NSString *JBSharedDir(void);
NSString *JBSharedPath(NSString *name);

/// 调试日志：写到 JBSharedDir()/JiBoKeyboard.log
/// force=YES 时无视 debugLog 开关（只用于加载/自检等关键行）。
void JBLogForce(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
void JBLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// 偏好读取：CFPreferences 为主，plist 文件兜底（扩展沙盒下 CFPreferences 可能读不到）。
NSDictionary *JBPrefs(void);
BOOL JBBoolPref(NSString *key, BOOL def);
double JBDoublePref(NSString *key, double def);
NSString * _Nullable JBStringPref(NSString *key);
void JBPostPrefsChanged(void);

/// 共享 JSON 读写（codes.json / drafts.json / stats.json / foreground.json）
id _Nullable JBReadJSON(NSString *name);
BOOL JBWriteJSON(NSString *name, id obj);

/// 跨进程共享数据（codes / drafts / stats / foreground）：
/// 走 cfprefsd 的 com.jibo.jibokeyboard.shared 域 —— SpringBoard 小助手写、
/// 宿主 App 读、设置 App 读写，三方都能看见。
/// 为什么不用文件：沙盒 App 写不进 /var/mobile/Library，各写各的容器就互相看不见
/// （验证码面板一直空、设置页统计一直 0 都是这个原因）。文件只当兜底。
extern NSString *const JBSharedStore;
id _Nullable JBSharedGet(NSString *key);
void JBSharedSet(NSString *key, id _Nullable obj);

/// 品牌色：蓝紫渐变主色 + 橙色点缀
UIColor *JBPrimaryColor(void);   // 蓝紫
UIColor *JBAccentColor(void);    // 橙
CAGradientLayer *JBGradientLayer(CGRect frame, BOOL dark);

NS_ASSUME_NONNULL_END
