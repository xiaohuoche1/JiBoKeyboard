#import "JBDoodleView.h"

@interface JBDoodleView ()
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *strokes; // {path,color,width}
@property (nonatomic, strong, nullable) UIBezierPath *currentPath;
@end

@implementation JBDoodleView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _strokes = [NSMutableArray array];
        _strokeColor = [UIColor colorWithRed:0.43 green:0.36 blue:1.0 alpha:1];
        _lineWidth = 5.0;
        self.backgroundColor = [UIColor whiteColor];
        self.layer.cornerRadius = 12;
        self.layer.masksToBounds = YES;
        self.layer.borderWidth = 1;
        self.layer.borderColor = [UIColor colorWithWhite:0.85 alpha:1].CGColor;
    }
    return self;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [touches.anyObject locationInView:self];
    self.currentPath = [UIBezierPath bezierPath];
    self.currentPath.lineWidth = self.lineWidth;
    self.currentPath.lineCapStyle = kCGLineCapRound;
    self.currentPath.lineJoinStyle = kCGLineJoinRound;
    [self.currentPath moveToPoint:p];
    // 点一下也留一个点
    [self.currentPath addLineToPoint:CGPointMake(p.x + 0.1, p.y + 0.1)];
    [self setNeedsDisplay];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (!self.currentPath) return;
    [self.currentPath addLineToPoint:[touches.anyObject locationInView:self]];
    [self setNeedsDisplay];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.currentPath) {
        [self.strokes addObject:@{@"path": self.currentPath,
                                   @"color": self.strokeColor ?: [UIColor blackColor],
                                   @"width": @(self.lineWidth)}];
        self.currentPath = nil;
        [self setNeedsDisplay];
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    self.currentPath = nil;
    [self setNeedsDisplay];
}

- (void)drawRect:(CGRect)rect {
    [super drawRect:rect];
    for (NSDictionary *s in self.strokes) {
        [(UIColor *)s[@"color"] setStroke];
        UIBezierPath *p = s[@"path"];
        p.lineWidth = [s[@"width"] doubleValue];
        [p stroke];
    }
    if (self.currentPath) {
        [self.strokeColor setStroke];
        [self.currentPath stroke];
    }
}

- (void)clearAll {
    [self.strokes removeAllObjects];
    self.currentPath = nil;
    [self setNeedsDisplay];
}

- (void)undoStroke {
    if (self.strokes.count) [self.strokes removeLastObject];
    [self setNeedsDisplay];
}

- (BOOL)hasStrokes {
    return self.strokes.count > 0;
}

- (UIImage *)exportImage {
    if (!self.hasStrokes) return nil;
    CGSize size = CGSizeMake(MAX(self.bounds.size.width, 300), MAX(self.bounds.size.height, 200));
    UIGraphicsBeginImageContextWithOptions(size, YES, 2.0);
    [[UIColor whiteColor] setFill];
    UIRectFill(CGRectMake(0, 0, size.width, size.height));
    CGFloat sx = size.width / MAX(self.bounds.size.width, 1);
    CGFloat sy = size.height / MAX(self.bounds.size.height, 1);
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    CGContextScaleCTM(ctx, sx, sy);
    for (NSDictionary *s in self.strokes) {
        [(UIColor *)s[@"color"] setStroke];
        UIBezierPath *p = s[@"path"];
        p.lineWidth = [s[@"width"] doubleValue];
        [p stroke];
    }
    UIImage *img = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return img;
}

@end
