#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 偏好域名（设置页写入用；跨沙盒同步不再依赖它）
extern NSString *const JBPrefsDomain;

// ---------- 跨进程通道（0.3.16 重写） ----------
// ★ 血泪教训：CFNotificationCenterGetDarwinNotifyCenter() 的
//   userInfo / deliverImmediately **跨进程全部丢失**，对面 observer 拿到的
//   userInfo 是 NULL。0.3.15 之前整套「带载荷广播」因此全程空转：
//   真机日志里「小助手收到请求」0 次、「小助手没有应答」13 次就是铁证。
// 0.3.16 起：通知只当「响铃」用（只传名字），数据一律走文件 + 小助手回灌。
//
//   设置页改值 → 写自己容器 prefs.json → 响 prefsChanged
//   小助手听到 → 扫所有 App 容器取 __v 最大的那份 → 写回每个容器 → 响 prefsPushed
//   各 App 里的键盘听到 prefsPushed → 重读自己容器的 prefs.json → 就地重排工具条

extern NSString *const JBPrefsChangedNotif;   // 谁改了 → 喊小助手（只传名字）
extern NSString *const JBPrefsPushedNotif;    // 小助手灌完 → 通知各 App 重读
extern NSString *const JBSharedStoreChangedNotif; // 共享数据改了 → 喊小助手
extern NSString *const JBSharedPushedNotif;   // 共享数据灌完 → 通知各 App 重读
extern NSString *const JBHelperRequestNotif;  // 请小助手立刻推一次（只传名字）
extern NSString *const JBHelperReplyNotif;    // 旧版遗留，已不再使用

/// 全局共享目录候选（/var/mobile/Library/JiBoKeyboard 等）。
/// 沙盒 App 里这些路径读写都会失败，只对 SpringBoard / Filza 这类进程有效。
NSArray<NSString *> *JBGlobalDirList(void);

/// 本进程一定能写的目录（自己的 Documents/JiBoKeyboard，失败退 Library、再退 tmp）。
/// 设置页、宿主 App 的键盘、小助手写自己的副本都用它。
NSString *JBPrivateDir(void);

/// 兼容旧接口：优先返回可写的全局目录，写不进就返回 JBPrivateDir()。
NSString *JBSharedDir(void);
NSString *JBSharedPath(NSString *name);

/// 在若干候选文件里挑修改时间最新的那个（不存在/无权限的自动跳过）
NSString *_Nullable JBNewestFilePath(NSArray<NSString *> *paths);

/// 调试日志：写到 JBSharedDir()/JiBoKeyboard.log
void JBLogForce(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
void JBLog(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);

/// 偏好读取：进程内缓存为主，冷启动读自己容器 / 全局 prefs.json（取 __v 最大的）
NSDictionary *JBPrefs(void);
/// 写一个偏好：更新缓存（__v +1）+ 落自己容器 + 广播「只传名字」的通知
void JBSetPrefValue(NSString *key, id _Nullable value);
BOOL JBBoolPref(NSString *key, BOOL def);
double JBDoublePref(NSString *key, double def);
NSString * _Nullable JBStringPref(NSString *key);
/// 只喊小助手来推一次，不带任何数据
void JBPostPrefsChanged(void);
/// 清掉进程内缓存，下次 JBPrefs()/JBSharedGet() 重新从盘上读
void JBReloadPrefsCache(void);
void JBReloadSharedCache(void);

/// 共享 JSON 读写（codes.json / drafts.json / stats.json / notifications.json / foreground.json）
id _Nullable JBReadJSON(NSString *name);
BOOL JBWriteJSON(NSString *name, id obj);

/// 跨进程共享数据（codes / drafts / stats / notifications / foreground）
id _Nullable JBSharedGet(NSString *key);
void JBSharedSet(NSString *key, id _Nullable obj);
void JBMergePrefsCache(NSDictionary * _Nullable dict);
void JBMergeSharedCache(NSString *key, id _Nullable value);

/// ★ 小助手专用的「回灌」接口（只有 SpringBoard 这类进程能写进别人的容器）
/// 把一份完整偏好写成 dir/prefs.json（不改 __v，保证版本可比）
BOOL JBWritePrefsSnapshot(NSDictionary * _Nullable prefs, NSString *dir);
/// 把任意 JSON 对象写到 dir/name（小助手回灌共享数据用）
BOOL JBWriteJSONFileToDir(NSString *dir, NSString *name, id obj);
/// 从 dir 里直接读一个 JSON（绕过进程缓存，拿盘上真值）
id _Nullable JBReadJSONFileInDir(NSString *dir, NSString *name);
/// 把本进程所有共享数据导出成 dir 下的若干 JSON
BOOL JBWriteSharedSnapshotToDir(NSString *dir);
/// 把 dir 里的共享 JSON 读成字典（key → value），给回灌用
NSDictionary<NSString *, id> *JBReadSharedSnapshotFromDir(NSString *dir);
/// 共享数据的全部键
NSArray<NSString *> *JBSharedKeys(void);
/// 共享数据目录候选（本进程私有 + 全局）
NSArray<NSString *> *JBSharedReadDirs(void);

/// 向小助手要最新数据：先立刻用本地副本回调一次，小助手回灌后若值有变再回调一次
void JBHelperRequestValue(NSString *key, void (^handler)(id _Nullable value));
/// 小助手侧开启应答（在 Helper 的 %ctor 里调一次）
void JBHelperServeStart(void);

// ---------- 全局层（CFPreferences AnyUser，唯一跨进程共享通道） ----------
// ★ 由小助手（SpringBoard，无沙盒）写入，任何 App 都能读到同一份。
//   这是解决「设置改了别的 App 不生效」的核心，且不依赖任何文件权限。
extern NSString *const JBGlobalPrefsDomain;
NSDictionary * _Nullable JBReadGlobalPrefsDomain(void);
BOOL JBWriteGlobalPrefsDomain(NSDictionary * _Nullable dict);
/// 当前配置版本号（全局层优先）
double JBGlobalPrefsVersion(void);

// ---------- 版本与更新内容 ----------
/// 当前插件版本（与 control / Info.plist 同步，出包时一起改）
NSString *JBVersionString(void);
/// 打字统计合并（按天记账、累计取大，谁写都不会抹掉别人今天的数）
id _Nullable JBMergeStats(id _Nullable existing, id _Nullable incoming);
/// 某个版本的更新条目（新→旧查找，找不到返回空数组）
NSArray<NSString *> * _Nonnull JBChangelogForVersion(NSString * _Nullable ver);
/// 全部版本更新记录（新→旧），每项 @{@"ver": 版本, @"items": @[条目...]}
NSArray<NSDictionary *> * _Nonnull JBChangelogAll(void);
/// 某版本更新内容拼成多行文本（每行「• ...」）
NSString * _Nonnull JBChangelogText(NSString * _Nullable ver);

/// 品牌色：蓝紫渐变主色 + 橙色点缀
UIColor *JBPrimaryColor(void);   // 蓝紫
UIColor *JBAccentColor(void);    // 橙
CAGradientLayer *JBGradientLayer(CGRect frame, BOOL dark);

NS_ASSUME_NONNULL_END
