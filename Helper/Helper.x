#import "../Shared/JBShared.h"
#import <objc/runtime.h>

// 季伯键盘 SpringBoard 小助手：只干两件事——
// 1) 监听通知，提取验证码/取件码/取餐码写 codes.json
// 2) 记录前台 App bundle id 写 foreground.json（草稿按 App 分开存）
// 不建任何窗口、不改任何界面，全部 @try 包裹，绝不拖垮 SpringBoard。

static NSString *gLastForeground = nil;
static BOOL gLoggedForegroundFail = NO;

static NSString *JBStringFromBulletin(id bulletin, NSArray<NSString *> *keys);

#pragma mark - App 显示名（SpringBoard 里查最准）

// 宿主 App 沙盒里查 LSApplicationProxy 常常只拿到拼音/英文名，
// 小助手跑在 SpringBoard，直接问 SBApplication 的 displayName 才是系统显示的中文名。
static NSString *JBAppDisplayNameFor(NSString *bid) {
    if (!bid.length) return @"";
    @try {
        Class cls = NSClassFromString(@"SBApplicationController");
        if (!cls) return @"";
        SEL sh = sel_registerName("sharedInstance");
        if (![cls respondsToSelector:sh]) return @"";
        typedef id (*JBObjFn)(id, SEL);
        JBObjFn objFn = (JBObjFn)[cls methodForSelector:sh];
        id ctrl = objFn ? objFn(cls, sh) : nil;
        if (!ctrl) return @"";

        SEL bidSel = sel_registerName("applicationWithBundleIdentifier:");
        id app = nil;
        if ([ctrl respondsToSelector:bidSel]) {
            typedef id (*JBBidFn)(id, SEL, NSString *);
            JBBidFn fn = (JBBidFn)[ctrl methodForSelector:bidSel];
            app = fn ? fn(ctrl, bidSel, bid) : nil;
        }
        if (!app) return @"";

        for (NSString *selName in @[@"displayName", @"localizedName"]) {
            SEL s = sel_registerName(selName.UTF8String);
            if (![app respondsToSelector:s]) continue;
            JBObjFn fn = (JBObjFn)[app methodForSelector:s];
            id v = fn ? fn(app, s) : nil;
            if ([v isKindOfClass:[NSString class]] && [v length]) return v;
        }
    } @catch (id e) {}
    return @"";
}

// 把「bundle id → 显示名」缓存进共享存储，给键盘卡片用（老记录也能补出中文名）
static void JBSyncAppNames(NSArray *notifications) {
    @try {
        id old = JBSharedGet(@"appnames");
        NSMutableDictionary *map = [old isKindOfClass:[NSDictionary class]] ?
            [old mutableCopy] : [NSMutableDictionary dictionary];
        BOOL changed = NO;
        for (NSDictionary *n in notifications) {
            if (![n isKindOfClass:[NSDictionary class]]) continue;
            NSString *bid = n[@"section"];
            if (![bid isKindOfClass:[NSString class]] || !bid.length) continue;
            if ([map[bid] isKindOfClass:[NSString class]] && [map[bid] length]) continue;
            NSString *name = [n[@"app"] isKindOfClass:[NSString class]] && [n[@"app"] length]
                ? n[@"app"] : JBAppDisplayNameFor(bid);
            if (name.length) { map[bid] = name; changed = YES; }
        }
        while (map.count > 80) [map removeObjectForKey:map.allKeys.firstObject];
        if (changed) JBSharedSet(@"appnames", map);
    } @catch (id e) {}
}



static void JBAddCode(NSString *code, NSString *type, NSString *source) {
    @try {
        if (!code.length) return;
        NSMutableArray *all = [JBReadJSON(@"codes.json") mutableCopy] ?: [NSMutableArray array];
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        // 2 分钟内同码去重
        for (NSDictionary *c in all) {
            if ([c[@"code"] isEqualToString:code] && now - [c[@"time"] doubleValue] < 120)
                return;
        }
        [all addObject:@{@"code": code, @"type": type,
                         @"source": source ?: @"通知", @"time": @(now)}];
        while (all.count > 20) [all removeObjectAtIndex:0];
        JBWriteJSON(@"codes.json", all);   // 兜底
        JBSharedSet(@"codes", all);         // 宿主 App / 设置页真正读的是这个
        JBLog(@"提取到%@ %@ 来源=%@", type, code, source);
    } @catch (id e) {}
}

static void JBExtractCodes(NSString *text, NSString *source) {
    if (!text.length || !JBBoolPref(@"featCode", YES)) return;
    @try {
        NSArray<NSArray<NSString *> *> *patterns = @[
            // 类型, 正则（第 1 捕获组为码）
            @[@"code",   @"(?:验证码|校验码|动态码|安全码)[^0-9A-Za-z]{0,10}([0-9]{4,8})"],
            @[@"pickup", @"(?:取件码|提货码|取货码|自提码)[^0-9A-Za-z]{0,6}([0-9A-Za-z][0-9A-Za-z\\-]{2,14})"],
            @[@"meal",   @"(?:取餐码|叫号|取餐号)[^0-9A-Za-z]{0,6}([0-9A-Za-z][0-9A-Za-z\\-]{1,10})"],
            @[@"code",   @"【[^】]{2,20}】[^0-9]{0,12}([0-9]{6})(?![0-9])"],
        ];
        for (NSArray<NSString *> *p in patterns) {
            NSRegularExpression *re = [NSRegularExpression
                regularExpressionWithPattern:p[1] options:0 error:nil];
            NSTextCheckingResult *m = [re firstMatchInString:text options:0
                                                        range:NSMakeRange(0, text.length)];
            if (m && m.numberOfRanges > 1) {
                NSString *code = [text substringWithRange:[m rangeAtIndex:1]];
                JBAddCode(code, p[0], source);
                return; // 一条通知只取一个码
            }
        }
    } @catch (id e) {}
}

static NSString *JBStringFromBulletin(id bulletin, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        @try {
            id v = [bulletin valueForKey:key];
            if ([v isKindOfClass:[NSString class]] && [v length]) return v;
        } @catch (id e) {}
        @try {
            SEL sel = NSSelectorFromString(key);
            if ([bulletin respondsToSelector:sel]) {
                id v = [bulletin performSelector:sel];
                if ([v isKindOfClass:[NSString class]] && [v length]) return v;
            }
        } @catch (id e) {}
    }
    return nil;
}

static NSString *JBNotifCategory(NSString *text) {
    if ([text containsString:@"验证码"] || [text containsString:@"取件码"] ||
        [text containsString:@"取餐码"] || [text containsString:@"校验码"] ||
        [text containsString:@"动态码"])
        return @"code";
    if ([text containsString:@"快递"] || [text containsString:@"包裹"] ||
        [text containsString:@"驿站"] || [text containsString:@"丰巢"] ||
        [text containsString:@"派送"] || [text containsString:@"签收"] ||
        [text containsString:@"取件"])
        return @"express";
    if ([text containsString:@"银行"] || [text containsString:@"转账"] ||
        [text containsString:@"到账"] || [text containsString:@"余额"] ||
        [text containsString:@"消费"] || [text containsString:@"还款"] ||
        [text containsString:@"账单"])
        return @"bank";
    return @"other";
}

static void JBRecordNotification(NSString *title, NSString *message, NSString *section) {
    @try {
        if (!JBBoolPref(@"featNotif", YES)) return;
        if (!title.length && !message.length) return;
        NSString *exclude = JBStringPref(@"notifExcludeApps");
        if (exclude.length && section.length) {
            NSArray *parts = [exclude componentsSeparatedByCharactersInSet:
                [NSCharacterSet characterSetWithCharactersInString:@",; "]];
            if ([parts containsObject:section]) return;
        }
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        id shared = JBSharedGet(@"notifications");
        NSMutableArray *all = [shared isKindOfClass:[NSArray class]] ? [shared mutableCopy] : nil;
        if (!all) all = [JBReadJSON(@"notifications.json") mutableCopy] ?: [NSMutableArray array];
        // 60 秒内同 App 同标题同内容去重（BBServer 可能重复发布）
        for (NSDictionary *n in all) {
            if ([n isKindOfClass:[NSDictionary class]] &&
                now - [n[@"time"] doubleValue] < 60 &&
                [n[@"section"] isEqualToString:(section ?: @"")] &&
                [n[@"title"] isEqualToString:(title ?: @"")] &&
                [n[@"message"] isEqualToString:(message ?: @"")])
                return;
        }
        NSString *text = [NSString stringWithFormat:@"%@ %@", title ?: @"", message ?: @""];
        // ★ 0.3.25：记录时就把 App 显示名一起存下来（SpringBoard 查得到中文名），
        //   卡片就不用再猜 bundle id 了。
        NSString *appName = JBAppDisplayNameFor(section);
        [all addObject:@{@"title": title ?: @"",
                         @"message": message ?: @"",
                         @"section": section ?: @"",
                         @"app": appName ?: @"",
                         @"category": JBNotifCategory(text),
                         @"time": @(now)}];
        double keepDays = JBDoublePref(@"notifKeepDays", 7);
        if (keepDays < 1) keepDays = 7;
        NSInteger maxCount = (NSInteger)JBDoublePref(@"notifMaxCount", 200);
        if (maxCount < 10) maxCount = 200;
        NSMutableArray *kept = [NSMutableArray array];
        for (NSDictionary *n in all)
            if ([n isKindOfClass:[NSDictionary class]] &&
                now - [n[@"time"] doubleValue] < keepDays * 86400) [kept addObject:n];
        while ((NSInteger)kept.count > maxCount) [kept removeObjectAtIndex:0];
        JBSharedSet(@"notifications", kept);      // 键盘/设置页真正读的是这个
        JBWriteJSON(@"notifications.json", kept); // 兜底
        JBSyncAppNames(kept);                     // bundle id → 中文显示名（含老记录补名）
        JBLog(@"记录通知 [%@] %@ %@", section, title, message);
    } @catch (id e) {}
}

static void JBHandleBulletin(id bulletin) {
    @try {
        if (!bulletin || !JBBoolPref(@"enabled", YES)) return;
        NSString *title = JBStringFromBulletin(bulletin, @[@"title", @"header"]);
        NSString *message = JBStringFromBulletin(bulletin, @[@"message", @"body", @"subtitle"]);
        NSString *section = JBStringFromBulletin(bulletin, @[@"sectionID", @"sectionId"]);
        NSString *text = [NSString stringWithFormat:@"%@ %@", title ?: @"", message ?: @""];
        JBExtractCodes(text, section ?: title);
        JBRecordNotification(title, message, section);
    } @catch (id e) {}
}

%hook BBServer
- (void)publishBulletin:(id)bulletin destinations:(unsigned long long)destinations {
    %orig;
    JBHandleBulletin(bulletin);
}
%end

#pragma mark - 前台 App

static NSString *JBForegroundBundleId(void) {
    @try {
        // 路径 1：SBApplicationController
        Class ctrlCls = NSClassFromString(@"SBApplicationController");
        if (ctrlCls && [ctrlCls respondsToSelector:@selector(sharedInstance)]) {
            id ctrl = [ctrlCls performSelector:@selector(sharedInstance)];
            for (NSString *selName in @[@"foregroundApplication", @"frontmostApplication"]) {
                SEL sel = NSSelectorFromString(selName);
                if ([ctrl respondsToSelector:sel]) {
                    id app = [ctrl performSelector:sel];
                    NSString *bid = JBStringFromBulletin(app, @[@"bundleIdentifier"]);
                    if (bid.length) return bid;
                }
            }
        }
        // 路径 2：SpringBoard 本体
        Class sbCls = NSClassFromString(@"SpringBoard");
        if (sbCls && [sbCls respondsToSelector:@selector(sharedApplication)]) {
            id sb = [sbCls performSelector:@selector(sharedApplication)];
            for (NSString *selName in @[@"_accessibilityFrontMostApplication",
                                        @"frontmostApplication", @"foregroundApplication"]) {
                SEL sel = NSSelectorFromString(selName);
                if ([sb respondsToSelector:sel]) {
                    id app = [sb performSelector:sel];
                    NSString *bid = JBStringFromBulletin(app, @[@"bundleIdentifier"]);
                    if (bid.length) return bid;
                }
            }
        }
    } @catch (id e) {}
    return nil;
}

#pragma mark - 剪贴板历史（0.3.27）

// 由 SpringBoard 小助手来读剪贴板：沙盒 App 自己去读会弹「允许粘贴」系统提示，
// SpringBoard 有系统权限，读起来没有提示，也不影响用户。
// 只比 changeCount，内容没变就不取，几乎零开销。
static NSInteger gLastClipChange = -1;

static void JBClipboardTick(void) {
    @try {
        if (!JBBoolPref(@"featClip", YES)) return;
        UIPasteboard *pb = [UIPasteboard generalPasteboard];
        if (!pb) return;
        NSInteger cc = (NSInteger)pb.changeCount;
        if (cc == gLastClipChange) return;
        BOOL first = (gLastClipChange < 0);
        gLastClipChange = cc;
        if (first || cc == 0) return;          // 启动第一次只记基线，不回填旧内容
        NSString *s = pb.string;
        if (!s.length || s.length > 2000) return;

        id old = JBSharedGet(@"clipboard");
        NSMutableArray *list = [old isKindOfClass:[NSArray class]] ?
            [old mutableCopy] : [NSMutableArray array];
        if (list.count) {
            id head = list.firstObject;
            if ([head isKindOfClass:[NSDictionary class]] &&
                [head[@"text"] isEqualToString:s]) return;   // 与最近一条相同就不再记
        }
        [list insertObject:@{@"text": s,
                             @"time": @([NSDate date].timeIntervalSince1970)} atIndex:0];
        while ((NSInteger)list.count > 20) [list removeLastObject];
        JBSharedSet(@"clipboard", list);      // 键盘/设置页真正读的是这个
        JBWriteJSON(@"clipboard.json", list); // 兜底
        JBLog(@"剪贴板记录 %lu 字，共 %lu 条", (unsigned long)s.length, (unsigned long)list.count);
    } @catch (id e) {}
}

static void JBForegroundTick(void) {
    @try {
        if (!JBBoolPref(@"enabled", YES)) return;
        JBClipboardTick();
        NSString *bid = JBForegroundBundleId();
        if (!bid.length) {
            if (!gLoggedForegroundFail) {
                gLoggedForegroundFail = YES;
                JBLogForce(@"小助手：前台 App 查询失败（草稿将存到 unknown），iOS 版本=%@",
                           NSProcessInfo.processInfo.operatingSystemVersionString);
            }
            return;
        }
        NSTimeInterval now = [NSDate date].timeIntervalSince1970;
        if (![bid isEqualToString:gLastForeground]) {
            gLastForeground = [bid copy];
            JBWriteJSON(@"foreground.json", @{@"bundleId": bid, @"time": @(now)});
            JBSharedSet(@"foreground", @{@"bundleId": bid, @"time": @(now)});
            JBLog(@"前台 App -> %@", bid);
        } else {
            // 心跳刷新时间戳，键盘那边以 300 秒判新鲜
            static NSTimeInterval lastBeat = 0;
            if (now - lastBeat > 60) {
                lastBeat = now;
                JBWriteJSON(@"foreground.json", @{@"bundleId": bid, @"time": @(now)});
            }
        }
    } @catch (id e) {}
}

#pragma mark - ★ 配置/数据同步引擎（0.3.16）
// 为什么必须由小助手来做：
//   微信、豆包这些 App 跑在自己的沙盒里，只能读写自己容器下的 Documents。
//   设置页也一样，它写的那份只存在设置 App 自己的容器里。
//   于是「设置里改了 → 微信里的键盘看不到」—— 这正是 0.3.15 的老毛病。
//   唯一能同时读写所有容器的，是跑在 SpringBoard 里的这个小助手。
//
// 流程：
//   任何进程改配置 → 响 JBPrefsChangedNotif（只传名字）
//   → 小助手扫全部容器，挑 __v 最大的那份当权威
//   → 写回每个容器 + 全局目录
//   → 响 JBPrefsPushedNotif
//   → 各 App 里的键盘重读自己容器 → 工具条立刻重排

static NSString *const JBCtrBase = @"/var/mobile/Containers/Data/Application";

/// 扫出所有存在 JiBoKeyboard 目录的 App 数据容器
static NSArray<NSString *> *JBAllAppDirs(void) {
    // ★ 0.3.52：容器枚举要列几百个 UUID、再逐个 fileExists，是 SpringBoard 里的重活。
    //   以前每 8 秒扫一遍（还带读日志），整机跟着发卡。现在结果缓存 30 秒。
    static NSArray<NSString *> *sCache = nil;
    static NSTimeInterval sCacheAt = 0;
    NSTimeInterval now = [NSDate date].timeIntervalSince1970;
    if (sCache && now - sCacheAt < 30.0) return sCache;
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *uuidList = [fm contentsOfDirectoryAtPath:JBCtrBase error:nil];
    for (NSString *uuid in uuidList) {
        NSString *docs = [NSString stringWithFormat:@"%@/%@/Documents", JBCtrBase, uuid];
        NSString *dir = [docs stringByAppendingPathComponent:@"JiBoKeyboard"];
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:dir isDirectory:&isDir] && isDir) [out addObject:dir];
    }
    sCache = out;
    sCacheAt = now;
    return out;
}

/// 全部容器目录 + 小助手自己的目录（SpringBoard 写在全局目录）
static NSArray<NSString *> *JBAllSyncDirs(void) {
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithArray:JBAllAppDirs()];
    NSString *mine = JBPrivateDir();
    if (mine.length && ![out containsObject:mine]) [out addObject:mine];
    return out;
}

static NSDictionary *JBNewestPrefsAcross(void) {
    // 候选：① 全局 CFPreferences 层（已有权威） ② 各 App 容器里的 prefs.json
    // 统一规则：只认带 __v 的，取版本号最大者。
    NSDictionary *best = nil;
    double bestV = -DBL_MAX;

    NSDictionary *g = JBReadGlobalPrefsDomain();
    if ([g isKindOfClass:[NSDictionary class]] && g.count && g[@"__v"]) {
        best = g;
        bestV = [g[@"__v"] doubleValue];
    }

    for (NSString *dir in JBAllSyncDirs()) {
        NSDictionary *d = JBReadJSONFileInDir(dir, @"prefs.json");
        if (![d isKindOfClass:[NSDictionary class]] || !d.count) continue;
        id v = d[@"__v"];
        if (!v) continue;                       // 无版本号的不参与
        double vv = [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0;
        if (vv > bestV) { bestV = vv; best = d; }
    }
    return best;
}

/// 把权威配置灌回所有容器
static NSInteger JBPushPrefsToAll(void) {
    NSDictionary *best = JBNewestPrefsAcross();
    if (!best.count) return 0;

    // ★ 第一步必须是全局 CFPreferences 层。
    //   它由小助手（SpringBoard，无沙盒）写入、所有 App 都能读到 ——
    //   这是唯一不依赖文件权限的跨进程通道。
    BOOL globalOK = JBWriteGlobalPrefsDomain(best);

    // 第二步：各 App 容器也写一份（多一层保险，且让 Filza 能看）
    NSInteger n = 0;
    for (NSString *dir in JBAllSyncDirs()) {
        if (JBWritePrefsSnapshot(best, dir)) n++;
    }
    if (globalOK) n++;
    return n;
}

/// 共享数据（验证码/草稿/统计/通知/前台）也按「最新最全」合并后回灌
#pragma mark - 沙盒 App 日志并回主日志（0.3.45）

// 关键事实：沙盒 App 写不进 /var/mobile/Library/JiBoKeyboard（沙盒限制），
// JBPrivateDir 会自动退到自己容器的 Documents/JiBoKeyboard，日志就留在那儿。
// 结果主日志里只能看到 Sileo/Filza/Preferences 这些非沙盒进程，
// 微信/豆包/闲鱼这些真正的宿主一行都没有 —— 看起来像「没注入」，其实只是写不进来。
// 小助手跑在 SpringBoard（有权限），每轮对账时把各容器的日志并回主日志。
static void JBMergeAppLogs(void) {
    @try {
        // ★ 0.3.52：只在开了调试日志时才搬。默认关着的时候，
        //   各 App 容器里压根没有日志文件，这一趟纯属白扫几百个目录。
        if (!JBBoolPref(@"debugLog", NO)) return;
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *mainPath = JBSharedPath(@"JiBoKeyboard.log");
        NSArray *dirs = JBAllAppDirs();
        for (NSString *dir in dirs) {
            NSString *p = [dir stringByAppendingPathComponent:@"JiBoKeyboard.log"];
            if (!p.length || [p isEqualToString:mainPath]) continue;
            NSDictionary *attr = [fm attributesOfItemAtPath:p error:nil];
            unsigned long long sz = [attr[NSFileSize] unsignedLongLongValue];
            if (sz == 0) continue;
            NSData *data = [NSData dataWithContentsOfFile:p];
            if (!data.length) continue;
            // 先清空源文件，避免下一轮重复搬同一段
            [fm createFileAtPath:p contents:[NSData data] attributes:nil];
            NSString *txt = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if (!txt.length) continue;
            if (txt.length > 200000) txt = [txt substringFromIndex:txt.length - 200000];
            NSData *out = [txt dataUsingEncoding:NSUTF8StringEncoding];
            NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:mainPath];
            if (!fh) {
                [out writeToFile:mainPath atomically:YES];
            } else {
                [fh seekToEndOfFile];
                [fh writeData:out];
                [fh closeFile];
            }
        }
    } @catch (id e) {}
}

static void JBPushSharedToAll(void) {
    NSArray<NSString *> *keys = JBSharedKeys();
    NSMutableDictionary<NSString *, id> *merged = [NSMutableDictionary dictionary];
    for (NSString *key in keys) {
        NSString *fname = [key stringByAppendingString:@".json"];
        BOOL isStats = [key isEqualToString:@"stats"];
        id winner = nil;
        NSUInteger winnerCount = 0;
        for (NSString *dir in JBAllSyncDirs()) {
            id obj = JBReadJSONFileInDir(dir, fname);
            if (!obj) continue;
            // ★ 0.3.31：stats 绝不能「挑一份原样写回所有容器」。
            //   以前按「数组条数最多」挑赢家，字典一律算 1 条，于是第一个目录那份
            //   不管多旧都会被当成赢家、盖掉其它容器里今天的字数——表现就是
            //   「切个 App / 过一会儿今日字数归零」。这里改成逐份合并取最大。
            if (isStats) { winner = JBMergeStats(winner, obj); continue; }
            NSUInteger cnt = [obj isKindOfClass:[NSArray class]] ? [(NSArray *)obj count] : 1;
            if (cnt > winnerCount) { winnerCount = cnt; winner = obj; }
        }
        if (winner) merged[key] = winner;
    }
    for (NSString *dir in JBAllSyncDirs())
        for (NSString *key in merged)
            JBWriteJSONFileToDir(dir, [key stringByAppendingString:@".json"], merged[key]);
}

static NSTimeInterval gLastPush = 0;
static BOOL gPushPending = NO;
static dispatch_queue_t gPushQueue = NULL;

static void JBDoFullPushNow(NSString *reason);

// ★ 0.3.55：整条推送链路改到自己的串行队列上，SpringBoard 主线程一次文件读写都不做。
//   真机日志（两份、跨 3 天）里「同步推送」被调了 12520 次，每次往 55 个容器各写一遍，
//   累计约 68 万次落盘，同一秒能刷 214 行日志 —— 这就是整机卡、以及 SpringBoard
//   在启动窗口里做这份重活被看门狗打死、反复注销的根因。
//   现在：① 不在主线程；② 冷却期从 0.25 秒拉到 5 秒，期间的请求合并成一次尾随执行。
static void JBDoFullPush(NSString *reason) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gPushQueue = dispatch_queue_create("com.jibo.jibokeyboard.push", DISPATCH_QUEUE_SERIAL);
    });
    NSString *r = [reason copy] ?: @"?";
    dispatch_async(gPushQueue, ^{
        @try {
            NSTimeInterval now = [NSDate date].timeIntervalSince1970;
            NSTimeInterval wait = 5.0 - (now - gLastPush);
            if (wait > 0) {
                if (!gPushPending) {
                    gPushPending = YES;
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(wait * NSEC_PER_SEC)),
                                   gPushQueue, ^{
                        gPushPending = NO;
                        JBDoFullPushNow(@"合并延迟");
                    });
                }
                return;
            }
            JBDoFullPushNow(r);
        } @catch (id e) {}
    });
}

static void JBDoFullPushNow(NSString *reason) {
    @try {
        gLastPush = [NSDate date].timeIntervalSince1970;

        NSInteger n = JBPushPrefsToAll();
        JBPushSharedToAll();

        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)JBPrefsPushedNotif, NULL, NULL, YES);
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
            (__bridge CFStringRef)JBSharedPushedNotif, NULL, NULL, YES);
        NSDictionary *chk = JBReadGlobalPrefsDomain();
        BOOL gOK = (chk.count > 0 && chk[@"__v"]);
        // 日志降噪：推送本身不再每次 force 写一行，只在调试日志开着时写
        if (JBBoolPref(@"debugLog", NO))
            JBLogForce(@"同步推送(%@) 全局层=%@ 已灌入 %ld 处 v=%@",
                       reason ?: @"?", gOK ? @"OK" : @"失败",
                       (long)n, gOK ? (chk[@"__v"] ?: @"?") : @"无");
    } @catch (id e) {
        JBLogForce(@"同步推送异常: %@", e);
    }
}

static void JBChangedCallback(CFNotificationCenterRef center, void *observer,
                              CFStringRef name, const void *object, CFDictionaryRef info) {
    (void)center; (void)observer; (void)object; (void)info;
    NSString *n = (__bridge NSString *)name;
    JBDoFullPush([n containsString:@"shared"] ? @"共享数据" : @"配置");
}

#pragma mark - 注入名单自愈（0.3.40：让新装的 App 也能有工具条）

// ElleKit 的注入名单是 /usr/lib/TweakInject/<tweak>.plist 里的 Filter/Bundles。
// postinst 只在安装那一刻扫一遍，之后新装的 App 不在名单里 → 该 App 永远没有工具条。
// 小助手跑在 SpringBoard，每次开机/注销都在这儿补扫一遍，把名单补齐，
// 新 App 下次启动就直接注入，不用重装插件。
static NSArray<NSString *> *JBInstalledBundleIDs(void) {
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    @try {
        Class cls = NSClassFromString(@"LSApplicationWorkspace");
        SEL sh = sel_registerName("defaultWorkspace");
        if (cls && [cls respondsToSelector:sh]) {
            id (*wsFn)(id, SEL) = (id (*)(id, SEL))[cls methodForSelector:sh];
            id ws = wsFn ? wsFn(cls, sh) : nil;
            SEL all = sel_registerName("allInstalledApplications");
            if (ws && [ws respondsToSelector:all]) {
                id (*allFn)(id, SEL) = (id (*)(id, SEL))[ws methodForSelector:all];
                id list = allFn ? allFn(ws, all) : nil;
                if ([list isKindOfClass:[NSArray class]]) {
                    for (id p in (NSArray *)list) {
                        SEL b = sel_registerName("bundleIdentifier");
                        if (![p respondsToSelector:b]) continue;
                        id (*bFn)(id, SEL) = (id (*)(id, SEL))[p methodForSelector:b];
                        id bid = bFn ? bFn(p, b) : nil;
                        if ([bid isKindOfClass:[NSString class]] && [bid length]) [ids addObject:bid];
                    }
                }
            }
        }
    } @catch (id e) {}
    // 兜底：扫三个 App 目录的 Info.plist（LaunchServices 拿不到时）
    if (ids.count < 20) {
        NSFileManager *fm = NSFileManager.defaultManager;
        id (^readBID)(NSString *) = ^id(NSString *appPath) {
            @try {
                NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                    [appPath stringByAppendingPathComponent:@"Info.plist"]];
                NSString *bid = info[@"CFBundleIdentifier"];
                return [bid isKindOfClass:[NSString class]] && bid.length ? bid : nil;
            } @catch (id e) { return nil; }
        };
        for (NSString *base in @[@"/var/containers/Bundle/Application",
                                 @"/Applications", @"/System/Applications"]) {
            @try {
                for (NSString *t in [fm contentsOfDirectoryAtPath:base error:nil]) {
                    NSString *dir = [base stringByAppendingPathComponent:t];
                    if ([t hasSuffix:@".app"]) {
                        id bid = readBID(dir);
                        if (bid) [ids addObject:bid];
                        continue;
                    }
                    for (NSString *sub in [fm contentsOfDirectoryAtPath:dir error:nil]) {
                        if (![sub hasSuffix:@".app"]) continue;
                        id bid = readBID([dir stringByAppendingPathComponent:sub]);
                        if (bid) [ids addObject:bid];
                    }
                }
            } @catch (id e) {}
        }
    }
    return ids;
}

static NSString *JBInjectPlistPath(void) {
    for (NSString *p in @[@"/var/jb/usr/lib/TweakInject/JiBoKeyboard.plist",
                          @"/usr/lib/TweakInject/JiBoKeyboard.plist",
                          @"/var/jb/Library/MobileSubstrate/DynamicLibraries/JiBoKeyboard.plist",
                          @"/Library/MobileSubstrate/DynamicLibraries/JiBoKeyboard.plist"]) {
        if ([NSFileManager.defaultManager fileExistsAtPath:p]) return p;
    }
    return nil;
}

static void JBSyncInjectList(void) {
    @try {
        NSString *path = JBInjectPlistPath();
        if (!path.length) { JBLogForce(@"注入名单自愈：找不到 jiBoKeyboard.plist"); return; }
        NSArray *found = JBInstalledBundleIDs();
        if (found.count < 20) { JBLogForce(@"注入名单自愈：只扫到 %lu 个 App，放弃改写", (unsigned long)found.count); return; }

        NSMutableArray<NSString *> *bundles = [NSMutableArray arrayWithObject:@"com.apple.UIKit"];
        NSMutableSet *seen = [NSMutableSet setWithObject:@"com.apple.UIKit"];
        for (NSString *bid in found) {
            if ([seen containsObject:bid]) continue;
            // 键盘扩展（appex）不注入，挂了也是双份
            if ([bid hasSuffix:@".keyboard"] || [bid hasSuffix:@".Keyboard"] ||
                [bid hasSuffix:@"-extension"]) continue;
            [seen addObject:bid];
            [bundles addObject:bid];
        }
        [bundles sortUsingSelector:@selector(compare:)];   // 稳定输出，便于比对

        NSDictionary *old = [NSDictionary dictionaryWithContentsOfFile:path];
        NSArray *oldBundles = old[@"Filter"][@"Bundles"];
        if ([oldBundles isKindOfClass:[NSArray class]] && [oldBundles isEqualToArray:bundles]) return;

        NSDictionary *plist = @{@"Filter": @{@"Bundles": bundles}};
        NSData *data = [NSPropertyListSerialization dataWithPropertyList:plist
                            format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
        if (!data) return;
        // atomically:NO —— 原子写要先在目录里建临时文件再 rename，
        // 而 /usr/lib/TweakInject 目录属 root:wheel，SpringBoard 是 mobile，rename 必失败；
        // 直接覆盖原文件只要该文件对 mobile 可写（postinst 里设成 0666）就行。
        BOOL ok = [data writeToFile:path atomically:NO];
        if (!ok) { JBLogForce(@"注入名单自愈：写 %@ 失败（权限，需 0666）", path); return; }
        @try { [NSFileManager.defaultManager setAttributes:@{NSFilePosixPermissions: @0644} ofItemAtPath:path error:nil]; } @catch (id e) {}
        JBLogForce(@"注入名单自愈：%lu → %lu 个 bundle", (unsigned long)oldBundles.count, (unsigned long)bundles.count);
    } @catch (id e) {
        JBLogForce(@"注入名单自愈异常: %@", e);
    }
}

static void JBHelperSyncStart(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 日志挪到 once 块外：写日志会回头要目录/配置，once 锁未释放就重入会 SIGTRAP
        for (NSString *n in @[JBPrefsChangedNotif, JBSharedStoreChangedNotif, JBHelperRequestNotif]) {
            CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), NULL,
                JBChangedCallback, (__bridge CFStringRef)n, NULL,
                CFNotificationSuspensionBehaviorDeliverImmediately);
        }
        // ★ 关键：%ctor 执行时 SpringBoard 的主线程 runloop 还没起来，
        //   直接 [NSTimer scheduledTimer...] 挂到当前（可能是非主）runloop，
        //   可能永远不触发。必须显式丢到主队列，等 runloop 跑起来再装定时器。
        dispatch_async(dispatch_get_main_queue(), ^{
            // 启动补齐（0.3.55：2 秒 → 8 秒。启动窗口里做全容器推送，
            // 很容易超看门狗时限被系统杀掉，表现就是开机/注销后反复注销）
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8.0 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                JBDoFullPush(@"启动补齐");
                // ★ 0.3.40：补扫本机 App，补齐 ElleKit 注入名单（新装 App 也能有工具条）
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(4.0 * NSEC_PER_SEC)),
                               dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    JBSyncInjectList();
                });
                // ★ 0.3.25：把存量通知的 bundle id 补成中文显示名（老记录当初没存名字）
                @try {
                    id list = JBSharedGet(@"notifications");
                    if ([list isKindOfClass:[NSArray class]]) JBSyncAppNames(list);
                } @catch (id e) {}
            });

            // 兜底对账：通知万一被系统丢掉，也能自动收敛。
            // 用 dispatch_source 而不是 NSTimer：前者不受 runloop mode 影响，
            // 锁屏/低电量/后台都不会被挂起。
            dispatch_source_t timer = dispatch_source_create(
                DISPATCH_SOURCE_TYPE_TIMER, 0, 0,
                dispatch_get_global_queue(QOS_CLASS_UTILITY, 0));
            if (timer) {
                // ★ 0.3.52：8 秒 → 45 秒。这个定时器只是「兜底对账」，
                //   真正的同步是变更通知驱动的；8 秒一轮全容器扫描把 SpringBoard 拖垮了。
                dispatch_source_set_timer(timer,
                    dispatch_time(DISPATCH_TIME_NOW, (int64_t)(45.0 * NSEC_PER_SEC)),
                    (uint64_t)(45.0 * NSEC_PER_SEC),
                    (uint64_t)(5.0 * NSEC_PER_SEC));
                dispatch_source_set_event_handler(timer, ^{
                    @try { JBMergeAppLogs(); } @catch (id e) {}
                    // 轻量对账：只比「全局层」与「自己容器那份」两个文件，
                    // 不再遍历所有 App 容器（那是 0.3.52 之前整机卡顿的元凶）。
                    @try {
                        NSDictionary *g = JBReadGlobalPrefsDomain();
                        double gv = [g[@"__v"] respondsToSelector:@selector(doubleValue)]
                                  ? [g[@"__v"] doubleValue] : -1;
                        NSDictionary *own = JBReadJSONFileInDir(JBPrivateDir(), @"prefs.json");
                        double ov = [own[@"__v"] respondsToSelector:@selector(doubleValue)]
                                  ? [own[@"__v"] doubleValue] : -1;
                        if (gv >= 0 && ov >= 0 && gv != ov) {
                            JBDoFullPush(@"定时对账");
                        }
                    } @catch (id e) {}
                });
                dispatch_resume(timer);
                // 持有引用防止被释放（static 变量，进程存活期内一直在）
                static dispatch_source_t sKeepAlive = nil;
                sKeepAlive = timer;
                (void)sKeepAlive;   // 只是持有引用，读不读都算「用过」
            }
        });
    });
}

%ctor {
    JBHelperServeStart();
    JBHelperSyncStart();
    // ★ 0.3.55：这行以前在 SpringBoard 启动路径上同步枚举几百个容器目录（再逐个 stat），
    //   正好落在看门狗最严的启动窗口里 —— 慢一点就被杀，杀完重启又慢，就成了「无限注销」。
    //   现在挪到后台队列，12 秒后再数，只写日志用。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12.0 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @try {
            JBLogForce(@"同步引擎启动 容器数=%lu", (unsigned long)JBAllAppDirs().count);
        } @catch (id e) {}
    });
    @autoreleasepool {
        @try {
            JBLogForce(@"季伯键盘小助手加载 process=%@ sharedDir=%@ BBServer=%@",
                       NSProcessInfo.processInfo.processName, JBSharedDir(),
                       NSClassFromString(@"BBServer") ? @"有" : @"无（验证码提取不可用）");
            if (NSClassFromString(@"BBServer")) {
                %init;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                // ★ 0.3.52：1 秒 → 2 秒。剪贴板靠 changeCount 判断，2 秒足够；
                //   前台 App 心跳本来就是 60 秒才写一次。
                [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES
                                                  block:^(NSTimer *t) { JBForegroundTick(); }];
                JBForegroundTick();
            });
        } @catch (id e) {
            JBLogForce(@"小助手初始化异常: %@", e);
        }
    }
}
