#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 手写涂鸦画布：笔画存数组，支持颜色/撤销/清空/导出图片。
@interface JBDoodleView : UIView
@property (nonatomic, strong) UIColor *strokeColor;
@property (nonatomic, assign) CGFloat lineWidth;
- (void)clearAll;
- (void)undoStroke;
- (BOOL)hasStrokes;
- (nullable UIImage *)exportImage;
@end

NS_ASSUME_NONNULL_END
