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
/// 目录选定的那一瞬间，日志系统自己也依赖 JBPrivateDir。
/// 0.3.19 真机崩溃：JBPrivateDir 的 once 块里调 JBLogForce →
/// JBSharedPath → JBPrivateDir → dispatch_once 重入 →
/// "BUG IN CLIENT OF LIBDISPATCH: trying to lock recursively" → 设置页闪退。
/// 用这个开关把「初始化中」的日志彻底掐掉。
static BOOL gDirInitializing = NO;

NSString *JBPrivateDir(void) {
    static dispatch_once_t once;
    static NSString *sLogOnceDir = nil;
    dispatch_once(&once, ^{
        gDirInitializing = YES;
        NSMutableArray<NSString *> *cands = [NSMutableArray array];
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
        if (!gSharedDir) gSharedDir = [NSTemporaryDirectory() copy];
        gDirInitializing = NO;
        // ★ 日志绝不能在 once 块里写：写日志要 JBSharedPath → JBPrivateDir，
        //   而 once 锁还被自己持有 → libdispatch 直接判定「递归加锁」并 SIGTRAP。
        //   只把要打的目录记下来，等 once 块退出后再补一行。
        sLogOnceDir = [gSharedDir copy];
    });
    if (sLogOnceDir.length) {
        NSString *d = sLogOnceDir;
        sLogOnceDir = nil;   // 只打一次
        JBLogForce(@"目录选定 pid=%d proc=%@ dir=%@",
                   (int)getpid(), NSProcessInfo.processInfo.processName, d);
    }
    return gSharedDir;
}

// ===================================================================
// ★★★ 0.3.17 核心通道：CFPreferences 的 AnyUser/AnyHost 层
// -------------------------------------------------------------------
// 为什么之前的方案都不行（真机已验证）：
//   1. Darwin 通知不传 userInfo  → 带载荷广播全空转
//   2. 沙盒 App 写不进 /var/mobile/Library → 各 App 各自一份，互不可见
//   3. 「小助手写进别的 App 容器」在 roothide 上并不保证成功
//   4. 各 App 容器里的 com.jibo.jibokeyboard.plist 是**每进程私有域**，
//      微信那份只有 6 个 skin 键、没有 enabled/featXXX（真机铁证）
//
// 唯一同时满足「沙盒可读 + 小助手可写 + 全局唯一」的，是 cfprefsd 的
// AnyUser/AnyHost 层：它在 cfprefsd 这个系统守护进程里只有一份，
// 所有 App 读到的都是同一份，不需要任何文件权限。
// ===================================================================
NSString *const JBGlobalPrefsDomain = @"com.jibo.jibokeyboard.global";

/// 读全局层（所有 App 都能读到同一份）
NSDictionary *JBReadGlobalPrefsDomain(void) {
    // AnyUser/AnyHost 是全局唯一层。若系统拒绝（某些沙盒启用 restrict），
    // 依次退到 CurrentUser/AnyHost 与 CurrentUser/CurrentHost，尽力拿到最多数据。
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBGlobalPrefsDomain);
        NSArray *combos = @[
            @[(__bridge NSString *)kCFPreferencesAnyUser, (__bridge NSString *)kCFPreferencesAnyHost],
            @[(__bridge NSString *)kCFPreferencesCurrentUser, (__bridge NSString *)kCFPreferencesAnyHost],
            @[(__bridge NSString *)kCFPreferencesCurrentUser, (__bridge NSString *)kCFPreferencesCurrentHost],
        ];
        for (NSArray *c in combos) {
            @try {
                NSDictionary *d = CFBridgingRelease(CFPreferencesCopyMultiple(
                    NULL, (__bridge CFStringRef)JBGlobalPrefsDomain,
                    (__bridge CFStringRef)c[0], (__bridge CFStringRef)c[1]));
                if ([d isKindOfClass:[NSDictionary class]] && d.count) return d;
            } @catch (id e) {}
        }
        return nil;
    } @catch (id e) { return nil; }
}

/// 写全局层（小助手/Settings 这类有权限的进程能成功；沙盒写失败无害）
BOOL JBWriteGlobalPrefsDomain(NSDictionary *d) {
    if (![d isKindOfClass:[NSDictionary class]] || !d.count) return NO;
    NSArray *combos = @[
        @[(__bridge NSString *)kCFPreferencesAnyUser, (__bridge NSString *)kCFPreferencesAnyHost],
        @[(__bridge NSString *)kCFPreferencesCurrentUser, (__bridge NSString *)kCFPreferencesAnyHost],
    ];
    for (NSArray *c in combos) {
        @try {
            for (NSString *k in d) {
                id v = d[k];
                if (!k.length) continue;
                CFPreferencesSetValue((__bridge CFStringRef)k,
                                      (__bridge CFPropertyListRef)(v ?: [NSNull null]),
                                      (__bridge CFStringRef)JBGlobalPrefsDomain,
                                      (__bridge CFStringRef)c[0], (__bridge CFStringRef)c[1]);
            }
            if (CFPreferencesAppSynchronize((__bridge CFStringRef)JBGlobalPrefsDomain)) {
                // 写成功后立刻回读校验
                NSDictionary *check = JBReadGlobalPrefsDomain();
                if (check.count) return YES;
            }
        } @catch (id e) {}
    }
    return NO;
}

double JBGlobalPrefsVersion(void) {
    NSDictionary *g = JBReadGlobalPrefsDomain();
    id v = g[@"__v"];
    return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : -1;
}

NSString *JBSharedDir(void) { return JBPrivateDir(); }
NSString *JBSharedPath(NSString *name) {
    if (gDirInitializing) {   // 目录初始化中：不许再进 dispatch_once
        return [NSTemporaryDirectory() stringByAppendingPathComponent:name ?: @"jb.tmp"];
    }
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
        if (sInLog || gDirInitializing) return;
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

/// 从所有副本里挑 __v 最大的那份（同版本优先本进程那份）
static NSDictionary *JBLoadNewestPrefs(void) {
    // ================================================================
    // 配置选举（0.3.17 定稿）
    // ----------------------------------------------------------------
    // 候选源（全部必须带 __v 才参与）：
    //   A. 全局 CFPreferences AnyUser 层  ← 小助手写，所有 App 都能读到同一份
    //   B. 自己容器的 prefs.json
    //   C. 其它容器的 prefs.json
    // 规则：取 __v 最大者。
    //
    // 为什么不是「全局层无条件优先」：
    //   设置页刚改完值时，新版只写在自己容器里（v6），全局层还是上一次的 v5。
    //   若全局层无条件优先，用户刚改的设置会看起来没生效（最长要等 8 秒对账）。
    //   改成按版本号竞争后，v6 立刻胜出，即时生效。
    //
    // 为什么私有 CFPreferences 域不参与选举：
    //   那是每个沙盒进程自己容器里的一份。微信那份只有 6 个 skin 键、
    //   没有 enabled/featXXX（真机铁证），一旦参与选举，功能开关全部回落到
    //   def:YES —— 用户关掉的功能全都会复活。只在「完全没有有效副本」时当种子。
    // ================================================================

    NSDictionary *best = nil;
    double bestV = -DBL_MAX;

    // A. 全局层
    NSDictionary *g = JBReadGlobalPrefsDomain();
    if ([g isKindOfClass:[NSDictionary class]] && g.count && g[@"__v"]) {
        best = g;
        bestV = JBVersionOf(g);
    }

    // B/C. 文件层
    for (NSString *dir in JBSharedReadDirs()) {
        id raw = JBReadJSONFileInDir(dir, @"prefs.json");
        if (![raw isKindOfClass:[NSDictionary class]] || ![raw count]) continue;
        NSDictionary *d = raw;
        if (!d[@"__v"]) continue;          // 无版本号的老副本不参与选举
        double v = JBVersionOf(d);
        if (v > bestV) { bestV = v; best = d; }
    }
    if (best.count) return best;

    // 全空：私有域当种子（视为最早版本，小助手一推就被替换）
    if (g.count) return g;
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBPrefsDomain);
        NSDictionary *d = CFBridgingRelease(CFPreferencesCopyMultiple(
            NULL, (__bridge CFStringRef)JBPrefsDomain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
        if ([d isKindOfClass:[NSDictionary class]] && d.count) return d;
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
        NSString *path = [dir stringByAppendingPathComponent:name];
        // ★ 0.3.55：同样先比内容，一样就别写（prefs.json 走的是这条路）
        NSData *fresh = [NSPropertyListSerialization dataWithPropertyList:obj
                                                                   format:NSPropertyListXMLFormat_v1_0
                                                                  options:0 error:nil];
        NSData *old = [NSData dataWithContentsOfFile:path];
        if (fresh && old && [old isEqualToData:fresh]) return YES;
        return [obj writeToFile:path atomically:YES];
    } @catch (id e) { return NO; }
}

BOOL JBWriteJSONFileToDir(NSString *dir, NSString *name, id obj) {
    if (!dir.length || !name.length || !obj) return NO;
    @try {
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        if (!data) return NO;
        NSString *path = [dir stringByAppendingPathComponent:name];
        // ★ 0.3.55：内容没变就不落盘。
        //   全量推送会把同一份 JSON 往 55 个容器反复写，实测日志里同一秒能刷 214 行、
        //   累计 68 万次写 —— 这是整机卡顿和 SpringBoard 被看门狗打死的直接原因。
        NSData *old = [NSData dataWithContentsOfFile:path];
        if (old && [old isEqualToData:data]) return YES;
        return [data writeToFile:path atomically:YES];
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
    // ① 自己容器必写（一定成功，保证本进程重启后仍是新值）
    JBWritePlistToDir(JBPrivateDir(), @"prefs.json", d);
    // ② 全局 CFPreferences 层：只有小助手/设置页这类进程写得进，
    //    沙盒里失败也无害（后续由小助手统一推）
    JBWriteGlobalPrefsDomain(d);
    // ③ 全局目录（越狱进程可写时留一份，方便 Filza 查看）
    for (NSString *g in JBGlobalDirList()) {
        if ([g isEqualToString:JBPrivateDir()]) continue;
        if (JBDirWritable(g)) { JBWritePlistToDir(g, @"prefs.json", d); break; }
    }
}

#pragma mark - 偏好 API

NSDictionary *JBPrefs(void) {
    // ★★ 必须返回「独立的不可变副本」，绝不能返回内部 gPrefsCache 的裸指针。
    //   0.3.16 初版直接 `return gPrefsCache;` 导致设置 App 必崩：
    //   调用方拿着这个指针去 for...in，同时 Darwin 通知线程执行
    //   JBReloadPrefsCache() 把 gPrefsCache 换成新对象 —— 旧对象引用计数归零被释放，
    //   调用方枚举的就是个僵尸对象，isa 已被覆写，于是
    //   -[__NSSingleObjectEnumerator init] 抛异常 → abort()。
    //   真机 ips 铁证：JBMergePrefsCache +256 崩在 for (id k in dict)。
    [JBCacheLock() lock];
    BOOL has = (gPrefsCache != nil);
    [JBCacheLock() unlock];

    if (!has) {
        NSDictionary *loaded = JBLoadNewestPrefs();
        [JBCacheLock() lock];
        if (!gPrefsCache) {
            gPrefsCache = [loaded mutableCopy] ?: [NSMutableDictionary dictionary];
            gPrefsCacheVersion = JBVersionOf(loaded);
        }
        [JBCacheLock() unlock];
    }

    [JBCacheLock() lock];
    NSDictionary *snapshot = [gPrefsCache copy] ?: @{};
    [JBCacheLock() unlock];
    return snapshot;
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
    // ★ 0.3.25：加入 appnames（bundle id → App 显示名，由小助手在 SpringBoard
    //   里查 SBApplication 得到，中文名最权威；宿主 App 沙盒里查不准，会退回拼音/英文）。
    return @[@"codes", @"drafts", @"stats", @"notifications", @"foreground", @"notifSeen", @"appnames", @"clipboard"];
}

static id JBMergeStatsValue(id existing, id incoming);
static NSString *JBTodayKey(void);

static NSString *JBJSONNameForKey(NSString *key) {
    return [key stringByAppendingString:@".json"];
}

/// stats 单独走「所有目录合并取最大」：以前只取第一个可读目录（本进程容器那份常常是
/// 别的 App 早期推过来的旧副本），换 App 一读就把今日字数看成 0。
static id JBReadStatsMergedFromDirs(void) {
    id out = nil;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *d in JBSharedReadDirs()) {
        NSString *p = [d stringByAppendingPathComponent:@"stats.json"];
        if (![fm isReadableFileAtPath:p]) continue;
        NSData *data = [NSData dataWithContentsOfFile:p];
        if (!data.length) continue;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (![obj isKindOfClass:[NSDictionary class]]) continue;
        out = out ? JBMergeStatsValue(out, obj) : obj;
    }
    return out;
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
    // ★ 同样返回副本：共享数据也会被 reload 整体替换
    [JBCacheLock() lock];
    id cached = gSharedCache[key];
    [JBCacheLock() unlock];
    if (cached) {
        @try {
            if ([cached isKindOfClass:[NSArray class]] || [cached isKindOfClass:[NSDictionary class]])
                return [cached copy];
        } @catch (id e) {}
        return cached;
    }

    BOOL isStats = [key isEqualToString:@"stats"];
    id v = isStats ? JBReadStatsMergedFromDirs() : JBReadSharedFromDirs(key);
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBSharedStore);
        id pv = CFBridgingRelease(CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                           (__bridge CFStringRef)JBSharedStore));
        if (pv) v = isStats ? JBMergeStatsValue(v, pv) : (v ?: pv);
    } @catch (id e) {}
    if (v) {
        [JBCacheLock() lock];
        if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
        gSharedCache[key] = v;
        [JBCacheLock() unlock];
        @try {
            if ([v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]])
                return [v copy];
        } @catch (id e) {}
    }
    return v;
}

// ★ 0.3.26：打字统计「只增不减」合并。
//   原来各进程/小助手各自持有 stats 副本，任何一方把自己那份旧副本写回去
//   （切换宠物写 prefs 触发的回灌、重装插件后小助手启动补齐、别的 App 落盘），
//   都会把累计字数抹掉——用户看到的就是「重装清零、换宠物清零」。
static NSString *JBTodayKey(void) {
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
    df.dateFormat = @"yyyy-MM-dd";
    return [df stringFromDate:[NSDate date]];
}

// ★ 0.3.29：统计改成「按天记账 + 跨目录取最大」。
//   以前只有 total/today 两个数，靠各进程自己合并；换 App 时新进程读到容器里那份旧副本
//   （today 还是 0），一上来就把今日字数盖成 0，用户看到的就是「换个 App 全清零」。
//   现在 days 里按日期存每天的字数，合并时同一天取较大值、累计取较大值，
//   今日字数一律由 days[今天] 反算——谁写都不会把别人今天的数抹掉。
static id JBMergeStatsValue(id existing, id incoming) {
    if (![incoming isKindOfClass:[NSDictionary class]]) return existing ?: incoming;
    NSMutableDictionary *in = [incoming mutableCopy];
    // 设置页「重置打字统计」走显式标记，允许真正清零
    if ([in[@"__reset"] boolValue]) {
        [in removeObjectForKey:@"__reset"];
        return in;
    }
    NSMutableDictionary *out = [existing isKindOfClass:[NSDictionary class]]
                             ? [existing mutableCopy] : [NSMutableDictionary dictionary];

    NSMutableDictionary *days = [NSMutableDictionary dictionary];
    for (NSString *src in @[@"days"]) {
        id d = nil;
        if ([src isEqualToString:@"days"]) d = out[@"days"];
        if ([d isKindOfClass:[NSDictionary class]]) [days addEntriesFromDictionary:d];
        d = in[@"days"];
        if ([d isKindOfClass:[NSDictionary class]]) {
            for (NSString *k in d) {
                id old = days[k];
                NSInteger nv = [d[k] integerValue];
                days[k] = @(old ? MAX([old integerValue], nv) : nv);
            }
        }
    }
    // 老数据只有 today/date：折进 days，别丢
    for (NSDictionary *src in @[out, in]) {
        NSString *dt = src[@"date"];
        NSInteger tv = [src[@"today"] integerValue];
        if (dt.length && tv > 0) {
            id old = days[dt];
            days[dt] = @(old ? MAX([old integerValue], tv) : tv);
        }
    }

    NSInteger total = MAX([out[@"total"] integerValue], [in[@"total"] integerValue]);
    NSString *today = JBTodayKey();
    NSInteger todayCount = [days[today] integerValue];
    // 老版本只写了 today 没写 days 的当天数字，兜底取那个
    for (NSDictionary *src in @[out, in]) {
        if (![src[@"date"] isEqualToString:today]) continue;
        todayCount = MAX(todayCount, [src[@"today"] integerValue]);
    }
    if (todayCount > 0) days[today] = @(MAX([days[today] integerValue], todayCount));

    out[@"total"] = @(total);
    out[@"today"] = @(todayCount);
    out[@"date"] = today;
    out[@"days"] = days;
    return out;
}

id JBMergeStats(id _Nullable existing, id _Nullable incoming) {
    return JBMergeStatsValue(existing, incoming);
}

// 同一个键要走合并逻辑的只有 stats；其余键保持「后写覆盖」
static id JBSmartSharedValue(NSString *key, id existing, id incoming) {
    if (incoming && [key isEqualToString:@"stats"])
        return JBMergeStatsValue(existing, incoming);
    return incoming ?: existing;
}

void JBSharedSet(NSString *key, id obj) {
    if (!key.length) return;
    @try {
        if (obj && [key isEqualToString:@"stats"]) {
            [JBCacheLock() lock];
            id cur = gSharedCache[key];
            [JBCacheLock() unlock];
            // ★ 0.3.31：永远拿「跨目录合并最大值」当基准。
            //   只看内存副本时，本进程若是从自己容器里那份旧副本起步，
            //   就会把别处已经累计好的今日字数盖成小值。
            id onDisk = JBReadStatsMergedFromDirs();
            obj = JBMergeStatsValue(JBMergeStatsValue(onDisk, cur), obj);
        }
    } @catch (id e) {}
    [JBCacheLock() lock];
    if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
    if (obj) gSharedCache[key] = obj; else [gSharedCache removeObjectForKey:key];
    [JBCacheLock() unlock];

    NSString *name = JBJSONNameForKey(key);
    JBWriteJSONToDir(JBPrivateDir(), name, obj);
    BOOL isStatsWrite = (obj && [key isEqualToString:@"stats"]);
    for (NSString *g in JBGlobalDirList()) {
        if ([g isEqualToString:JBPrivateDir()]) continue;
        if (!JBDirWritable(g)) continue;
        id toWrite = obj;
        if (isStatsWrite) {   // 先和那份盘上数据合并，绝不覆盖大值
            NSData *d = [NSData dataWithContentsOfFile:[g stringByAppendingPathComponent:name]];
            id disk = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
            toWrite = JBMergeStatsValue(disk, obj);
        }
        JBWriteJSONToDir(g, name, toWrite);
        break;
    }
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBSharedStoreChangedNotif, NULL, NULL, YES);
}

void JBReloadSharedCache(void) {
    for (NSString *key in JBSharedKeys()) {
        id v = [key isEqualToString:@"stats"] ? JBReadStatsMergedFromDirs()
                                              : JBReadSharedFromDirs(key);
        if (!v) continue;
        [JBCacheLock() lock];
        if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
        // stats 用合并，避免读到别处的旧副本把累计数抹掉
        gSharedCache[key] = JBSmartSharedValue(key, gSharedCache[key], v);
        [JBCacheLock() unlock];
    }
}

BOOL JBWriteSharedSnapshotToDir(NSString *dir) {
    if (!dir.length) return NO;
    BOOL any = NO;
    for (NSString *key in JBSharedKeys()) {
        id v = JBSharedGet(key);
        if (!v) continue;
        // ★ 写进别人容器前先和那份合并：stats 只增不减
        if ([key isEqualToString:@"stats"]) {
            @try {
                NSString *p = [dir stringByAppendingPathComponent:JBJSONNameForKey(key)];
                NSData *d = [NSData dataWithContentsOfFile:p];
                id onDisk = d.length ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
                v = JBMergeStatsValue(onDisk, v);
            } @catch (id e) {}
        }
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
    // ★ 先做一次原子快照：入参可能是个即将被别的线程释放的指针。
    //   copy 之后枚举的就是我们自己的对象，绝不会变成僵尸。
    NSDictionary *src = nil;
    @try {
        id raw = dict;
        if (![raw isKindOfClass:[NSDictionary class]]) return;
        src = [raw copy];
    } @catch (id e) { return; }
    if (!src.count) return;

    [JBCacheLock() lock];
    if (!gPrefsCache) gPrefsCache = [NSMutableDictionary dictionary];
    @try {
        for (id k in src) {
            id v = src[k];
            if (k) gPrefsCache[k] = v ?: [NSNull null];
        }
        double v = JBVersionOf(src);
        if (v > gPrefsCacheVersion) gPrefsCacheVersion = v;
    } @catch (id e) {
        // 任何意外都不许把设置 App 带走
    }
    [JBCacheLock() unlock];
}

void JBMergeSharedCache(NSString *key, id value) {
    if (!key.length) return;
    [JBCacheLock() lock];
    if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
    if (value) gSharedCache[key] = JBSmartSharedValue(key, gSharedCache[key], value);
    else [gSharedCache removeObjectForKey:key];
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
        // 日志不放在 once 块里（同理：写日志会回头要目录，once 锁还握着就重入）
        // 收到「有进程请求/有进程改了」→ 由 Helper 侧注册的推送器处理（见 Helper.x）
        // 这里只负责装好接收端，真正的回灌动作在 Helper.x 里。
    });
    JBLogForce(@"小助手通道启动 dir=%@", JBPrivateDir());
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

#pragma mark - 版本与更新内容

NSString *JBVersionString(void) { return @"0.3.58"; }

NSArray<NSDictionary *> *JBChangelogAll(void) {
    static NSArray<NSDictionary *> *all = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        all = @[
          @{@"ver": @"0.3.58", @"items": @[
                @"修 0.3.57 引入的回归：很多 App 不出工具条。0.3.57 为修微信红包闪退，把「还不在窗口里」的输入框一律拒了，而这些 App 恰恰是那个时机来要 accessory —— 现在只有「已脱离窗口、又不是第一响应者」才算正在拆，工具条恢复正常",
                @"微信红包 / 转账闪退的防护保留：weak 引用只在输入框真在窗口里时才建立，析构中的实例一个都不碰",
                @"工具条只留一条：accessory 通道接通那一刻就同步收掉浮层窗口和里面残留的工具条，不再出现两层工具栏",
                @"新增键盘通道诊断日志：每次键盘弹出记一行（App / accessory 是否被要过 / 是否走浮层 / 容器是否在屏），下次哪个 App 没工具条，看这一行就能定位",
          ]},
          @{@"ver": @"0.3.57", @"items": @[
                @"修「微信发红包 / 转账闪退」：崩溃报告抓到的是 objc_storeWeak → weak_register_no_lock → _objc_fatal（SIGABRT），调用链是宿主在拆输入框时又回头问 inputAccessoryView，我们把这个「正在 dealloc 的输入框」存进了 weak 的 currentResponder。现在输入框已经脱离窗口层级就直接原样返回，两层守卫都不再做 weak 赋值",
                @"新增「工具条高度」：设置 → 按钮显示里可以拖 36~48pt（默认 42），拖动即时生效。系统给 inputAccessoryView 这条栏的高度有上限，超过 48 会被裁，所以先夹在这个区间",
                @"修浮层模式挡住宿主自己的输入栏（闲鱼那种「输入框 + 发送」一条）：以前浮层无条件贴在键盘顶边、整条压在输入栏上。现在按第一响应者的窗口坐标找输入栏上沿，工具条改贴在它上面（只认紧贴键盘 130pt 内的输入栏，网页里跑到半屏的输入框不参与）",
          ]},
          @{@"ver": @"0.3.56", @"items": @[
                @"修「胶囊叠成一坨」（通知压着白块、后面按钮全看不见、横向也滑不动）：真根因是 layoutChips 的防重入锁被永久卡死在 YES ——「没东西可排」的 return 写在 @try 里、解锁语句写在 @try 外，一旦中间返回就再也解不开，之后每次排版都在第一行 return，十几个胶囊全停在初始 x=0。现在判断提到上锁之前，detach/重读设置时把 barScroll 一起清、锁显式复位",
                @"胶囊宽度按真实字形量（sizeWithAttributes），不再按字数 ×14 一刀切：「通知」两个字和「剪贴板」三个字不会再差不多宽，最小 46pt 兜底",
                @"宠物打瞌睡的 Zzz 改用 center+bounds 推算位置，不再读 frame —— 宠物动画会给头像加 transform，带缩放时 frame 是包围盒，Zzz 会甩到别处",
                @"设置页图标改成 iOS 标准三档 29 / 58 / 87（原 1x 用的是 58px，系统按 58pt 撑满整行，比旁边系统插件大一圈）；几何按原图实测比例重采样，4 倍超采样后缩小，29px 那档不糊",
                @"新增排版自检：排完逐个比对胶囊边界，发现重叠直接写日志「⚠️ 胶囊重叠 …」，以后这类问题看日志一眼定位",
          ]},
          @{@"ver": @"0.3.55", @"items": @[
                @"这一版专治「越用越卡、偶尔反复注销」：日志显示小助手的全量推送在三天里执行了 12520 次，每次往 55 个容器各写一遍，累计约 68 万次落盘，同一秒能刷 214 行。手机就是被这份写放大拖死的",
                @"推送整条链路搬到后台串行队列，SpringBoard 主线程不再做任何一次文件读写；冷却窗口从 0.25 秒改成 5 秒，窗口内的请求合并成一次尾随执行，不再把最终值丢掉",
                @"所有 JSON/快照写入前先比内容，跟磁盘上那份一样就直接跳过，不再无意义重写（statistics 每次只差几个字的场景省掉绝大部分写）",
                @"启动期那两次重活都挪走了：启动补齐从 2 秒延到 8 秒、且不再在主线程；ctor 里枚举几百个容器的统计行改成后台 12 秒后再做。启动窗口不再有阻塞，避免被看门狗打死导致反复注销",
                @"推送日志降噪：默认不再每次 force 写一行，只在开调试日志时记录（这份日志本身也在拖慢 SpringBoard）",
          ]},
          @{@"ver": @"0.3.54", @"items": @[
                @"修「宠物字数被快捷胶囊压住、只露一小片」：排布时拿「字数标签有没有字」判断要不要给宠物字区留位，可搭工具条时是先排胶囊、下一轮才填字，第一次排字是空的 → 没留位，等字填上来正好被胶囊盖住。现在只看宠物区在不在，跟有没有字无关",
                @"字数标签文字长度变化（从空到有、或连击文案切换）时补排一次，宠物字区和胶囊的位置永远同步",
          ]},
          @{@"ver": @"0.3.53", @"items": @[
                @"修「不显示打字了」：0.3.52 给宠物字数加了个「内容没变就不重写」的判断，但判断用的是外部签名；工具条重建后新标签是空的、签名却没变，于是永久跳过不填字。现在直接跟标签当前内容比，重建后立刻补上",
                @"修工具条「叠起来」（通知胶囊压住宠物字数/徽标那种）：宠物区占位改成只看「真的画出来了什么」——头像在就留头像位、字数标签有字才留字区位，以前只看头像，头像一旦不在，胶囊就从最左边起排、直接压在宠物区和徽标上",
                @"工具条重建后把横向滚动位置复位，避免上次滑动的偏移把胶囊推到左边盖住宠物",
                @"工具条排版偏移统一（宠物区 6 / 34 / 70），搭工具条和摆胶囊用同一套数，不再出现两套坐标对不上的错位",
                @"修「通知胶囊上漂着紫色 Zzz」：Zzz 原来挂在和胶囊不同的父视图，工具条重建后两边不同步就漂位、残留。现在和胶囊同一坐标系、重建即清、位置跟着宠物头像走",
                @"日志里的版本号改成真实版本（以前写死成 0.3.17，看日志排查时容易被误导）",
          ]},
          @{@"ver": @"0.3.52", @"items": @[
                @"整机变卡的主因在小助手里，已削掉：兜底对账定时器 8 秒 → 45 秒（配置变更本来就有通知即时处理，这个只是防丢）；「把各 App 日志并回主日志」改成只在开了调试日志时才做（默认关 ＝ 一次文件都不读）；容器目录枚举加 30 秒缓存（原来每 8 秒 stat 几百个容器）；前台轮询 1 秒 → 2 秒",
                @"键盘侧也降了一档：轮询 0.35 → 0.5 秒；徽标刷新 1 → 3 秒；错别字检查在文字没变时直接跳过；打字统计落盘 2 → 8 秒（每次落盘都要把各容器的 stats.json 读一遍再合并，这是打字卡顿的大头）；草稿保存 2 → 6 秒",
                @"浮层工具条位置没变就不再重排（原来每 0.5 秒重设一遍 frame，连带 14 个胶囊全部重布局）；宠物等级/字数文字没变就不重写，省掉一次文本排版",
                @"修「个别 App 工具条叠起来」（AzTuT 这种）：换通道时系统侧容器是异步重建的，旧工具条会有一小段时间还留在窗口树上，跟新挂的那条叠在一起。现在每次挂载后扫一遍窗口树，把不是当前这条的季伯工具条直接摘掉",
          ]},
          @{@"ver": @"0.3.51", @"items": @[
                @"修「有的按钮点一下卡一下才出」：面板原来是把内容（读剪贴板、点通知图标、算快捷码）全在点击那一刻同步拼好再上屏，所以按下去有明显的顿。现在先立刻把空面板和标题摆上去，内容下一轮再填，按下去就是即时的",
                @"工具条新增「清空」胶囊：点一下把当前输入框的文字全清掉（光标前后两段一起删，系统 Undo 还能撤回），设置 → 按钮显示里可关",
                @"工具条整体往左挪了一点：宠物头像和字数区收窄（头像 32→30、字数区 76→66 且字会自动缩），胶囊起始位置从 126pt 提到 110pt 左右，能同时看到更多按钮",
                @"修「剪贴板」面板标题显示成英文 clip、副标题空白：面板标题表里漏了这一项，现已补上",
                @"宠物新增「霸天虎」：银蓝机甲头 + 头顶双角 + 红色眼罩（兴奋时睁大）+ 深色口甲，矢量画的",
                @"宠物新增「灵狐者」：银白狐首 + 尖立耳（内耳紫光）+ 额前紫色灵纹 + 一点狐火，兴奋时狐火会泛光晕",
                @"宠物新增「齐天大圣」：棕毛猴脸 + 金色紧箍 + 额前金珠 + 红披巾，矢量画的，设置 → 小宠物 → 小宠物形象里可以选",
          ]},
          @{@"ver": @"0.3.50", @"items": @[
                @"修「更新到 0.3.49 只弹出一句『这一版没有单独写更新说明』」：更新记录那张表被前两次改版插错了层级，0.3.49 和 0.3.46 的条目录进了别人名下，查版本自然查不到。现在每个版本各归各位，0.3.46 以后每一版的说明都能正常弹出",
          ]},
          @{@"ver": @"0.3.49", @"items": @[
                @"快捷输入码面板改成矮面板：三条一排的紧凑小卡片，高度跟着条数走（7 条从 300pt 降到 226pt 左右），不再把聊天内容整块盖住",
                @"点一条快捷码上屏后面板自动收起；通知历史点选复制、错别字修正也一样，修完立刻回到输入状态",
          ]},
          @{@"ver": @"0.3.48", @"items": @[
                @"删掉「工具条双排」：真机上承载工具条的那条输入栏高度是系统给的，第二排怎么调都会被裁在栏外（按实际排数反推高度、同步浮层窗口高度都试过，无效）。所以这一项直接下架，工具条固定单排、按钮多就横向滑动，行为确定",
                @"设置页里对应的「工具条双排」开关一并删掉，不再留一个点了没反应的实验开关",
          ]},
          @{@"ver": @"0.3.47", @"items": @[
                @"修「打开短信就闪退」（内核日志铁证：EXC_BAD_ACCESS 在 -[UIResponder _responderWindow]，栈里 500 多帧全是同一个函数递归——响应者链被接成了环，栈直接撞保护页）。原因是 0.3.40 起那条「把 App 的 inputAccessoryViewController 换成 nil、再把它的 view 搬到我们容器」对所有 App 无差别执行，短信的 iMessage 抽屉就是这种 VC。现在短信整进程不注入，这条捷径也只对闲鱼和网页输入框开，其它 App 原样返回自己的 VC",
                @"加闲鱼探针：键盘一弹就把真正第一响应者的类名、有没有自带 accessory 写进日志",
                @"修「工具条双排不显示」：以前工具条高度只看开关，开关缓存读到旧值时高度还是单排 42，第二排整条被裁在 bar 外面。现在高度按「实际排了几排」定（排到第二排才 74），浮层窗口高度同步跟着变；排不下才换行，排得下不再留一条空带",
                @"设置页整理 + 美化：8 个功能分组各归各位（总开关 / 工具条 / 按钮显示 / 小宠物 / 通知历史 / 数据与清理 / 更新内容 / 关于与支持），顶部换成一张概览卡（版本、宠物等级、今日与累计字数），分组标题用强调色、开关统一紫色、清空类危险按钮标红，日志路径等长说明收进分组底部小字",
          ]},
          @{@"ver": @"0.3.46", @"items": @[
                @"全局生效（兜底浮层）：有些 App 压根不问系统要 inputAccessoryView（自绘输入框、SwiftUI 的 keyboard toolbar、网页输入框），accessory 那条路一次都不会被调用，之前就是「这个 App 没工具条」。现在键盘弹出后 0.25 秒内如果系统没来要 accessory、或者要了但我们的容器没上屏，就自动挂一层只占工具条高度的独立浮层窗口贴住键盘顶边；一旦 accessory 通道通了立刻让位，绝不同时挂两条",
                @"设置 → 季伯键盘 → 工具条里新增「全局生效（App 没挂上时自动用浮层兜底）」开关，默认开，关掉就回到只有 accessory 通道的老行为",
          ]},
          @{@"ver": @"0.3.45", @"items": @[
                @"修「日志里看不到微信/豆包/闲鱼」：沙盒 App 写不进 /var/mobile/Library/JiBoKeyboard，它们的日志一直落在自己容器的 Documents/JiBoKeyboard 里，主日志只剩 Sileo、Filza 那几个非沙盒进程 —— 看着像没注入，其实只是写不进来。现在小助手每 8 秒把各容器日志并回主日志，一份文件看全",
                @"内容同 0.3.44：0.3.42 基础上只加闲鱼（仅该进程补挂自定义输入类），并带上这版日志并流",
          ]},
          @{@"ver": @"0.3.44", @"items": @[
                @"基于 0.3.42，只加闲鱼：闲鱼聊天输入框是自绘的、在子类里重写了 inputAccessoryView，基类 hook 被绕开。这一版只在 com.taobao.idlefish 进程里补挂自定义输入类，其它 App 行为与 0.3.42 完全一致",
                @"0.3.43「所有 App 全类扫描」那一版已撤回，不再下发",
          ]},
          @{@"ver": @"0.3.42", @"items": @[
                @"补 0.3.41：注入名单路径按实际存在的那份定（无根在 /var/jb/usr/lib/TweakInject，隐根在 /usr/lib/TweakInject）。以前写死隐根路径，无根机上名单压根没被更新过 —— 这就是「还有的 App 不显示工具栏」的真因",
                @"名单文件改成 0666 交给 mobile 可写，小助手才能在 SpringBoard 里就地补扫（原子写会被目录权限挡住）",
          ]},
          @{@"ver": @"0.3.41", @"items": @[
                @"修安装卡在「Setting up com.jibo.jibokeyboard …」：以前 postinst 里同步扫本机全部 App（上百个 Info.plist），dpkg 要等它跑完。现在扫描搬到 jibokb_scan.sh，用 dpkg 后台跑，安装立刻返回",
                @"扫描结果照样写回 ElleKit 名单，下次 App 启动即生效；扫到的条数不够 30 会立刻还原备份，不会写坏名单",
          ]},
          @{@"ver": @"0.3.40", @"items": @[
                @"修「有些 App 没有工具条」：这类 App 设的是 inputAccessoryViewController（SwiftUI 的键盘工具条、聊天类自定义栏），UIKit 会完全跳过 inputAccessoryView，hook 压根不触发。现在把它的 view 合并进季伯容器，App 原来那条栏保留，季伯工具条接在下面",
                @"注入名单自愈：小助手每次开机/注销补扫本机 App 并重写 ElleKit 名单，新装的 App 不用重装插件也能注入（旧版只在安装那一刻扫一次）",
                @"安装扫描范围补上 /Applications 与 /System/Applications，系统自带 App 也进名单",
          ]},
          @{@"ver": @"0.3.39", @"items": @[
                @"修数值调节页排版：内容不再钻到导航栏底下（大号数值原本压住返回键和标题），改为安全区内自上而下「名称 → 大号数值 → 滑块 → 范围提示」",
          ]},
          @{@"ver": @"0.3.38", @"items": @[
                @"修宠物动作失效：每敲一个字重排工具条时给宠物赋 frame，把正在跑的 transform 动画顶掉了，改成只改 bounds + 居中，动画不会再被清掉",
                @"动作节流从 0.45 秒放宽到 0.3 秒，连打时看得更明显",
                @"设置页「更新内容」不再整段摊开，改成「查看更新记录」点进去看全部版本的改动",
          ]},
          @{@"ver": @"0.3.37", @"items": @[
                @"修「保留天数 / 最多条数」点不进去：这类行由插件自己开页，PSLinkCell 没配 detail 会把触摸吞掉，现在在选中回调里直接拦下",
                @"天数和条数只取整，不再出现「17.5 天」这种中间值",
          ]},
          @{@"ver": @"0.3.36", @"items": @[
                @"展开面板重做视觉：底色改成完全不透明（原来 0.98 会透出底下 App 的文字，像重影），深色/浅色各一套实色",
                @"卡片改为实色白/深灰 + 淡描边，副标题统一次要字色；标题加大到 16，头部加一条发丝分隔线",
          ]},
          @{@"ver": @"0.3.35", @"items": @[
                @"小宠物动作变多：打字时随机跳一下 / 点头 / 歪头 / 眨眼 / 抖一抖 / 鼓一下，不再只有一种弹跳",
                @"宠物技能：连击到 20/50/100/200/400 会放大发光并飘「连击 ×N」，升级会飘「升级到 Lv.N」并撒亮",
                @"发呆技能：45 秒不敲字宠物会半透明打瞌睡（头顶 Zzz），一敲字立刻醒",
                @"设置 → 小宠物 新增「宠物动作」「宠物技能」两个开关，可单独关",
          ]},
          @{@"ver": @"0.3.34", @"items": @[
                @"设置页整体重排为 7 组：季伯键盘 → 工具条 → 小宠物 → 通知历史 → 数据与清理 → 更新内容 → 关于",
                @"所有数值项都带标题和当前值（如「保留天数（7 天）」），点进去是带大号数值的滑块页，拖动即时生效",
                @"删掉重复/无效项：外观与美化整组（圆角、透明度、字体、间距、宽度五个滑块在美化面板里都能调）、深色自动换深空灰开关（工具条已自动跟随输入法底色）",
          ]},
          @{@"ver": @"0.3.33", @"items": @[
                @"设置页删掉五个没标题也不生效的滑块（面板圆角/透明度/字体/间距/宽度）——这些统一在键盘「美化」面板里调，边调边看",
                @"外观与美化只剩「深色自动换深空灰」和「工具条双排」两个开关",
                @"工具条底色改成跟输入法一致：按当前输入框的键盘外观取系统键盘灰(#D1D4DA)/深灰(#2C2C2E)，不再是纯白一条",
          ]},
          @{@"ver": @"0.3.32", @"items": @[
                @"修「双排第二排看不见」：工具条容器高度按单/双排重新校准，切换后立刻重排，不再把第二排裁掉",
          ]},
          @{@"ver": @"0.3.31", @"items": @[
                @"彻底修「打字统计归零」：小助手推送时对统计逐份合并取最大（以前会挑第一份原样写回所有容器，空副本一盖就清零）",
                @"写入侧再加固：写共享数据前一律先与跨容器最大值合并，任何进程都写不回小值",
          ]},
          @{@"ver": @"0.3.30", @"items": @[
                @"「复制」改成整框内容：点一下就把输入框里所有字复制进剪贴板，不再要求先选中（复制后提示已复制多少字）",
                @"工具条支持双排：设置 → 外观与美化 → 打开「工具条双排」，胶囊一排放不下自动换到第二排",
          ]},
          @{@"ver": @"0.3.29", @"items": @[
                @"修「切个 App 今日字数就清零」：统计改成按天记账 + 跨容器取最大值，换 App、重装、换宠物都不再丢数",
                @"工具条新增「复制 / 粘贴 / 全选」三个直接动作胶囊，点一下作用于当前输入框，不弹面板（可在设置里关）",
                @"设置页重排：工具条按钮 → 小宠物 → 外观 → 通知历史 → 数据与清理 → 更新内容 → 关于，清空类按钮统一收进「数据与清理」",
          ]},
          @{@"ver": @"0.3.28", @"items": @[
                @"安装或更新后第一次进桌面会弹一次「更新内容」，列出本版改动（点「知道了」不再重复，设置页可关）",
                @"设置页新增「更新内容」板块，随时能回看本版改了什么",
          ]},
          @{@"ver": @"0.3.27", @"items": @[
                @"新增「剪贴板历史」：复制的文字自动记最近 20 条，点一下上屏、长按删单条、设置页可清空",
                @"剪贴板由小助手在后台读取，不会弹「允许粘贴」提示；只记文字，2000 字以上的长文本忽略",
          ]},
          @{@"ver": @"0.3.26", @"items": @[
                @"修今日/累计打字统计被清零：重装插件、切换宠物都不再丢数（各进程只增不减合并）",
                @"修安装卡在 95%：安装脚本按 App 个数缓存名单，不再每次全量扫 200 多个 App",
          ]},
          @{@"ver": @"0.3.25", @"items": @[
                @"通知历史里的 App 名不再显示成拼音/英文，改由小助手取系统显示名（老记录自动补名）",
                @"大字表情背景从 3 种扩到 8 种",
                @"涂鸦画板改成撑满面板高度，画起来更大",
          ]},
          @{@"ver": @"0.3.24", @"items": @[
                @"通知卡片不再显示 com.xxx 一长串，改为 App 图标 + App 名字",
          ]},
          @{@"ver": @"0.3.23", @"items": @[
                @"删掉设置页里从来没生效过的「背景图路径」",
                @"修 dylib 被安装脚本删成死链、导致所有 App 工具条消失的问题",
          ]},
        ];
    });
    return all;
}

NSArray<NSString *> *JBChangelogForVersion(NSString *ver) {
    if (![ver isKindOfClass:[NSString class]] || !ver.length) return @[];
    for (NSDictionary *e in JBChangelogAll()) {
        if ([e[@"ver"] isEqualToString:ver]) return e[@"items"] ?: @[];
    }
    return @[];
}

NSString *JBChangelogText(NSString *ver) {
    NSArray<NSString *> *items = JBChangelogForVersion(ver);
    if (!items.count) return @"（这一版没有单独写更新说明）";
    NSMutableString *s = [NSMutableString string];
    for (id it in items) {   // 兜一层：万一某版 items 里混进了非字符串，别把整页带崩
        if (![it isKindOfClass:[NSString class]]) continue;
        [s appendFormat:@"• %@\n", it];
    }
    return s;
}
