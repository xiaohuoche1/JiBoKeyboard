#import "JBShared.h"
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>
#import <sys/stat.h>
#import <float.h>

// ===================================================================
// 0.3.16 跨进程通道重写
// -------------------------------------------------------------------
// 0.3.15 的致命错误：把配置塞进 Darwin 通知的 userInfo 里传。
//   CFNotificationCenter 的 Darwin 后端只转发「通知名」，userInfo 一律丢。
//   真机证据：全局日志「小助手收到请求」0 次 / 「小助手没有应答」13 次。
// 结果：设置页改了没任何进程收到，每个 App 里的键盘都抱着自己的旧副本，
//       微信 / 豆包长期显示旧工具条。
//
// 新方案（全部不用 userInfo）：
//   1. 每个进程都能写自己的 Documents/JiBoKeyboard/prefs.json（沙盒铁律）
//   2. 每份配置带 __v 版本号，谁改谁 +1
//   3. 通知只当敲门砖（只发名字）
//   4. SpringBoard 小助手听到敲门 → 扫全部 App 容器 → 取 __v 最大那份
//      → 写回每个容器（回灌）→ 再敲一次「已推送」
//   5. 各 App 里的键盘听到「已推送」→ 重读自己容器的 prefs.json → 就地重排
// ===================================================================

NSString *const JBPrefsDomain = @"com.jibo.jibokeyboard";
NSString *const JBSharedStore = @"com.jibo.jibokeyboard.shared";
NSString *const JBPrefsChangedNotif = @"com.jibo.jibokeyboard/prefsChanged";
NSString *const JBPrefsPushedNotif  = @"com.jibo.jibokeyboard/prefsPushed";
NSString *const JBSharedStoreChangedNotif = @"com.jibo.jibokeyboard/sharedChanged";
NSString *const JBSharedPushedNotif = @"com.jibo.jibokeyboard/sharedPushed";
NSString *const JBHelperRequestNotif = @"com.jibo.jibokeyboard/helperReq";
NSString *const JBHelperReplyNotif   = @"com.jibo.jibokeyboard/helperRep";

static NSString *const JBVersionKey = @"__v";

#pragma mark - 缓存与锁

static NSMutableDictionary *gPrefsCache = nil;
static NSMutableDictionary *gSharedCache = nil;
static NSLock *gCacheLock = nil;
static double gPrefsCacheVersion = -1;
static NSString *gSharedDir = nil;
static NSLock *gLogLock = nil;

static NSLock *JBCacheLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gCacheLock = [[NSLock alloc] init]; });
    return gCacheLock;
}

static BOOL JBWriteJSONToDir(NSString *dir, NSString *name, id obj);
static BOOL JBWritePlistToDir(NSString *dir, NSString *name, id obj);
id JBReadJSONFileInDir(NSString *dir, NSString *name);

static void JBEnsureLocks(void) {
    JBCacheLock();
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gLogLock = [[NSLock alloc] init]; });
}

static double JBVersionOf(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]]) return -1;
    id v = d[JBVersionKey];
    if ([v respondsToSelector:@selector(doubleValue)]) return [v doubleValue];
    return 0;
}

#pragma mark - 目录

NSArray<NSString *> *JBGlobalDirList(void) {
    return @[@"/var/mobile/Library/JiBoKeyboard",
             @"/var/jb/var/mobile/Library/JiBoKeyboard",
             @"/var/mobile/Library/Caches/JiBoKeyboard"];
}

static BOOL JBDirWritable(NSString *dir) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:&err];
    if (err) return NO;
    NSString *probe = [dir stringByAppendingPathComponent:@".jbprobe"];
    BOOL ok = [@"1" writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:&err];
    if (ok) [fm removeItemAtPath:probe error:nil];
    return ok;
}

/// 本进程私有且一定能写的目录。沙盒 App 拿到的是 <容器>/Documents/JiBoKeyboard，
/// SpringBoard 拿到的是 /var/mobile/Library/JiBoKeyboard（它也写得进）。
NSString *JBPrivateDir(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *cands = [NSMutableArray array];
        // 全局目录排第一：能写的进程（SpringBoard / Filza / 设置页越狱环境）就共用一份
        [cands addObjectsFromArray:JBGlobalDirList()];
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (docs.length) [cands addObject:[docs stringByAppendingPathComponent:@"JiBoKeyboard"]];
        NSString *lib = NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES).firstObject;
        if (lib.length) [cands addObject:[lib stringByAppendingPathComponent:@"JiBoKeyboard"]];
        NSString *tmp = NSTemporaryDirectory();
        if (tmp.length) [cands addObject:[tmp stringByAppendingPathComponent:@"JiBoKeyboard"]];

        for (NSString *dir in cands) {
            if (!dir.length) continue;
            if (JBDirWritable(dir)) { gSharedDir = [dir copy]; break; }
        }
        if (!gSharedDir) gSharedDir = NSTemporaryDirectory();
    });
    return gSharedDir;
}

NSString *JBSharedDir(void) { return JBPrivateDir(); }
NSString *JBSharedPath(NSString *name) {
    return [JBPrivateDir() stringByAppendingPathComponent:name];
}

/// 所有可能藏着配置副本的目录：本进程目录放最前（最新优先），再排全局和其它容器。
NSArray<NSString *> *JBSharedReadDirs(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSString *mine = JBPrivateDir();
    if (mine.length) [out addObject:mine];
    for (NSString *d in JBGlobalDirList()) if (![out containsObject:d]) [out addObject:d];
    return out;
}

NSString *JBNewestFilePath(NSArray<NSString *> *paths) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *best = nil;
    NSDate *bestDate = nil;
    for (NSString *p in paths) {
        if (!p.length) continue;
        NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
        if (!attr) continue;
        NSDate *d = attr[NSFileModificationDate];
        if (!best || (d && (!bestDate || [d compare:bestDate] == NSOrderedDescending))) {
            best = p; bestDate = d;
        }
    }
    return best;
}

#pragma mark - 日志

static void JBLogInternal(BOOL force, NSString *msg) {
    @try {
        // ★ 读 debugLog 开关会走 JBPrefs() → 目录初始化 → 可能再次走到日志，
        //   所以在「首行日志之前的极早期」直接跳过开关判断，避免递归。
        static BOOL sInLog = NO;
        if (sInLog) return;
        if (!force) {
            sInLog = YES;
            BOOL dbg = JBBoolPref(@"debugLog", NO);
            sInLog = NO;
            if (!dbg) return;
        }
        JBEnsureLocks();
        [gLogLock lock];
        NSString *path = JBSharedPath(@"JiBoKeyboard.log");
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"MM-dd HH:mm:ss";
        NSString *line = [NSString stringWithFormat:@"[%@ %@] %@\n",
                          [df stringFromDate:[NSDate date]],
                          NSProcessInfo.processInfo.processName, msg];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!fh) {
            [line writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
        } else {
            [fh seekToEndOfFile];
            [fh writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [fh closeFile];
        }
        [gLogLock unlock];
    } @catch (id e) {}
}

void JBLogForce(NSString *format, ...) {
    va_list ap; va_start(ap, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    JBLogInternal(YES, msg);
}

void JBLog(NSString *format, ...) {
    va_list ap; va_start(ap, format);
    NSString *msg = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    JBLogInternal(NO, msg);
}

#pragma mark - 配置文件读写（多副本取 __v 最大）

static NSArray<NSString *> *JBPrefsFileCandidates(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *d in JBSharedReadDirs())
        [out addObject:[d stringByAppendingPathComponent:@"prefs.json"]];
    return out;
}

/// 从所有副本里挑 __v 最大的那份（同版本优先本进程那份）
static NSDictionary *JBLoadNewestPrefs(void) {
    NSDictionary *best = nil;
    double bestV = -DBL_MAX;
    for (NSString *p in JBPrefsFileCandidates()) {
        NSString *dir = [p stringByDeletingLastPathComponent];
        id raw = JBReadJSONFileInDir(dir, @"prefs.json");
        if (![raw isKindOfClass:[NSDictionary class]] || ![raw count]) continue;
        NSDictionary *d = raw;
        double v = JBVersionOf(d);
        if (v > bestV) { bestV = v; best = d; }
    }
    if (best.count) return best;

    // 没有文件才退 CFPreferences（老装机升级上来的情况）
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBPrefsDomain);
        NSDictionary *d = CFBridgingRelease(CFPreferencesCopyMultiple(
            NULL, (__bridge CFStringRef)JBPrefsDomain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
        if (d.count) return d;
    } @catch (id e) {}
    return @{};
}

static BOOL JBWriteJSONToDir(NSString *dir, NSString *name, id obj) {
    if (!dir.length || !name.length || !obj) return NO;
    @try {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        if (!data) return NO;
        return [data writeToFile:path atomically:YES];
    } @catch (id e) { return NO; }
}

/// 写 plist（prefs.json 沿用 XML plist，兼容 0.3.15 之前的存量文件）
static BOOL JBWritePlistToDir(NSString *dir, NSString *name, id obj) {
    if (!dir.length || !name.length || !obj) return NO;
    @try {
        return [obj writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES];
    } @catch (id e) { return NO; }
}

BOOL JBWriteJSONFileToDir(NSString *dir, NSString *name, id obj) {
    if (!dir.length || !name.length || !obj) return NO;
    @try {
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        if (!data) return NO;
        return [data writeToFile:[dir stringByAppendingPathComponent:name] atomically:YES];
    } @catch (id e) { return NO; }
}

/// 读一个文件，先按 plist 解析（存量 prefs.json 就是 XML plist），
/// 失败再按 JSON 解析（codes.json 等）。两种格式都能吃。
id JBReadJSONFileInDir(NSString *dir, NSString *name) {
    if (!dir.length || !name.length) return nil;
    @try {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (!data.length) return nil;
        // 1) plist（XML / binary）
        id obj = [NSPropertyListSerialization propertyListWithData:data
                                                          options:NSPropertyListImmutable
                                                           format:NULL
                                                            error:nil];
        if (obj && [obj isKindOfClass:[NSDictionary class]]) return obj;
        if (obj && [obj isKindOfClass:[NSArray class]]) return obj;
        // 2) JSON
        obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        return obj;
    } @catch (id e) { return nil; }
}

/// 把整份配置写到指定目录（不改 __v，回灌专用）
BOOL JBWritePrefsSnapshot(NSDictionary *prefs, NSString *dir) {
    if (![prefs isKindOfClass:[NSDictionary class]] || !prefs.count) return NO;
    return JBWritePlistToDir(dir, @"prefs.json", prefs);
}

static void JBPersistPrefsEverywhere(NSDictionary *d) {
    if (!d.count) return;
    // 自己目录必写；全局目录能写就顺手写一份，让 Filza/设置页也能看见
    // ★ 用 XML plist 写（不是 JSON）：0.3.15 之前存的 prefs.json 就是 plist，
    //   统一格式后 dictionaryWithContentsOfFile 才能一直读到。
    JBWritePlistToDir(JBPrivateDir(), @"prefs.json", d);
    for (NSString *g in JBGlobalDirList()) {
        if ([g isEqualToString:JBPrivateDir()]) continue;
        if (JBDirWritable(g)) { JBWritePlistToDir(g, @"prefs.json", d); break; }
    }
}

#pragma mark - 偏好 API

NSDictionary *JBPrefs(void) {
    [JBCacheLock() lock];
    NSDictionary *cached = gPrefsCache ? [gPrefsCache copy] : nil;
    [JBCacheLock() unlock];
    // ★ 0.3.18：必须返回副本。0.3.16/17 这里直接把 gPrefsCache 本体交出去，
    //   调用方 JBMergePrefsCache(JBPrefs()) 就会「枚举的同时往同一个字典里写」，
    //   真机表现是设置页/键盘 SIGABRT（崩溃栈停在 JBMergePrefsCache）。
    if (cached) return cached;

    NSDictionary *loaded = JBLoadNewestPrefs();
    [JBCacheLock() lock];
    if (!gPrefsCache) {
        gPrefsCache = [loaded mutableCopy] ?: [NSMutableDictionary dictionary];
        gPrefsCacheVersion = JBVersionOf(loaded);
    }
    NSDictionary *out = [gPrefsCache copy];
    [JBCacheLock() unlock];
    return out;
}

void JBReloadPrefsCache(void) {
    NSDictionary *fresh = JBLoadNewestPrefs();
    if (!fresh.count) return;
    [JBCacheLock() lock];
    double v = JBVersionOf(fresh);
    BOOL newer = (v > gPrefsCacheVersion) || (v == gPrefsCacheVersion && gPrefsCacheVersion < 0);
    if (newer) {
        gPrefsCache = [fresh mutableCopy];
        gPrefsCacheVersion = v;
    }
    [JBCacheLock() unlock];
}

void JBSetPrefValue(NSString *key, id value) {
    if (!key.length) return;
    // ★ 必须先确保缓存已从盘上装好。
    //   否则「进程刚起就改一个开关」会在空字典上写，把用户其它十几项设置全抹掉 ——
    //   0.3.15 里设置页偶发「改一项其它项全回默认」就是这个。
    JBPrefs();
    [JBCacheLock() lock];
    if (!gPrefsCache) gPrefsCache = [NSMutableDictionary dictionary];
    if (value) gPrefsCache[key] = value; else [gPrefsCache removeObjectForKey:key];
    // 每次改动把版本号 +1，谁新谁旧一目了然
    double nv = MAX(gPrefsCacheVersion, 0) + 1;
    gPrefsCache[JBVersionKey] = @(nv);
    gPrefsCacheVersion = nv;
    NSDictionary *snapshot = [gPrefsCache copy];
    [JBCacheLock() unlock];

    JBPersistPrefsEverywhere(snapshot);
    // ★ 只发名字，不带 userInfo（Darwin 通知传不了 userInfo）
    JBPostPrefsChanged();
}

BOOL JBBoolPref(NSString *key, BOOL def) {
    id v = JBPrefs()[key];
    return v ? [v boolValue] : def;
}

double JBDoublePref(NSString *key, double def) {
    id v = JBPrefs()[key];
    return v ? [v doubleValue] : def;
}

NSString *JBStringPref(NSString *key) {
    id v = JBPrefs()[key];
    return [v isKindOfClass:[NSString class]] ? v : nil;
}

void JBPostPrefsChanged(void) {
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBPrefsChangedNotif, NULL, NULL, YES);
}

#pragma mark - 共享数据

NSArray<NSString *> *JBSharedKeys(void) {
    // ★ notifSeen 也要跟：0.3.15 漏了它，导致「通知已读」标记在微信和豆包之间
    //   各自为政，一个 App 里点开通知面板后，另一个 App 还是一直亮红点。
    return @[@"codes", @"drafts", @"stats", @"notifications", @"foreground", @"notifSeen"];
}

static NSString *JBJSONNameForKey(NSString *key) {
    return [key stringByAppendingString:@".json"];
}

static id JBReadSharedFromDirs(NSString *key) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *name = JBJSONNameForKey(key);
    // 本进程目录优先（自己的最新），其次全局
    for (NSString *d in JBSharedReadDirs()) {
        NSString *p = [d stringByAppendingPathComponent:name];
        if (![fm isReadableFileAtPath:p]) continue;
        NSData *data = [NSData dataWithContentsOfFile:p];
        if (!data.length) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (obj) return obj;
    }
    return nil;
}

id JBSharedGet(NSString *key) {
    if (!key.length) return nil;
    [JBCacheLock() lock];
    id cached = gSharedCache[key];
    [JBCacheLock() unlock];
    if (cached) return cached;

    id v = JBReadSharedFromDirs(key);
    if (!v) {
        @try {
            CFPreferencesAppSynchronize((__bridge CFStringRef)JBSharedStore);
            v = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                          (__bridge CFStringRef)JBSharedStore));
        } @catch (id e) {}
    }
    if (v) {
        [JBCacheLock() lock];
        if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
        gSharedCache[key] = v;
        [JBCacheLock() unlock];
    }
    return v;
}

void JBSharedSet(NSString *key, id obj) {
    if (!key.length) return;
    [JBCacheLock() lock];
    if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
    if (obj) gSharedCache[key] = obj; else [gSharedCache removeObjectForKey:key];
    [JBCacheLock() unlock];

    NSString *name = JBJSONNameForKey(key);
    JBWriteJSONToDir(JBPrivateDir(), name, obj);
    for (NSString *g in JBGlobalDirList()) {
        if ([g isEqualToString:JBPrivateDir()]) continue;
        if (JBDirWritable(g)) { JBWriteJSONToDir(g, name, obj); break; }
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBSharedStoreChangedNotif, NULL, NULL, YES);
}

void JBReloadSharedCache(void) {
    for (NSString *key in JBSharedKeys()) {
        id v = JBReadSharedFromDirs(key);
        if (!v) continue;
        [JBCacheLock() lock];
        if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
        gSharedCache[key] = v;
        [JBCacheLock() unlock];
    }
}

BOOL JBWriteSharedSnapshotToDir(NSString *dir) {
    if (!dir.length) return NO;
    BOOL any = NO;
    for (NSString *key in JBSharedKeys()) {
        id v = JBSharedGet(key);
        if (!v) continue;
        if (JBWriteJSONToDir(dir, JBJSONNameForKey(key), v)) any = YES;
    }
    return any;
}

NSDictionary<NSString *, id> *JBReadSharedSnapshotFromDir(NSString *dir) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (!dir.length) return out;
    for (NSString *key in JBSharedKeys()) {
        NSString *p = [dir stringByAppendingPathComponent:JBJSONNameForKey(key)];
        NSData *data = [NSData dataWithContentsOfFile:p];
        if (!data.length) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (obj) out[key] = obj;
    }
    return out;
}

void JBMergePrefsCache(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]] || !dict.count) return;
    @try {
        // 源先拷一份：即使调用方传进来的就是缓存本体，也不会边枚举边改
        NSDictionary *src = [dict copy];
        [JBCacheLock() lock];
        NSMutableDictionary *merged = gPrefsCache ? [gPrefsCache mutableCopy]
                                                 : [NSMutableDictionary dictionary];
        [JBCacheLock() unlock];
        if (merged == src) return;   // 同一对象，没什么可并的
        for (id k in src) {
            id v = src[k];
            if (!k || !v || ![k isKindOfClass:[NSString class]]) continue;
            merged[k] = v;
        }
        double v = JBVersionOf(src);
        [JBCacheLock() lock];
        gPrefsCache = merged;
        if (v > gPrefsCacheVersion) gPrefsCacheVersion = v;
        [JBCacheLock() unlock];
    } @catch (id e) {
        JBLogForce(@"合并设置异常（已忽略）: %@", e);
    }
}

void JBMergeSharedCache(NSString *key, id value) {
    if (!key.length) return;
    [JBCacheLock() lock];
    if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
    if (value) gSharedCache[key] = value; else [gSharedCache removeObjectForKey:key];
    [JBCacheLock() unlock];
}

id JBReadJSON(NSString *name) {
    @try {
        for (NSString *d in JBSharedReadDirs()) {
            NSData *data = [NSData dataWithContentsOfFile:[d stringByAppendingPathComponent:name]];
            if (!data.length) continue;
            id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (obj) return obj;
        }
    } @catch (id e) {}
    return nil;
}

BOOL JBWriteJSON(NSString *name, id obj) {
    if (!name.length || !obj) return NO;
    BOOL ok = JBWriteJSONToDir(JBPrivateDir(), name, obj);
    for (NSString *g in JBGlobalDirList()) {
        if ([g isEqualToString:JBPrivateDir()]) continue;
        if (JBDirWritable(g)) { JBWriteJSONToDir(g, name, obj); break; }
    }
    return ok;
}

#pragma mark - 小助手请求（响铃式，两段回调）

/// 待回调队列：value = @[ @[handler, 请求时刻的本地快照] ]
/// ★ 为什么要带快照：面板拿数据后立刻 rebuildPanelContent，rebuild 里又发一次
///   JBHelperRequestValue。若「推完必回调」，就变成 重建→请求→回调→重建 的死循环。
///   带上快照后只在「值真的变了」才回调，循环自然终止。
static NSMutableDictionary<NSString *, NSMutableArray *> *gPending = nil;
/// 每个 key 最近一次已经交付给调用方的值。
/// ★ 为什么要它：Panels.m 里 buildPanelContent(codes) 会发请求，回调里
///   rebuildPanelContent，rebuild 又走一遍 buildPanelContent → 再发请求 → 死循环。
///   有这张表后，「值没变就不再立即回调」，递归自然收敛。
static NSMutableDictionary<NSString *, id> *gLastDelivered = nil;

static void JBPushNoticeCallback(CFNotificationCenterRef center, void *observer,
                                 CFStringRef name, const void *object,
                                 CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)object; (void)userInfo;
    // 不读 userInfo（Darwin 后端根本不传），直接重读盘上最新副本
    JBReloadPrefsCache();
    JBReloadSharedCache();

    // ★ 关键：第二次回调必须带真实数据，不能传 nil。
    //   0.3.16 初版这里传了 nil，调用方 `if (!value) return;` 直接退出，
    //   「小助手推完再刷一次」这条路径整条失效 —— 正是设置改了工具条不变的元凶之一。
    NSDictionary<NSString *, NSArray *> *pending = nil;
    [JBCacheLock() lock];
    if (gPending.count) {
        pending = [gPending copy];
        [gPending removeAllObjects];
    }
    [JBCacheLock() unlock];
    if (!pending.count) return;

    for (NSString *key in pending) {
        id value = [key isEqualToString:@"prefs"] ? JBPrefs() : JBSharedGet(key);
        if (!value) continue;
        for (NSArray *entry in pending[key]) {
            void (^h)(id) = entry.firstObject;
            id base = entry.count > 1 ? entry[1] : nil;
            if (base == [NSNull null]) base = nil;
            if (!h) continue;
            // 值没变就不再打扰调用方（防重建死循环）
            if (base && [base isEqual:value]) continue;
            [JBCacheLock() lock];
            if (!gLastDelivered) gLastDelivered = [NSMutableDictionary dictionary];
            gLastDelivered[key] = value;
            [JBCacheLock() unlock];
            dispatch_async(dispatch_get_main_queue(), ^{ h(value); });
        }
    }
}

void JBHelperRequestValue(NSString *key, void (^handler)(id)) {
    if (!key.length || !handler) return;

    // 1) 立刻用本进程能读到的最新副本回调一次（小助手不在界面也不卡）
    id local = [key isEqualToString:@"prefs"] ? JBPrefs() : JBSharedGet(key);

    // ★ 只有「和上次交付过的值不同」才立即回调。
    //   面板重建→再请求→再回调→再重建 的无限递归就靠这一句断掉。
    BOOL changed = YES;
    [JBCacheLock() lock];
    if (!gLastDelivered) gLastDelivered = [NSMutableDictionary dictionary];
    id prev = gLastDelivered[key];
    if (local && prev && [prev isEqual:local]) changed = NO;
    if (local) gLastDelivered[key] = local;
    [JBCacheLock() unlock];

    if (changed && local) {
        dispatch_async(dispatch_get_main_queue(), ^{ handler(local); });
    }

    // 2) 挂一个待回调，小助手回灌后再补一次
    [JBCacheLock() lock];
    if (!gPending) gPending = [NSMutableDictionary dictionary];
    NSMutableArray *list = gPending[key];
    if (!list) { list = [NSMutableArray array]; gPending[key] = list; }
    // 快照：可能是 nil（首次为空），那第一次推送就该回调
    NSArray *entry = @[[handler copy], local ?: [NSNull null]];
    [list addObject:entry];
    [JBCacheLock() unlock];

    // 3) 敲小助手（只发名字）
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBHelperRequestNotif, NULL, NULL, YES);

    // 4) 1.5 秒后清掉，避免闭包堆积
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [JBCacheLock() lock];
        [gPending removeObjectForKey:key];
        [JBCacheLock() unlock];
    });
}

void JBHelperServeStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        JBLogForce(@"小助手通道启动 dir=%@", JBPrivateDir());
        // 收到「有进程请求/有进程改了」→ 由 Helper 侧注册的推送器处理（见 Helper.x）
        // 这里只负责装好接收端，真正的回灌动作在 Helper.x 里。
    });
}

#pragma mark - 构造

__attribute__((constructor)) static void JBSharedBootstrap(void) {
    JBEnsureLocks();
    // 任何进程收到「小助手已推送」都重读盘上最新副本
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        JBPushNoticeCallback, (__bridge CFStringRef)JBPrefsPushedNotif, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        JBPushNoticeCallback, (__bridge CFStringRef)JBSharedPushedNotif, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
}

#pragma mark - 颜色

UIColor *JBPrimaryColor(void) {
    return [UIColor colorWithRed:0.43 green:0.36 blue:1.00 alpha:1.0]; // #6D5CFF
}

UIColor *JBAccentColor(void) {
    return [UIColor colorWithRed:1.00 green:0.54 blue:0.24 alpha:1.0]; // #FF8A3D
}

CAGradientLayer *JBGradientLayer(CGRect frame, BOOL dark) {
    CAGradientLayer *g = [CAGradientLayer layer];
    g.frame = frame;
    g.startPoint = CGPointMake(0, 0);
    g.endPoint = CGPointMake(1, 1);
    if (dark) {
        g.colors = @[(id)[UIColor colorWithRed:0.13 green:0.13 blue:0.17 alpha:1].CGColor,
                     (id)[UIColor colorWithRed:0.20 green:0.17 blue:0.30 alpha:1].CGColor];
    } else {
        g.colors = @[(id)[UIColor colorWithRed:0.43 green:0.36 blue:1.00 alpha:1].CGColor,
                     (id)[UIColor colorWithRed:0.61 green:0.36 blue:1.00 alpha:1].CGColor,
                     (id)[UIColor colorWithRed:1.00 green:0.54 blue:0.24 alpha:1].CGColor];
    }
    return g;
}
