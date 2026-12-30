#import "JBShared.h"
#import <QuartzCore/QuartzCore.h>

NSString *const JBPrefsDomain = @"com.jibo.jibokeyboard";
NSString *const JBSharedStore = @"com.jibo.jibokeyboard.shared";
NSString *const JBSharedStoreChangedNotif = @"com.jibo.jibokeyboard/sharedChanged";
NSString *const JBHelperRequestNotif = @"com.jibo.jibokeyboard/helperReq";
NSString *const JBHelperReplyNotif   = @"com.jibo.jibokeyboard/helperRep";
NSString *const JBPrefsChangedNotif = @"com.jibo.jibokeyboard/prefsChanged";

static NSMutableDictionary *gPrefsCache = nil;
static NSMutableDictionary *gSharedCache = nil;
static NSLock *gCacheLock = nil;

static NSLock *JBCacheLock(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gCacheLock = [[NSLock alloc] init]; });
    return gCacheLock;
}

static NSString *gSharedDir = nil;
static NSLock *gLogLock = nil;

id JBSharedGet(NSString *key) {
    [JBCacheLock() lock];
    id cached = gSharedCache[key];
    [JBCacheLock() unlock];
    if (cached) return cached;
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBSharedStore);
        CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)JBSharedStore);
        return CFBridgingRelease(v);
    } @catch (id e) { return nil; }
}

void JBSharedSet(NSString *key, id obj) {
    if (!key.length) return;
    [JBCacheLock() lock];
    if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
    if (obj) gSharedCache[key] = obj; else [gSharedCache removeObjectForKey:key];
    NSDictionary *snapshot = [gSharedCache copy];
    [JBCacheLock() unlock];
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)obj,
                                 (__bridge CFStringRef)JBSharedStore);
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBSharedStore);
    } @catch (id e) {}
    // 载荷广播：验证码/统计这类数据也不再受各 App 容器隔离影响
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBSharedStoreChangedNotif, NULL,
        (__bridge CFDictionaryRef)snapshot, YES);
}

static NSMutableDictionary<NSString *, void (^)(id)> *gPendingReqs = nil;

void JBMergePrefsCache(NSDictionary *dict) {
    if (![dict isKindOfClass:[NSDictionary class]] || !dict.count) return;
    [JBCacheLock() lock];
    if (!gPrefsCache) gPrefsCache = [NSMutableDictionary dictionary];
    for (id k in dict) gPrefsCache[k] = dict[k];
    [JBCacheLock() unlock];
}

void JBMergeSharedCache(NSString *key, id value) {
    if (!key.length) return;
    [JBCacheLock() lock];
    if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
    if (value) gSharedCache[key] = value; else [gSharedCache removeObjectForKey:key];
    [JBCacheLock() unlock];
}

static void JBHelperReplyCallback(CFNotificationCenterRef center, void *observer,
                                  CFStringRef name, const void *object,
                                  CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object;
    if (!userInfo) return;
    NSDictionary *d = (__bridge NSDictionary *)userInfo;
    if (![d isKindOfClass:[NSDictionary class]]) return;
    NSString *token = d[@"token"];
    if (![token isKindOfClass:[NSString class]]) return;
    [JBCacheLock() lock];
    void (^handler)(id) = gPendingReqs[token];
    if (handler) [gPendingReqs removeObjectForKey:token];
    [JBCacheLock() unlock];
    if (!handler) return;
    id value = d[@"value"];
    dispatch_async(dispatch_get_main_queue(), ^{ handler(value); });
}

void JBHelperRequestValue(NSString *key, void (^handler)(id)) {
    if (!key.length || !handler) return;
    [JBCacheLock() lock];
    if (!gPendingReqs) gPendingReqs = [NSMutableDictionary dictionary];
    [JBCacheLock() unlock];
    NSString *token = [NSString stringWithFormat:@"%d-%.0f-%.0f", getpid(),
                       [NSDate date].timeIntervalSince1970 * 1000,
                       (double)(arc4random() % 100000)];
    [JBCacheLock() lock];
    gPendingReqs[token] = [handler copy];
    if (!gPendingReqs) gPendingReqs = [NSMutableDictionary dictionary];
    [JBCacheLock() unlock];

    // 注册应答监听（幂等：重复注册也只是多一个 observer）
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            JBHelperReplyCallback, (__bridge CFStringRef)JBHelperReplyNotif, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    });

    NSDictionary *req = @{@"token": token, @"key": key,
                          @"from": NSProcessInfo.processInfo.processName ?: @"?"};
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBHelperRequestNotif, NULL,
        (__bridge CFDictionaryRef)req, YES);

    // 小助手不在就超时收尾，别让调用方永远等
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [JBCacheLock() lock];
        void (^h)(id) = gPendingReqs[token];
        if (h) [gPendingReqs removeObjectForKey:token];
        [JBCacheLock() unlock];
        if (h) h(nil);
    });
}

/// 小助手侧的应答：拿到请求就把对应数据回过去（载荷里不能有非 plist 对象）
static void JBHelperRequestCallback(CFNotificationCenterRef center, void *observer,
                                    CFStringRef name, const void *object,
                                    CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object;
    if (!userInfo) return;
    NSDictionary *req = (__bridge NSDictionary *)userInfo;
    NSString *token = req[@"token"];
    NSString *key = req[@"key"];
    if (![token isKindOfClass:[NSString class]] || ![key isKindOfClass:[NSString class]]) return;
    NSString *from = req[@"from"];
    id value = nil;
    if ([key isEqualToString:@"prefs"]) value = JBPrefs();
    else value = JBSharedGet(key);
    JBLogForce(@"小助手收到请求 key=%@ 来自 %@ → %@", key, from ?: @"?",
               value ? ([value isKindOfClass:[NSDictionary class]] ?
                        [NSString stringWithFormat:@"%lu 项", (unsigned long)[(NSDictionary *)value count]] :
                        [NSString stringWithFormat:@"%lu 条", (unsigned long)[(NSArray *)value count]]) : @"无数据");
    if (!value) return;
    NSDictionary *rep = @{@"token": token, @"key": key, @"value": value};
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBHelperReplyNotif, NULL,
        (__bridge CFDictionaryRef)rep, YES);
}

void JBHelperServeStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        JBLogForce(@"小助手应答通道已启动，数据目录 %@", JBSharedDir());
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            JBHelperRequestCallback, (__bridge CFStringRef)JBHelperRequestNotif, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
    });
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

NSString *JBSharedDir(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gLogLock = [[NSLock alloc] init];
        NSArray<NSString *> *candidates = @[
            @"/var/mobile/Library/JiBoKeyboard",
            @"/var/mobile/Library/Caches/JiBoKeyboard",
            @"/var/jb/var/mobile/Library/JiBoKeyboard",
            [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                stringByAppendingPathComponent:@"JiBoKeyboard"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"JiBoKeyboard"],
        ];
        NSFileManager *fm = [NSFileManager defaultManager];
        for (NSString *dir in candidates) {
            if (!dir.length) continue;
            if (![fm fileExistsAtPath:dir]) {
                [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
            }
            if (JBDirWritable(dir)) { gSharedDir = dir; break; }
        }
        if (!gSharedDir) gSharedDir = NSTemporaryDirectory();
    });
    return gSharedDir;
}

NSString *JBSharedPath(NSString *name) {
    return [JBSharedDir() stringByAppendingPathComponent:name];
}

static void JBLogInternal(BOOL force, NSString *msg) {
    @try {
        if (!force && !JBBoolPref(@"debugLog", NO)) return;
        (void)JBSharedDir();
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


/// 全局配置副本（SpringBoard 小助手有权限写，各 App 沙盒读不到自己的容器时靠它）
static NSArray<NSString *> *JBPrefsFileCandidates(void) {
    return @[@"/var/mobile/Library/JiBoKeyboard/prefs.json",
             @"/var/jb/var/mobile/Library/JiBoKeyboard/prefs.json"];
}

static NSDictionary *JBLoadPrefsFromStores(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in JBPrefsFileCandidates()) {
        if (![fm isReadableFileAtPath:p]) continue;
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (d.count) return d;
    }
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBPrefsDomain);
        NSDictionary *d = CFBridgingRelease(CFPreferencesCopyMultiple(
            NULL, (__bridge CFStringRef)JBPrefsDomain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
        if (d.count) return d;
    } @catch (id e) {}
    for (NSString *p in @[@"/var/mobile/Library/Preferences/com.jibo.jibokeyboard.plist",
                          @"/var/jb/var/mobile/Library/Preferences/com.jibo.jibokeyboard.plist",
                          [NSHomeDirectory() stringByAppendingPathComponent:
                              @"Library/Preferences/com.jibo.jibokeyboard.plist"]]) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (d.count) return d;
    }
    return @{};
}

/// 把当前配置落一份到全局文件（只有 SpringBoard 小助手这类有权限的进程能成功）
static void JBPersistPrefsToGlobalFile(NSDictionary *d) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in JBPrefsFileCandidates()) {
        NSString *dir = [p stringByDeletingLastPathComponent];
        if (![fm isWritableFileAtPath:dir]) continue;
        if ([d writeToFile:p atomically:YES]) return;
    }
}

/// 收到别的进程发来的偏好载荷：整份替换缓存，本进程立刻用上新值
static void JBPrefsChangedCallback(CFNotificationCenterRef center, void *observer,
                                   CFStringRef name, const void *object,
                                   CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object;
    if (!userInfo) return;
    NSDictionary *d = (__bridge NSDictionary *)userInfo;
    if (![d isKindOfClass:[NSDictionary class]] || !d.count) return;
    [JBCacheLock() lock];
    gPrefsCache = [d mutableCopy];
    [JBCacheLock() unlock];
    // SpringBoard 小助手这类有权限的进程顺手落盘，
    // 让「某个 App 改的配置」在别的 App 冷启动时也能读到。
    JBPersistPrefsToGlobalFile(d);
}

/// 共享数据（验证码/草稿/统计/前台）的载荷通知
static void JBSharedChangedCallback(CFNotificationCenterRef center, void *observer,
                                    CFStringRef name, const void *object,
                                    CFDictionaryRef userInfo) {
    (void)center; (void)observer; (void)name; (void)object;
    if (!userInfo) return;
    NSDictionary *d = (__bridge NSDictionary *)userInfo;
    if (![d isKindOfClass:[NSDictionary class]] || !d.count) return;
    [JBCacheLock() lock];
    if (!gSharedCache) gSharedCache = [NSMutableDictionary dictionary];
    for (id k in d) gSharedCache[k] = d[k];
    [JBCacheLock() unlock];
}

__attribute__((constructor)) static void JBSharedBootstrap(void) {
    JBCacheLock();
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        JBPrefsChangedCallback, (__bridge CFStringRef)JBPrefsChangedNotif, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
        JBSharedChangedCallback, (__bridge CFStringRef)JBSharedStoreChangedNotif, NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately);
}

NSDictionary *JBPrefs(void) {
    [JBCacheLock() lock];
    NSDictionary *cached = gPrefsCache;
    [JBCacheLock() unlock];
    if (cached) return cached;
    NSDictionary *loaded = JBLoadPrefsFromStores();
    [JBCacheLock() lock];
    if (!gPrefsCache) gPrefsCache = [loaded mutableCopy] ?: [NSMutableDictionary dictionary];
    NSDictionary *out = gPrefsCache;
    [JBCacheLock() unlock];
    return out;
}

void JBSetPrefValue(NSString *key, id value) {
    if (!key.length) return;
    [JBCacheLock() lock];
    if (!gPrefsCache) gPrefsCache = [NSMutableDictionary dictionary];
    if (value) gPrefsCache[key] = value; else [gPrefsCache removeObjectForKey:key];
    NSDictionary *snapshot = [gPrefsCache copy];
    [JBCacheLock() unlock];

    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)value,
                                 (__bridge CFStringRef)JBPrefsDomain);
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBPrefsDomain);
    } @catch (id e) {}
    JBPersistPrefsToGlobalFile(snapshot);
    // 带上整份配置广播：别的 App 里的键盘不用读文件也能立刻同步
    CFNotificationCenterPostNotification(
        CFNotificationCenterGetDarwinNotifyCenter(),
        (__bridge CFStringRef)JBPrefsChangedNotif, NULL,
        (__bridge CFDictionaryRef)snapshot, YES);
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

id JBReadJSON(NSString *name) {
    @try {
        NSData *data = [NSData dataWithContentsOfFile:JBSharedPath(name)];
        if (!data.length) return nil;
        return [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    } @catch (id e) { return nil; }
}

BOOL JBWriteJSON(NSString *name, id obj) {
    @try {
        if (!obj) return NO;
        NSData *data = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
        if (!data) return NO;
        return [data writeToFile:JBSharedPath(name) atomically:YES];
    } @catch (id e) { return NO; }
}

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
