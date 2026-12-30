#import "DebugOverlayView.h"
#import "RoiConfig.h"
#import "PiPRenderer.h"
#import <math.h>

static const double kBaseW = 1224.0;
static const double kBaseH = 689.0;

typedef NS_ENUM(NSInteger, DragMode) {
    DragNone = 0,
    DragMove,       // 拖框体：改中心
    DragCorner,     // 拖四角：改取景宽
    DragRotateRoi,  // 拖旋转手柄：改斜框角度
};

@implementation DebugOverlayView {
    RoiConfig *_cfg;
    RoiConfig *_initialCfg;   // 进入调试时的快照，用于「取消」还原
    PiPRenderer *_renderer;
    DragMode _dragMode;
    NSInteger _cornerIndex;
    CGPoint _lastTouch;
    CGFloat _startAngle;
    CGFloat _startRoiAngle;
    CGFloat _startCornerDist;
    CGFloat _startSpecW;

    UISlider *_rotationSlider;
    UILabel *_rotationLabel;
}

- (instancetype)initWithFrame:(CGRect)frame config:(RoiConfig *)config renderer:(PiPRenderer *)renderer {
    if ((self = [super initWithFrame:frame])) {
        _cfg = [config copy] ?: [RoiConfig defaultConfig];
        _initialCfg = [_cfg copy];
        _renderer = renderer;
        self.backgroundColor = [UIColor clearColor];
        self.multipleTouchEnabled = NO;
        self.userInteractionEnabled = YES;
        [self buildToolbar];
    }
    return self;
}

/// 取景框四角（基准系）：TL, TR, BR, BL
- (CGPoint *)baseCorners {
    double ux = cos(_cfg.angle), uy = sin(_cfg.angle);
    double vx = -uy, vy = ux;
    double au = _cfg.specW / 2.0;
    double av = _cfg.specW * 9.0 / 16.0 / 2.0;
    static CGPoint p[4];
    p[0] = CGPointMake(_cfg.cx - ux*au - vx*av, _cfg.cy - uy*au - vy*av); // TL
    p[1] = CGPointMake(_cfg.cx + ux*au - vx*av, _cfg.cy + uy*au - vy*av); // TR
    p[2] = CGPointMake(_cfg.cx + ux*au + vx*av, _cfg.cy + uy*au + vy*av); // BR
    p[3] = CGPointMake(_cfg.cx - ux*au + vx*av, _cfg.cy - uy*au + vy*av); // BL
    return p;
}

/// 屏幕系四角 + 旋转手柄位置
- (void)screenCorners:(CGPoint *)sp rotateHandle:(CGPoint *)rh {
    CGPoint *bp = [self baseCorners];
    for (int i = 0; i < 4; i++) sp[i] = [_renderer screenPointFromBasePoint:bp[i]];
    CGPoint midTop = CGPointMake((sp[0].x + sp[1].x)/2.0, (sp[0].y + sp[1].y)/2.0);
    CGPoint sv = CGPointMake(sp[3].x - sp[0].x, sp[3].y - sp[0].y); // TL→BL
    double len = hypot(sv.x, sv.y);
    if (len > 1e-6) {
        *rh = CGPointMake(midTop.x - sv.x/len * 44.0, midTop.y - sv.y/len * 44.0);
    } else {
        *rh = midTop;
    }
}

- (void)buildToolbar {
    CGFloat w = self.bounds.size.width, h = self.bounds.size.height;
    CGFloat barH = 148.0;
    UIView *bar = [[UIView alloc] initWithFrame:CGRectMake(0, h - barH, w, barH)];
    bar.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.82];
    bar.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleTopMargin;
    [self addSubview:bar];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(14, 8, w - 28, 22)];
    title.text = @"取景调试：拖动框/四角/旋转手柄，调全屏角度";
    title.textColor = [UIColor whiteColor];
    title.font = [UIFont systemFontOfSize:13];
    [bar addSubview:title];

    CGFloat deg = _cfg.fullscreenRotation * 180.0 / M_PI;
    _rotationLabel = [[UILabel alloc] initWithFrame:CGRectMake(14, 36, 140, 20)];
    _rotationLabel.text = [NSString stringWithFormat:@"全屏旋转 %.0f°", deg];
    _rotationLabel.textColor = [UIColor cyanColor];
    _rotationLabel.font = [UIFont systemFontOfSize:13];
    [bar addSubview:_rotationLabel];

    _rotationSlider = [[UISlider alloc] initWithFrame:CGRectMake(14, 60, w - 28, 30)];
    _rotationSlider.minimumValue = 0;
    _rotationSlider.maximumValue = 360;
    _rotationSlider.value = deg;
    [_rotationSlider addTarget:self action:@selector(onRotationChanged:)
              forControlEvents:UIControlEventValueChanged];
    [bar addSubview:_rotationSlider];

    CGFloat btnW = (w - 56.0) / 3.0;
    NSArray *titles = @[@"保存并关闭", @"恢复默认", @"取消"];
    NSArray *actions = @[@"onSave", @"onReset", @"onCancel"];
    for (int i = 0; i < 3; i++) {
        UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
        b.frame = CGRectMake(14 + i*(btnW + 14), 100, btnW, 36);
        [b setTitle:titles[i] forState:UIControlStateNormal];
        b.backgroundColor = (i == 0) ? [UIColor colorWithRed:0.1 green:0.6 blue:0.95 alpha:1]
                                     : [UIColor colorWithWhite:0.25 alpha:1];
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.layer.cornerRadius = 6;
        b.clipsToBounds = YES;
        [b addTarget:self action:NSSelectorFromString(actions[i]) forControlEvents:UIControlEventTouchUpInside];
        [bar addSubview:b];
    }
}

- (void)onRotationChanged:(UISlider *)s {
    _cfg.fullscreenRotation = s.value * M_PI / 180.0;
    _rotationLabel.text = [NSString stringWithFormat:@"全屏旋转 %.0f°", s.value];
    [_renderer setRoiConfig:_cfg];
    [self setNeedsDisplay];
}

- (void)onSave {
    [_cfg saveToDefaults];
    if (self.onFinish) self.onFinish();
}

- (void)onReset {
    _cfg = [RoiConfig defaultConfig];
    _rotationSlider.value = _cfg.fullscreenRotation * 180.0 / M_PI;
    _rotationLabel.text = [NSString stringWithFormat:@"全屏旋转 %.0f°", _rotationSlider.value];
    [_renderer setRoiConfig:_cfg];
    [self setNeedsDisplay];
}

- (void)onCancel {
    [_renderer setRoiConfig:_initialCfg];
    if (self.onFinish) self.onFinish();
}

#pragma mark - 绘制

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;

    CGPoint sp[4]; CGPoint rh;
    [self screenCorners:sp rotateHandle:&rh];

    // 框外半透明压暗（奇偶填充）
    CGContextSaveGState(ctx);
    CGContextBeginPath(ctx);
    CGContextAddRect(ctx, self.bounds);
    CGContextMoveToPoint(ctx, sp[0].x, sp[0].y);
    for (int i = 1; i < 4; i++) CGContextAddLineToPoint(ctx, sp[i].x, sp[i].y);
    CGContextClosePath(ctx);
    CGContextSetFillColorWithColor(ctx, [[UIColor blackColor] colorWithAlphaComponent:0.45].CGColor);
    CGContextEOFillPath(ctx);
    CGContextRestoreGState(ctx);

    // 取景框边
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, sp[0].x, sp[0].y);
    for (int i = 1; i < 4; i++) CGContextAddLineToPoint(ctx, sp[i].x, sp[i].y);
    CGContextClosePath(ctx);
    CGContextSetStrokeColorWithColor(ctx, [UIColor colorWithRed:1 green:0.62 blue:0.1 alpha:1].CGColor);
    CGContextSetLineWidth(ctx, 2.0);
    CGContextStrokePath(ctx);

    // 顶边中点 → 旋转手柄连线
    CGPoint midTop = CGPointMake((sp[0].x + sp[1].x)/2.0, (sp[0].y + sp[1].y)/2.0);
    CGContextBeginPath(ctx);
    CGContextMoveToPoint(ctx, midTop.x, midTop.y);
    CGContextAddLineToPoint(ctx, rh.x, rh.y);
    CGContextSetStrokeColorWithColor(ctx, [UIColor cyanColor].CGColor);
    CGContextSetLineWidth(ctx, 2.0);
    CGContextStrokePath(ctx);

    // 四角手柄
    for (int i = 0; i < 4; i++) {
        CGRect r = CGRectMake(sp[i].x - 8, sp[i].y - 8, 16, 16);
        CGContextSetFillColorWithColor(ctx, [UIColor whiteColor].CGColor);
        CGContextFillRect(ctx, r);
        CGContextSetStrokeColorWithColor(ctx, [UIColor blackColor].CGColor);
        CGContextSetLineWidth(ctx, 1);
        CGContextStrokeRect(ctx, r);
    }
    // 旋转手柄
    CGRect rr = CGRectMake(rh.x - 11, rh.y - 11, 22, 22);
    CGContextSetFillColorWithColor(ctx, [UIColor cyanColor].CGColor);
    CGContextFillEllipseInRect(ctx, rr);
    CGContextSetStrokeColorWithColor(ctx, [UIColor whiteColor].CGColor);
    CGContextSetLineWidth(ctx, 2);
    CGContextStrokeEllipseInRect(ctx, rr);

    // 参数提示
    NSString *info = [NSString stringWithFormat:@"中心(%.0f,%.0f)  斜框%.1f°  宽%.0f  全屏%.0f°",
                      _cfg.cx, _cfg.cy, _cfg.angle*180.0/M_PI, _cfg.specW,
                      _cfg.fullscreenRotation*180.0/M_PI];
    [[UIColor whiteColor] setFill];
    [info drawAtPoint:CGPointMake(14, 34) withAttributes:@{
        NSFontAttributeName: [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium],
        NSForegroundColorAttributeName: [UIColor whiteColor]
    }];
}

#pragma mark - 触摸交互

static inline double dist(CGPoint a, CGPoint b) { return hypot(a.x - b.x, a.y - b.y); }

- (BOOL)pointInQuad:(CGPoint)p quad:(CGPoint *)q {
    // 凸四边形半平面判定
    int sign = 0;
    for (int i = 0; i < 4; i++) {
        CGPoint a = q[i], b = q[(i+1)%4];
        double cross = (b.x - a.x)*(p.y - a.y) - (b.y - a.y)*(p.x - a.x);
        if (fabs(cross) < 1e-6) continue;
        int s = (cross > 0) ? 1 : -1;
        if (sign == 0) sign = s;
        else if (s != sign) return NO;
    }
    return YES;
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [[touches anyObject] locationInView:self];
    CGPoint sp[4]; CGPoint rh;
    [self screenCorners:sp rotateHandle:&rh];
    _lastTouch = p;

    if (dist(p, rh) <= 28) {
        _dragMode = DragRotateRoi;
        CGPoint ctr = [_renderer screenPointFromBasePoint:CGPointMake(_cfg.cx, _cfg.cy)];
        _startAngle = atan2(p.y - ctr.y, p.x - ctr.x);
        _startRoiAngle = _cfg.angle;
        return;
    }
    for (int i = 0; i < 4; i++) {
        if (dist(p, sp[i]) <= 24) {
            _dragMode = DragCorner;
            _cornerIndex = i;
            CGPoint ctr = [_renderer screenPointFromBasePoint:CGPointMake(_cfg.cx, _cfg.cy)];
            _startCornerDist = MAX(dist(p, ctr), 1.0);
            _startSpecW = _cfg.specW;
            return;
        }
    }
    if ([self pointInQuad:p quad:sp]) {
        _dragMode = DragMove;
        return;
    }
    _dragMode = DragNone;
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    CGPoint p = [[touches anyObject] locationInView:self];
    if (_dragMode == DragNone) return;

    if (_dragMode == DragRotateRoi) {
        CGPoint ctr = [_renderer screenPointFromBasePoint:CGPointMake(_cfg.cx, _cfg.cy)];
        double a = atan2(p.y - ctr.y, p.x - ctr.x);
        _cfg.angle = _startRoiAngle + (a - _startAngle);
    } else if (_dragMode == DragCorner) {
        CGPoint ctr = [_renderer screenPointFromBasePoint:CGPointMake(_cfg.cx, _cfg.cy)];
        double ratio = dist(p, ctr) / _startCornerDist;
        _cfg.specW = MIN(MAX(_startSpecW * ratio, 40.0), kBaseW * 0.9);
    } else if (_dragMode == DragMove) {
        CGPoint b0 = [_renderer basePointFromScreenPoint:_lastTouch];
        CGPoint b1 = [_renderer basePointFromScreenPoint:p];
        _cfg.cx = MIN(MAX(_cfg.cx + (b1.x - b0.x), 0.0), kBaseW);
        _cfg.cy = MIN(MAX(_cfg.cy + (b1.y - b0.y), 0.0), kBaseH);
    }
    _lastTouch = p;
    [_renderer setRoiConfig:_cfg];
    [self setNeedsDisplay];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragMode = DragNone;
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    _dragMode = DragNone;
}

@end
