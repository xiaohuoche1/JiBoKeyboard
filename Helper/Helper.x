#import "../Shared/JBShared.h"
#import <objc/runtime.h>

// 季伯键盘 SpringBoard 小助手：只干两件事——
// 1) 监听通知，提取验证码/取件码/取餐码写 codes.json
// 2) 记录前台 App bundle id 写 foreground.json（草稿按 App 分开存）
// 不建任何窗口、不改任何界面，全部 @try 包裹，绝不拖垮 SpringBoard。

static NSString *gLastForeground = nil;
static BOOL gLoggedForegroundFail = NO;

#pragma mark - 验证码提取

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
        [all addObject:@{@"title": title ?: @"",
                         @"message": message ?: @"",
                         @"section": section ?: @"",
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

static void JBForegroundTick(void) {
    @try {
        if (!JBBoolPref(@"enabled", YES)) return;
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

%ctor {
    JBHelperServeStart();   // 键盘/设置页会用带载荷通知来要数据
    @autoreleasepool {
        @try {
            JBLogForce(@"季伯键盘小助手加载 process=%@ sharedDir=%@ BBServer=%@",
                       NSProcessInfo.processInfo.processName, JBSharedDir(),
                       NSClassFromString(@"BBServer") ? @"有" : @"无（验证码提取不可用）");
            if (NSClassFromString(@"BBServer")) {
                %init;
            }
            dispatch_async(dispatch_get_main_queue(), ^{
                [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES
                                                  block:^(NSTimer *t) { JBForegroundTick(); }];
                JBForegroundTick();
            });
        } @catch (id e) {
            JBLogForce(@"小助手初始化异常: %@", e);
        }
    }
}
