#import "JBPet.h"
#import "JBShared.h"

// 季伯小宠物：矢量画的一批小动物，全部用 UIBezierPath 画，
// 不依赖图片资源，也不用 CGPathAddRoundedRect 这种半径越界会被断言卡住的调用。
// kind 为空/未知时退回第一个（小外星人）。
NSArray<NSArray<NSString *> *> *JBPetTable(void) {
    // id, 中文名, 备注
    return @[@[@"alien",   @"小外星人", @"季伯默认"],
             @[@"cat",     @"小猫",     @"橘猫"],
             @[@"dog",     @"小狗",     @"柴犬"],
             @[@"rabbit",  @"小兔",     @"白兔"],
             @[@"panda",   @"熊猫",     @"黑白"],
             @[@"dino",    @"小恐龙",   @"绿龙"],
             @[@"penguin", @"企鹅",     @"蓝白"],
             @[@"chick",   @"小鸡",     @"黄鸡"],
             @[@"wukong",  @"齐天大圣", @"金箍猴王"],
             @[@"fox",     @"灵狐者",   @"银紫九尾"],
             @[@"robot",   @"霸天虎",   @"银蓝机甲"]];
}

NSString *JBPetKind(void) {
    NSString *k = JBStringPref(@"petKind");
    if (!k.length) return @"alien";
    for (NSArray<NSString *> *row in JBPetTable()) if ([row[0] isEqualToString:k]) return k;
    return @"alien";
}

NSString *JBPetName(NSString *kind) {
    for (NSArray<NSString *> *row in JBPetTable()) if ([row[0] isEqualToString:kind]) return row[1];
    return @"小外星人";
}

static void JBPetEyes(CGFloat lx, CGFloat rx, CGFloat y, CGFloat w, CGFloat h) {
    [[UIColor colorWithWhite:0.10 alpha:1] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(lx, y, w, h)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(rx, y, w, h)] fill];
    [[UIColor colorWithWhite:1 alpha:0.95] setFill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(lx + 1.4, y + 1.2, w * 0.40, h * 0.34)] fill];
    [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(rx + 1.4, y + 1.2, w * 0.40, h * 0.34)] fill];
}

UIImage *JBPetImage(NSString *kind, BOOL excited) {
    if (!kind.length) kind = @"alien";
    CGFloat s = 32.0;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(s, s)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        (void)ctx;
        // 兴奋时统一加两坨腮红 + 张嘴，动物本色不变
        UIColor *blush = [UIColor colorWithRed:1.0 green:0.45 blue:0.45 alpha:excited ? 0.85 : 0.0];
        void (^blushBlock)(void) = ^{
            if (!excited) return;
            [blush setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(4, 20, 6, 4)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(22, 20, 6, 4)] fill];
        };
        void (^openMouth)(CGRect) = ^(CGRect f) {
            [[UIColor colorWithRed:0.55 green:0.22 blue:0.20 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:f] fill];
        };
        void (^smile)(CGPoint, CGPoint) = ^(CGPoint a, CGPoint b) {
            UIBezierPath *m = [UIBezierPath bezierPath];
            [m moveToPoint:a];
            [m addQuadCurveToPoint:b controlPoint:CGPointMake((a.x + b.x) / 2.0, a.y + 2.6)];
            m.lineWidth = 1.7;
            m.lineCapStyle = kCGLineCapRound;
            [[UIColor colorWithWhite:0.25 alpha:1] setStroke];
            [m stroke];
        };

        if ([kind isEqualToString:@"cat"]) {
            // 橘猫：尖耳朵 + 圆脸 + 胡须
            UIColor *fur = [UIColor colorWithRed:0.98 green:0.66 blue:0.30 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.85 green:0.47 blue:0.18 alpha:1];
            [deep setFill];
            UIBezierPath *earL = [UIBezierPath bezierPath];
            [earL moveToPoint:CGPointMake(5, 10)]; [earL addLineToPoint:CGPointMake(9, 2)];
            [earL addLineToPoint:CGPointMake(13, 9)]; [earL closePath]; [earL fill];
            UIBezierPath *earR = [UIBezierPath bezierPath];
            [earR moveToPoint:CGPointMake(19, 9)]; [earR addLineToPoint:CGPointMake(23, 2)];
            [earR addLineToPoint:CGPointMake(27, 10)]; [earR closePath]; [earR fill];
            [fur setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 7, 26, 23)] fill];
            JBPetEyes(9, 17, 14, 6, 7);
            // 三角鼻 + 嘴
            [deep setFill];
            UIBezierPath *nose = [UIBezierPath bezierPath];
            [nose moveToPoint:CGPointMake(14, 21)]; [nose addLineToPoint:CGPointMake(18, 21)];
            [nose addLineToPoint:CGPointMake(16, 23.5)]; [nose closePath]; [nose fill];
            if (excited) openMouth(CGRectMake(13, 24, 6, 4));
            else smile(CGPointMake(5, 17), CGPointMake(27, 17));
        } else if ([kind isEqualToString:@"dog"]) {
            // 柴犬：垂耳 + 方脸 + 黑鼻 + 舌头
            UIColor *fur = [UIColor colorWithRed:0.90 green:0.72 blue:0.45 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.62 green:0.44 blue:0.24 alpha:1];
            [deep setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 8, 8, 17)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(23, 8, 8, 17)] fill];
            [fur setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(5, 6, 22, 24)] fill];
            JBPetEyes(9, 17, 13, 6, 7);
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13.5, 21, 5, 4)] fill];
            if (excited) {
                openMouth(CGRectMake(13.5, 25, 5, 4));
                [[UIColor colorWithRed:1 green:0.55 blue:0.6 alpha:1] setFill];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(14.5, 26.5, 3, 3)] fill];
            } else smile(CGPointMake(13, 25.5), CGPointMake(19, 25.5));
        } else if ([kind isEqualToString:@"rabbit"]) {
            // 白兔：长耳朵 + 粉内耳
            UIColor *fur = [UIColor colorWithWhite:0.97 alpha:1];
            [fur setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(8, 0, 6, 16)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(18, 0, 6, 16)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(4, 8, 24, 23)] fill];
            [[UIColor colorWithRed:1 green:0.72 blue:0.78 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(9.5, 2.5, 3, 10)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(19.5, 2.5, 3, 10)] fill];
            JBPetEyes(9, 17, 15, 6, 7);
            [[UIColor colorWithRed:1 green:0.62 blue:0.68 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(14, 22, 4, 3)] fill];
            if (excited) openMouth(CGRectMake(13.5, 25, 5, 3.5));
            else smile(CGPointMake(14, 26), CGPointMake(18, 26));
        } else if ([kind isEqualToString:@"panda"]) {
            // 熊猫：白脸 + 黑耳 + 黑眼圈
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(1, 2, 9, 9)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(22, 2, 9, 9)] fill];
            [[UIColor colorWithWhite:1 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 6, 26, 24)] fill];
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(7, 12, 8, 10)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(17, 12, 8, 10)] fill];
            JBPetEyes(9, 19, 14, 4.5, 5.5);
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13.5, 22, 5, 3.5)] fill];
            if (excited) openMouth(CGRectMake(13.5, 25.5, 5, 3.5));
            else smile(CGPointMake(13.5, 26.5), CGPointMake(18.5, 26.5));
        } else if ([kind isEqualToString:@"dino"]) {
            // 小恐龙：绿脸 + 头顶小刺 + 牙
            UIColor *skin = [UIColor colorWithRed:0.44 green:0.82 blue:0.42 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.20 green:0.55 blue:0.24 alpha:1];
            [deep setFill];
            for (NSInteger i = 0; i < 4; i++) {
                CGFloat x0 = 6 + i * 6;
                UIBezierPath *spike = [UIBezierPath bezierPath];
                [spike moveToPoint:CGPointMake(x0, 8)];
                [spike addLineToPoint:CGPointMake(x0 + 3, 2)];
                [spike addLineToPoint:CGPointMake(x0 + 6, 8)];
                [spike closePath]; [spike fill];
            }
            [skin setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(2, 7, 28, 23)] fill];
            JBPetEyes(9, 17, 13, 6, 7);
            [[UIColor colorWithWhite:0.12 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13, 22, 6, 3)] fill];
            [[UIColor colorWithWhite:1 alpha:1] setFill];
            [[UIBezierPath bezierPathWithRect:CGRectMake(13.5, 24, 5, 2)] fill];
        } else if ([kind isEqualToString:@"penguin"]) {
            // 企鹅：深蓝头 + 白肚 + 橙嘴
            UIColor *deep = [UIColor colorWithRed:0.18 green:0.26 blue:0.45 alpha:1];
            [deep setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 4, 26, 26)] fill];
            [[UIColor colorWithWhite:1 alpha:1.0] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(8, 15, 16, 15)] fill];
            [[UIColor colorWithRed:1 green:0.63 blue:0.18 alpha:1] setFill];
            UIBezierPath *beak = [UIBezierPath bezierPath];
            [beak moveToPoint:CGPointMake(13, 19)]; [beak addLineToPoint:CGPointMake(19, 19)];
            [beak addLineToPoint:CGPointMake(16, 24)]; [beak closePath]; [beak fill];
            JBPetEyes(9, 17, 10, 5.5, 6.5);
        } else if ([kind isEqualToString:@"chick"]) {
            // 小鸡：黄圆身 + 橙嘴 + 呆毛
            UIColor *skin = [UIColor colorWithRed:1 green:0.85 blue:0.30 alpha:1];
            UIColor *deep = [UIColor colorWithRed:0.95 green:0.60 blue:0.10 alpha:1];
            [deep setFill];
            UIBezierPath *tuft = [UIBezierPath bezierPath];
            [tuft moveToPoint:CGPointMake(14, 6)]; [tuft addQuadCurveToPoint:CGPointMake(19, 4)
                controlPoint:CGPointMake(18, 6)]; [tuft addLineToPoint:CGPointMake(16, 7)];
            [tuft closePath]; [tuft fill];
            [skin setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(3, 5, 26, 25)] fill];
            JBPetEyes(9, 17, 13, 5.5, 6.5);
            [deep setFill];
            UIBezierPath *beak = [UIBezierPath bezierPath];
            [beak moveToPoint:CGPointMake(13, 21)]; [beak addLineToPoint:CGPointMake(19, 21)];
            [beak addLineToPoint:CGPointMake(16, 26)]; [beak closePath]; [beak fill];
        } else if ([kind isEqualToString:@"robot"]) {
            // 霸天虎：银蓝机甲头 + 头顶双角 + 红色眼罩 + 深色口甲
            UIColor *steel = [UIColor colorWithRed:0.70 green:0.74 blue:0.82 alpha:1];
            UIColor *navy  = [UIColor colorWithRed:0.15 green:0.18 blue:0.29 alpha:1];
            UIColor *red   = [UIColor colorWithRed:0.88 green:0.13 blue:0.15 alpha:1];
            // 头顶双角
            [steel setFill];
            UIBezierPath *hornL = [UIBezierPath bezierPath];
            [hornL moveToPoint:CGPointMake(6, 11)]; [hornL addLineToPoint:CGPointMake(3.5, 1)];
            [hornL addLineToPoint:CGPointMake(11, 8)]; [hornL closePath]; [hornL fill];
            UIBezierPath *hornR = [UIBezierPath bezierPath];
            [hornR moveToPoint:CGPointMake(26, 11)]; [hornR addLineToPoint:CGPointMake(28.5, 1)];
            [hornR addLineToPoint:CGPointMake(21, 8)]; [hornR closePath]; [hornR fill];
            // 机甲头（方一点，带切角）
            UIBezierPath *head = [UIBezierPath bezierPath];
            [head moveToPoint:CGPointMake(6, 9)];
            [head addLineToPoint:CGPointMake(26, 9)];
            [head addLineToPoint:CGPointMake(28, 17)];
            [head addLineToPoint:CGPointMake(23, 28)];
            [head addLineToPoint:CGPointMake(9, 28)];
            [head addLineToPoint:CGPointMake(4, 17)];
            [head closePath];
            [steel setFill]; [head fill];
            // 面甲底（深蓝）
            [navy setFill];
            UIBezierPath *mask = [UIBezierPath bezierPath];
            [mask moveToPoint:CGPointMake(8, 19)];
            [mask addLineToPoint:CGPointMake(24, 19)];
            [mask addLineToPoint:CGPointMake(21, 27)];
            [mask addLineToPoint:CGPointMake(11, 27)];
            [mask closePath];
            [mask fill];
            // 红色眼罩（一条，兴奋时更亮更宽）
            [red setFill];
            CGFloat eyeH = excited ? 4.6 : 3.6;
            UIBezierPath *visor = [UIBezierPath bezierPath];
            [visor moveToPoint:CGPointMake(7.5, 13)];
            [visor addLineToPoint:CGPointMake(24.5, 13)];
            [visor addLineToPoint:CGPointMake(23, 13 + eyeH)];
            [visor addLineToPoint:CGPointMake(9, 13 + eyeH)];
            [visor closePath];
            [visor fill];
            // 口甲格栅（两道浅缝）
            [[UIColor colorWithWhite:0.55 alpha:0.85] setFill];
            [[UIBezierPath bezierPathWithRect:CGRectMake(12.5, 21.2, 7, 1.0)] fill];
            [[UIBezierPath bezierPathWithRect:CGRectMake(12.5, 23.4, 7, 1.0)] fill];
            // 头顶一点能量灯
            [[UIColor colorWithRed:0.35 green:0.75 blue:1.00 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(15.0, 9.6, 2.6, 2.6)] fill];
        } else if ([kind isEqualToString:@"fox"]) {
            // 灵狐者：银白狐首 + 尖立耳（内耳紫光）+ 额前灵纹 + 一点狐火
            UIColor *silver = [UIColor colorWithRed:0.93 green:0.94 blue:0.98 alpha:1];
            UIColor *violet = [UIColor colorWithRed:0.52 green:0.36 blue:0.92 alpha:1];
            UIColor *glow   = [UIColor colorWithRed:0.72 green:0.58 blue:1.00 alpha:1];
            // 尖耳（外耳银白、内耳紫）
            [silver setFill];
            UIBezierPath *earL = [UIBezierPath bezierPath];
            [earL moveToPoint:CGPointMake(5, 12)]; [earL addLineToPoint:CGPointMake(8.5, 1.5)];
            [earL addLineToPoint:CGPointMake(13.5, 9)]; [earL closePath]; [earL fill];
            UIBezierPath *earR = [UIBezierPath bezierPath];
            [earR moveToPoint:CGPointMake(18.5, 9)]; [earR addLineToPoint:CGPointMake(23.5, 1.5)];
            [earR addLineToPoint:CGPointMake(27, 12)]; [earR closePath]; [earR fill];
            [violet setFill];
            UIBezierPath *inL = [UIBezierPath bezierPath];
            [inL moveToPoint:CGPointMake(7.6, 10)]; [inL addLineToPoint:CGPointMake(9.2, 4.5)];
            [inL addLineToPoint:CGPointMake(11.6, 9)]; [inL closePath]; [inL fill];
            UIBezierPath *inR = [UIBezierPath bezierPath];
            [inR moveToPoint:CGPointMake(20.4, 9)]; [inR addLineToPoint:CGPointMake(22.8, 4.5)];
            [inR addLineToPoint:CGPointMake(24.4, 10)]; [inR closePath]; [inR fill];
            // 狐首（下尖的瓜子脸）
            [silver setFill];
            UIBezierPath *head = [UIBezierPath bezierPath];
            [head moveToPoint:CGPointMake(4, 12)];
            [head addCurveToPoint:CGPointMake(16, 29) controlPoint1:CGPointMake(3, 22)
                              controlPoint2:CGPointMake(9, 28)];
            [head addCurveToPoint:CGPointMake(28, 12) controlPoint1:CGPointMake(23, 28)
                              controlPoint2:CGPointMake(29, 22)];
            [head addQuadCurveToPoint:CGPointMake(4, 12) controlPoint:CGPointMake(16, 5)];
            [head closePath]; [head fill];
            // 额前灵印（紫菱形宝石，不用十字形——那个一眼像医疗标志）
            [violet setFill];
            UIBezierPath *gem = [UIBezierPath bezierPath];
            [gem moveToPoint:CGPointMake(16, 5.2)];
            [gem addLineToPoint:CGPointMake(18.8, 8.2)];
            [gem addLineToPoint:CGPointMake(16, 11.2)];
            [gem addLineToPoint:CGPointMake(13.2, 8.2)];
            [gem closePath];
            [gem fill];
            [[UIColor colorWithWhite:1 alpha:0.75] setFill];
            UIBezierPath *shine = [UIBezierPath bezierPath];
            [shine moveToPoint:CGPointMake(16, 6.2)];
            [shine addLineToPoint:CGPointMake(17.4, 8.0)];
            [shine addLineToPoint:CGPointMake(16, 9.4)];
            [shine closePath];
            [shine fill];
            JBPetEyes(10, 17.6, 13.5, 5.0, 5.6);
            [[UIColor colorWithWhite:0.25 alpha:1] setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(14.6, 21, 2.8, 2.2)] fill];  // 鼻头
            smile(CGPointMake(13.4, 24.2), CGPointMake(18.6, 24.2));
            // 头顶一点狐火（兴奋时更亮）
            [glow setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(27, 2.5, 3.4, 3.4)] fill];
            if (excited) {
                [[UIColor colorWithRed:0.72 green:0.58 blue:1.00 alpha:0.45] setFill];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(25.6, 1.1, 6.2, 6.2)] fill];
                [glow setFill];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(27, 2.5, 3.4, 3.4)] fill];
            }
        } else if ([kind isEqualToString:@"wukong"]) {
            // 齐天大圣：棕毛猴脸 + 金色紧箍 + 额前金珠 + 红披巾
            UIColor *fur  = [UIColor colorWithRed:0.93 green:0.74 blue:0.47 alpha:1];
            UIColor *gold = [UIColor colorWithRed:1.00 green:0.80 blue:0.24 alpha:1];
            [fur setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(1.0, 10, 8, 9)] fill];    // 左耳
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(23.0, 10, 8, 9)] fill];   // 右耳
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(4, 5, 24, 23)] fill];     // 头
            [[UIColor colorWithRed:0.99 green:0.87 blue:0.68 alpha:1] setFill];          // 脸盘
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(7.5, 12, 17, 14)] fill];
            // 紧箍：额前一道金带 + 正中一颗金珠
            [gold setStroke];
            UIBezierPath *band = [UIBezierPath bezierPath];
            [band moveToPoint:CGPointMake(4.5, 11.5)];
            [band addQuadCurveToPoint:CGPointMake(27.5, 11.5) controlPoint:CGPointMake(16, 4.5)];
            band.lineWidth = 2.6;
            band.lineCapStyle = kCGLineCapRound;
            [band stroke];
            [gold setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13.4, 3.2, 5.2, 5.2)] fill];
            JBPetEyes(9, 17, 15, 5.2, 6);
            smile(CGPointMake(13, 22), CGPointMake(19, 22));
            // 红披巾
            [[UIColor colorWithRed:0.86 green:0.20 blue:0.22 alpha:1] setFill];
            UIBezierPath *cape = [UIBezierPath bezierPath];
            [cape moveToPoint:CGPointMake(8, 26)];
            [cape addQuadCurveToPoint:CGPointMake(24, 26) controlPoint:CGPointMake(16, 31.5)];
            [cape addLineToPoint:CGPointMake(16, 26)];
            [cape closePath];
            [cape fill];
        } else {
            // 小外星人（季伯默认）：绿脑袋 + 触角 + 大眼
            UIColor *skin = excited ? [UIColor colorWithRed:0.98 green:0.62 blue:0.28 alpha:1]
                                    : [UIColor colorWithRed:0.40 green:0.86 blue:0.52 alpha:1];
            UIColor *deep = excited ? [UIColor colorWithRed:0.72 green:0.36 blue:0.10 alpha:1]
                                    : [UIColor colorWithRed:0.18 green:0.55 blue:0.28 alpha:1];
            [deep setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(5, 1, 7, 7)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(20, 1, 7, 7)] fill];
            [skin setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(2, 5, 28, 25)] fill];
            JBPetEyes(9, 17, 12, 6, 8);
            [deep setFill];
            if (excited) [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13, 22, 6, 5)] fill];
            else {
                UIBezierPath *mouth = [UIBezierPath bezierPath];
                [mouth moveToPoint:CGPointMake(13.5, 24)];
                [mouth addQuadCurveToPoint:CGPointMake(18.5, 24) controlPoint:CGPointMake(16, 26.5)];
                mouth.lineWidth = 1.8;
                mouth.lineCapStyle = kCGLineCapRound;
                [deep setStroke];
                [mouth stroke];
            }
        }
        blushBlock();
    }];
}

