#import <UIKit/UIKit.h>

/// 季伯小宠物：一批矢量画的小动物（不依赖图片资源，也不用
/// CGPathAddRoundedRect 这种半径越界会被断言卡住的调用）。
/// Tweak 里画工具条头像，设置页里画选择列表的缩略图，两边共用一份。

/// 每行：id / 中文名 / 备注
NSArray<NSArray<NSString *> *> *JBPetTable(void);
/// 当前偏好的宠物 id（没设过/非法值返回 @"alien"）
NSString *JBPetKind(void);
/// id 对应的中文名
NSString *JBPetName(NSString *kind);
/// 32×32 头像，excited = 连击时的兴奋脸（腮红 + 张嘴）
UIImage *JBPetImage(NSString *kind, BOOL excited);
