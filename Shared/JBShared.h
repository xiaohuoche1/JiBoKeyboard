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

/// 偏好读取：进程内缓存（由 Darwin 通知载荷实时刷新）为主，
/// 冷启动时依次读全局 prefs.json / CFPreferences / 容器内 plist。
NSDictionary *JBPrefs(void);
/// 写一个偏好：更新缓存 + CFPreferences + 全局文件（能写就写）+ 广播带载荷的
/// Darwin 通知，这样别的 App 里的键盘立刻拿到新值，不用等它重启。
void JBSetPrefValue(NSString *key, id _Nullable value);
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
/// 向 SpringBoard 小助手要数据（沙盒 App 读不到小助手写的任何文件/域，
/// 唯一的可靠通道就是带载荷的 Darwin 通知：请求 key → 小助手回载荷）。
/// key: prefs / notifications / codes / drafts / stats / foreground
/// handler 在主线程回调，value 可能为 nil（小助手不在/没装）。
void JBHelperRequestValue(NSString *key, void (^handler)(id _Nullable value));
/// 小助手侧开启应答（在 Helper 的 %ctor 里调一次）
void JBHelperServeStart(void);
/// 把小助手给的最新配置并进本进程缓存（之后 JBPrefs()/JBBoolPref() 立即是新值）
void JBMergePrefsCache(NSDictionary * _Nullable dict);
/// 静默并共享数据（不广播，避免回环）
void JBMergeSharedCache(NSString *key, id _Nullable value);

extern NSString *const JBSharedStore;
extern NSString *const JBSharedStoreChangedNotif;
extern NSString *const JBHelperRequestNotif;
extern NSString *const JBHelperReplyNotif;
id _Nullable JBSharedGet(NSString *key);
void JBSharedSet(NSString *key, id _Nullable obj);

/// 品牌色：蓝紫渐变主色 + 橙色点缀
UIColor *JBPrimaryColor(void);   // 蓝紫
UIColor *JBAccentColor(void);    // 橙
CAGradientLayer *JBGradientLayer(CGRect frame, BOOL dark);

NS_ASSUME_NONNULL_END
