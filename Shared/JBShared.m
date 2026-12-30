#import "JBShared.h"
#import <QuartzCore/QuartzCore.h>

NSString *const JBPrefsDomain = @"com.jibo.jibokeyboard";
NSString *const JBSharedStore = @"com.jibo.jibokeyboard.shared";
NSString *const JBPrefsChangedNotif = @"com.jibo.jibokeyboard/prefsChanged";

static NSString *gSharedDir = nil;
static NSLock *gLogLock = nil;

id JBSharedGet(NSString *key) {
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBSharedStore);
        CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                                        (__bridge CFStringRef)JBSharedStore);
        return CFBridgingRelease(v);
    } @catch (id e) { return nil; }
}

void JBSharedSet(NSString *key, id obj) {
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)key,
                                 (__bridge CFPropertyListRef)obj,
                                 (__bridge CFStringRef)JBSharedStore);
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBSharedStore);
    } @catch (id e) {}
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
            @"/var/jb/var/mobile/Library/JiBoKeyboard",
            [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject
                stringByAppendingPathComponent:@"JiBoKeyboard"],
            [NSTemporaryDirectory() stringByAppendingPathComponent:@"JiBoKeyboard"],
        ];
        for (NSString *dir in candidates) {
            if (dir.length && JBDirWritable(dir)) { gSharedDir = dir; break; }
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

NSDictionary *JBPrefs(void) {
    @try {
        CFPreferencesAppSynchronize((__bridge CFStringRef)JBPrefsDomain);
        NSDictionary *d = CFBridgingRelease(CFPreferencesCopyMultiple(
            NULL, (__bridge CFStringRef)JBPrefsDomain,
            kCFPreferencesCurrentUser, kCFPreferencesAnyHost));
        if (d.count) return d;
    } @catch (id e) {}
    // 文件兜底：rootless / roothide / 普通路径都试一遍
    NSArray<NSString *> *paths = @[
        @"/var/mobile/Library/Preferences/com.jibo.jibokeyboard.plist",
        @"/var/jb/var/mobile/Library/Preferences/com.jibo.jibokeyboard.plist",
        [NSHomeDirectory() stringByAppendingPathComponent:
            @"Library/Preferences/com.jibo.jibokeyboard.plist"],
    ];
    for (NSString *p in paths) {
        NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:p];
        if (d.count) return d;
    }
    return @{};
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
