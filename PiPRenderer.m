#import "PiPRenderer.h"
#import "RTSPLog.h"
#import "FrameComposer.h"
#import "RoiConfig.h"
#import <AVKit/AVKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>
#import <mach/mach_time.h>

// —— 私有 SEL 调用助手：用 IMP 强转，避免 performSelector 在 BOOL 参数上的类型错乱 ——
typedef struct __IOHIDEvent *TPHIDEventRef;
typedef struct __IOHIDEventSystemClient *TPHIDClientRef;

static BOOL TPCallNoArg(id target, NSString *name) {
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return NO;
    typedef void (*Fn)(id, SEL);
    Fn fn = (Fn)[target methodForSelector:sel];
    if (!fn) return NO;
    fn(target, sel);
    return YES;
}

static BOOL TPCallBoolArg(id target, NSString *name, BOOL arg) {
    SEL sel = NSSelectorFromString(name);
    if (![target respondsToSelector:sel]) return NO;
    typedef void (*Fn)(id, SEL, BOOL);
    Fn fn = (Fn)[target methodForSelector:sel];
    if (!fn) return NO;
    fn(target, sel, arg);
    return YES;
}

// 自动退后台候选私有方法，按可能性排序（名字带冒号的走 BOOL 参数版本）
static NSArray<NSString *> *TPSuspendSelectors(void) {
    static NSArray<NSString *> *arr;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        arr = @[@"suspend",
                @"_suspend",
                @"suspendReturningToLastApp:",
                @"_suspendReturningToLastApp:"];
    });
    return arr;
}

@interface PiPRenderer () <AVPictureInPictureControllerDelegate, AVPictureInPictureSampleBufferPlaybackDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) AVSampleBufferDisplayLayer *displayLayer;
// 2.0.0 全屏显示层：与 PiP 源层彻底隔离。PiP 源层(displayLayer)保持横屏不旋转；
// 本层独立旋转 90° 铺满竖屏。两帧都 enqueue 同一帧，互不干扰 —— 保证
// "App 内竖屏全屏 + 上滑后 PiP 横屏"必然成立，不依赖系统是否继承 layer.transform。
@property (nonatomic, strong) AVSampleBufferDisplayLayer *fullscreenLayer;
@property (nonatomic, strong) CALayer *fullscreenBackdrop;   // 不透明黑底，盖住下方横屏 PiP 源层，避免从全屏层黑边透出
@property (nonatomic, strong) AVPictureInPictureController *pipController;
@property (nonatomic, assign) CMTime lastPTS;
@property (nonatomic, assign) int pipTryCount;
@property (nonatomic, assign) BOOL isStarting;          // 防止重复 start 的状态锁
@property (nonatomic, assign) NSTimeInterval lastStartAttempt; // 上次尝试启动的时间（节流）
@property (nonatomic, assign) CVPixelBufferRef pendingPixelBuffer; // 未 ready 时暂存的最新一帧（含 IDR）
@property (nonatomic, assign) int pendingDropCount;
@property (nonatomic, assign) BOOL autoSuspendDone;   // 首次 PiP 起来后自动退后台只做一次
@property (nonatomic, weak) UIView *hostView;             // 承载视图（失败提示的落点）
@property (nonatomic, copy) NSString *suspendTrace;       // 退后台尝试轨迹，失败时上屏
@property (nonatomic, assign) BOOL hidTried;              // HID 兜底只做一次
@property (nonatomic, assign) BOOL hasRequestedPiPStart;      // 本实例只触发一次启动轮询（不能用类级 dispatch_once，换地址会重建实例）
@property (nonatomic, assign) NSInteger startRetryCount;       // failedToStart 后的自动重试计数
@property (nonatomic, assign) NSTimeInterval startCallTime;     // 本次 startPictureInPicture 的调用时刻
// 2.0.0：PiP 是否已经由系统 autoInline 起来过。全屏模式下打开时不许主动起窗，
// 但来电中断后恢复需要主动 ensure —— 用这个标志区分"首次打开(不起)"与"曾起过(可恢复)"。
@property (nonatomic, assign) BOOL pipEverActivated;
// 2.0.1：标记"本次 PiP 关闭是回前台主动关的（不是用户划掉×/来电）"。
// 用于让紧随其后的 didStop 绕过状态机的"用户关窗→exit(0)"裁决。
@property (nonatomic, assign) BOOL closingForForeground;

// 2.0.2：App 内全屏层缩放/平移状态。只作用于 fullscreenLayer，
// displayLayer（PiP 源层）分毫不动 —— 严格"只限 App 内，不影响悬浮窗"。
@property (nonatomic, assign) CGFloat zoomScale;        // 全屏层缩放倍率，1.0~5.0
@property (nonatomic, assign) CGPoint zoomPan;          // 全屏层平移（相对屏幕中心的屏幕坐标位移）
@property (nonatomic, assign) CGFloat pinchLastScale;   // 本次捏合上一次的累积 scale
@property (nonatomic, assign) CGPoint pinchLastCenter;  // 本次捏合上一次的双指中点（屏幕坐标）
@property (nonatomic, strong) UIPinchGestureRecognizer *zoomPinch;
@property (nonatomic, strong) UIPanGestureRecognizer *zoomPanG;
@property (nonatomic, strong) UITapGestureRecognizer *zoomResetTap;
// 2.0.3：不旋转的缩放/平移容器。fullscreenLayer 从此只保留 90° 固定旋转，
// 缩放/平移改放到这个容器上 —— 容器坐标系 = 屏幕坐标系，手势位移 1:1 跟手，
// 彻底消除"在旋转坐标系里做交互变换"导致的锚点漂移 / 拖动错轴。
@property (nonatomic, strong) CATransformLayer *zoomContainer;
// 2.0.4：当前视频帧真实像素宽高（从 CVPixelBuffer 读），用于按内容矩形夹紧平移边界。
@property (nonatomic, assign) CGFloat videoPixelWidth;
@property (nonatomic, assign) CGFloat videoPixelHeight;
// 2.0.9：上一帧 PiP 帧尺寸，软解原始帧→硬解固定分辨率放大帧切换时 flush 一次，防渲染异常。
@property (nonatomic, assign) CGSize lastPipFrameSize;

// —— 启动诊断 HUD / 心跳 ——
// 注意：这里只能用 CATextLayer，绝不能用 UILabel + Auto Layout。
// 崩溃报告显示：VideoToolbox 在 com.apple.coremedia.vqr.timer 队列提交 CA 事务时，
// 会连带对图层树做 layout，一旦树里有 UILabel 的约束，就会在后台线程进 NSISEngine 抛异常闪退。
@property (nonatomic, strong) CATextLayer *hudLayer;            // 启动状态条（出窗后自动消失）
@property (nonatomic, strong) NSTimer *hudTimer;               // 0.25s 心跳：刷新 HUD + 尝试起窗
@property (nonatomic, copy) NSString *stageName;               // 当前阶段名
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *stageTimes; // 阶段 → 耗时
@property (nonatomic, assign) NSUInteger enqueuedFrames;       // 已入队真实帧数（0 = 还没画面）
@property (nonatomic, assign) NSInteger startAttemptCount;     // startPictureInPicture 调用次数
@property (nonatomic, assign) NSInteger lastPiPErrorCode;      // failedToStart 错误码

// —— 启动状态机（v22 重写）——
// 旧实现：心跳每 0.25s 无条件调 start，App 还在 Inactive / 图层还没渲染时必然 -1003，
// 12 次配额 3 秒内被吃光，等真实首帧到达时已经永久停手（实测 HUD 显示 A12 E-1003）。
@property (nonatomic, assign) NSInteger consecutiveFailures;    // 连续 failedToStart 次数
@property (nonatomic, assign) NSTimeInterval nextStartEarliest; // 退避：最早可再次尝试的时刻
@property (nonatomic, assign) NSInteger controllerRebuildCount; // 已废弃：不再重建控制器（保留字段避免旧引用编译错）
// 必须强引用 contentSource。AVKit 会把一个内部 playerController 关联（associated object）到
// AVSampleBufferDisplayLayer 上，这个关联的生命周期挂在 contentSource 上。contentSource 一旦被释放，
// 图层上的关联就变成悬空指针 —— 之后系统任何人去取 videoRect / 判断全屏，都会在
// -[AVSampleBufferDisplayLayer(AVPictureInPictureSuppport) avkit_sampleBufferDisplayLayerPlayerController]
// 里 objc_retain 一个已释放对象，直接 SIGSEGV（本次闪退报告的调用栈正是这条）。
@property (nonatomic, strong) AVPictureInPictureControllerContentSource *contentSource;
@property (nonatomic, strong) UIView *blackMask;                // 黑遮罩：App 前台永远纯黑
@property (nonatomic, assign) BOOL isPriming;                   // 正在送占位帧（不计入真实帧数）
@property (nonatomic, copy) NSString *lastBlockReason;          // 上次被哪道守卫挡住（只在变化时记日志，避免刷屏）
// v1.1.4：didStop 发生在后台（用户点小窗的关闭按钮 / 点小窗回到 App）时置位。
// 回前台后不再自动起窗 —— 否则"划掉小窗 → 回到 App → 1.5 秒后它自己又弹出来"，用户关不掉。
// 一次性：recoverOnAppActive 消费掉它；下次再回前台（或重开 App）恢复正常的自动起窗。
@property (nonatomic, assign) BOOL userClosedInBackground;

// —— 1.4.0 放大窗合成 ——
@property (nonatomic, strong) FrameComposer *composer;   // 合成器（硬解接管后启用）
@property (nonatomic, assign) BOOL compositionEnabled;   // 合成开关（软解期间 NO，保秒开）
@end

@implementation PiPRenderer
@synthesize roiConfig = _roiConfig;

- (instancetype)init {
    self = [super init];
    if (self) {
        _displayLayer = [[AVSampleBufferDisplayLayer alloc] init];
        _displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        // 手工创建的 CALayer 不会继承屏幕缩放：contentsScale 留 1 会让视频按 1x 光栅化，
        // 在 3x 屏上被放大三倍（实测就是"画面放大到只看到一个角落"）。
        _displayLayer.contentsScale = [UIScreen mainScreen].scale;
        // 2.0.0 全屏显示层：等比完整显示，绝不裁剪/拉伸（留黑边）。
        _fullscreenLayer = [[AVSampleBufferDisplayLayer alloc] init];
        _fullscreenLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        _fullscreenLayer.contentsScale = [UIScreen mainScreen].scale;
        // 黑底背板：盖住横屏 PiP 源层，避免全屏层四周黑边透出横屏画面
        _fullscreenBackdrop = [CALayer layer];
        _fullscreenBackdrop.backgroundColor = [UIColor blackColor].CGColor;
        // 2.0.3：缩放/平移容器（CATransformLayer），坐标系与屏幕一致，本身不渲染内容
        _zoomContainer = [CATransformLayer layer];
        // 2.0.4：禁用 transform 隐式动画。纯 CALayer（无 UIView 包裹）每次赋值 transform
        // 默认带 0.25s 隐式动画，手势逐帧更新会被动画追赶 → 延迟高、不跟手。
        _zoomContainer.actions = @{ @"transform": [NSNull null], @"position": [NSNull null] };
        _fullscreenLayer.actions = @{ @"transform": [NSNull null], @"position": [NSNull null] };
        // 2.0.2：全屏层缩放从 1 倍起步，平移归零
        _zoomScale = 1.0;
        _zoomPan = CGPointZero;
        _pinchLastScale = 1.0;
        _lastPTS = kCMTimeZero;
        _isStarting = NO;
        _lastStartAttempt = 0;
    }
    return self;
}

- (void)attachToView:(UIView *)view {
    // 对照反编译 prepareAndAttach：addSublayer + setFrame + setOpacity
    self.hostView = view;
    // 关键：didFinishLaunching 里 root VC 的 view 还没有首次布局，bounds 可能是全 0。
    // 尺寸为 0 时送进去的占位帧不会渲染 → isPictureInPicturePossible 永远 false
    // → 白白轮询到真实首帧到达才起 PiP（就是之前"等 8 秒"的根因）。
    [view layoutIfNeeded];
    CGRect bounds = view.bounds;
    if (CGRectIsEmpty(bounds)) bounds = [UIScreen mainScreen].bounds;
    self.displayLayer.frame = bounds;
    self.displayLayer.contentsScale = view.window.screen.scale ?: [UIScreen mainScreen].scale;
    self.displayLayer.opacity = 1.0;
    view.layer.masksToBounds = YES;
    [view.layer addSublayer:self.displayLayer];

    // 2.0.0 全屏模式：打开后 App 内直接全屏看视频，不做静默离屏、不加黑遮罩。
    // PiP 源层(displayLayer) 保持原样横屏、继续喂 PiP；另加一层 fullscreenLayer 旋转 90°
    // 铺满竖屏给用户看。两层都从同一帧转化，互不干扰。
    if (self.fullscreenMode) {
        [self attachFullscreenLayerForBounds:bounds];
        [self installZoomGesturesInView:view];
        RTSPLog(@"[全屏] 全屏模式：独立显示层旋转 90° 等比铺满（%.0fx%.0f），PiP 源层保持横屏；已装缩放/平移/复位手势",
                bounds.size.width, bounds.size.height);
    }

    if (self.silentMode) {
        // H1 静默：承载 view 整体移出屏幕。displayLayer 仍在渲染树、frame/opacity 正常 →
        // PiP possible 不受影响；但黑遮罩/HUD 跟随 view 一起离屏，用户看到的就是桌面 +
        // 随后冒出的悬浮窗，全程没有"跳进 App 黑屏 → 再缩小"那一下。
        CGRect off = view.frame;
        off.origin.x = CGRectGetWidth([UIScreen mainScreen].bounds) + 10;
        view.frame = off;
        RTSPLog(@"[H1] 承载 view 已移出屏幕 (x=%.0f)，layer 照常渲染", off.origin.x);
        return;   // 不加黑遮罩
    }

    // 黑遮罩：盖在送帧层之上，App 前台永远是纯黑（这就是"无主界面"）。
    // PiP 窗口由系统在 App 之外绘制，不受这层影响；送帧层在下面照常渲染，possible 正常。
    // 2.0.0 全屏模式：用户要看画面，绝不加黑遮罩（否则刚加的全屏层被盖住）。
    if (!self.fullscreenMode) {
        UIView *mask = [[UIView alloc] initWithFrame:view.bounds];
        mask.backgroundColor = [UIColor blackColor];
        mask.userInteractionEnabled = NO;
        mask.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        [view addSubview:mask];
        self.blackMask = mask;
    }

    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        RTSPLog(@"[PiP] 设备不支持 PiP");
        return;
    }

    [self createPiPController];

    // 启动状态条 + 0.25s 心跳（等首帧期间托住启动逻辑，出窗后自动消失）
    // 2.0.0 全屏模式：无黑屏等待过程，不装 HUD（startWatchdog 内部已按全屏模式跳过）
    if (!self.fullscreenMode) {
        [self installHUDInView:view];
    }
    [self startWatchdog];

    // 首次布局完成后校正尺寸（didFinishLaunching 时 bounds 可能还是全 0）
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        CGRect b = view.bounds;
        if (CGRectIsEmpty(b)) return;
        if (weakSelf.fullscreenMode) {
            [weakSelf attachFullscreenLayerForBounds:b];
        } else if (!CGRectEqualToRect(weakSelf.displayLayer.frame, b)) {
            weakSelf.displayLayer.frame = b;
            RTSPLog(@"[PiP] 布局完成后校正 layer 尺寸: %.0fx%.0f", b.size.width, b.size.height);
        }
    });
    RTSPLog(@"[PiP] 控制器就绪，等待启动条件（心跳 0.25s）");
}

/// 2.0.0 全屏模式：把满屏黑底 + 独立旋转显示层挂到承载 view，层级盖住 PiP 源层。
/// 几何：视频帧 3840x2160 横屏。把显示层 bounds 设为 (0,0,屏高,屏宽)，
/// position 放屏幕中心，整体 transform 旋转 90° → 可视区正好是 WxH 竖屏铺满。
/// videoGravity=ResizeAspect 在旋转后的坐标系里等比缩放：16:9 帧塞进"竖放的框"，
/// 得到 9:16 内容等比铺满、上下留黑边（16:9 比 9:19.5 略宽，按宽度贴合），不裁剪不拉伸。
- (void)attachFullscreenLayerForBounds:(CGRect)bounds {
    CGFloat w = CGRectGetWidth(bounds), h = CGRectGetHeight(bounds);
    if (w <= 0 || h <= 0) return;
    UIView *view = self.hostView;
    if (!view) return;

    // 黑底背板：铺满屏幕，盖住下面仍在渲染的横屏 PiP 源层
    self.fullscreenBackdrop.frame = bounds;
    if (self.fullscreenBackdrop.superlayer != view.layer) {
        [view.layer insertSublayer:self.fullscreenBackdrop above:self.displayLayer];
    }

    // 2.0.3 层级：view.layer → backdrop(黑底) → zoomContainer(不旋转，做缩放+平移) → fullscreenLayer(仅 90° 旋转)
    // 容器 frame 铺满屏幕、坐标系 = 屏幕坐标系；手势位移直接换算、1:1 跟手。
    self.zoomContainer.frame = bounds;
    if (self.zoomContainer.superlayer != view.layer) {
        [view.layer insertSublayer:self.zoomContainer above:self.fullscreenBackdrop];
    }

    // 2.0.11：显示层几何由 roiConfig.fullscreenRotation 决定（默认 90° 时与旧版逐像素一致）。
    // 旋转/缩放/平移分离：transform 只放旋转，缩放/平移交给容器；bounds 为等比内接屏幕的视频内容矩形。
    self.fullscreenLayer.opacity = 1.0;
    if (self.fullscreenLayer.superlayer != self.zoomContainer) {
        [self.zoomContainer addSublayer:self.fullscreenLayer];
    }
    [self applyRotationGeometry];
    [self applyFullscreenTransform];
}

#pragma mark - 2.0.11 可自定义取景/旋转：统一几何与坐标互转

/// 16:9 视频在给定旋转角下「等比内接屏幕、不裁剪、居中」的缩放系数 k（单位：每 16×9 的屏幕像素）。
/// 视频旋转 θ 后的轴对齐外接矩形必须 ≤ 屏幕：k = min(w/(16|cosθ|+9|sinθ|), h/(16|sinθ|+9|cosθ|))。
/// θ=90° 时 k=min(w/9, h/16)，内容 (16k,9k) 旋转后 = (9k,16k)，与 2.0.10 的 (393×699) 完全一致。
- (CGFloat)videoFitScaleForScreen:(CGSize)vs rotation:(CGFloat)theta {
    if (vs.width <= 0 || vs.height <= 0) return 0;
    CGFloat c = fabs(cos(theta)), s = fabs(sin(theta));
    return MIN(vs.width / (16.0*c + 9.0*s), vs.height / (16.0*s + 9.0*c));
}

/// 按当前旋转角重设 fullscreenLayer 的 bounds/position/transform。
- (void)applyRotationGeometry {
    CGSize vs = self.hostView.bounds.size;
    if (vs.width <= 0 || vs.height <= 0) vs = [UIScreen mainScreen].bounds.size;
    CGFloat theta = self.roiConfig.fullscreenRotation;
    CGFloat k = [self videoFitScaleForScreen:vs rotation:theta];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.fullscreenLayer.bounds = CGRectMake(0, 0, 16.0*k, 9.0*k);
    self.fullscreenLayer.position = CGPointMake(vs.width / 2.0, vs.height / 2.0);
    self.fullscreenLayer.anchorPoint = CGPointMake(0.5, 0.5);
    self.fullscreenLayer.transform = CATransform3DMakeRotation(theta, 0, 0, 1);
    [CATransaction commit];
}

- (RoiConfig *)roiConfig {
    if (!_roiConfig) _roiConfig = [RoiConfig loadFromDefaults];
    return _roiConfig;
}

- (void)setRoiConfig:(RoiConfig *)config {
    _roiConfig = [config copy] ?: [RoiConfig defaultConfig];
    [self.composer setConfig:_roiConfig];   // 下一帧重算 PiP 放大帧仿射矩阵
    [self applyRotationGeometry];
    [self clampZoomPan];
    [self applyFullscreenTransform];
    RTSPLog(@"[调试] 更新取景配置: 中心(%.1f,%.1f) 角度%.1f° 宽%.1f 旋转%.1f°",
            _roiConfig.cx, _roiConfig.cy, _roiConfig.angle * 180.0 / M_PI,
            _roiConfig.specW, _roiConfig.fullscreenRotation * 180.0 / M_PI);
}

- (void)setZoomGesturesEnabled:(BOOL)enabled {
    self.zoomPinch.enabled = enabled;
    self.zoomPanG.enabled = enabled;
    self.zoomResetTap.enabled = enabled;
}

/// 屏幕点 → 基准系(1224×689)：逆容器缩放 → 逆旋转 → 逆等比内接
- (CGPoint)basePointFromScreenPoint:(CGPoint)p {
    CGSize vs = self.hostView.bounds.size;
    if (vs.width <= 0 || vs.height <= 0) vs = [UIScreen mainScreen].bounds.size;
    CGPoint ctr = CGPointMake(vs.width / 2.0, vs.height / 2.0);
    CGFloat zs = (self.zoomScale > 0) ? self.zoomScale : 1.0;
    CGFloat relX = (p.x - ctr.x - self.zoomPan.x) / zs;
    CGFloat relY = (p.y - ctr.y - self.zoomPan.y) / zs;
    CGFloat th = self.roiConfig.fullscreenRotation;
    CGFloat c = cos(th), s = sin(th);
    CGFloat vx = c*relX + s*relY;    // R(-θ)
    CGFloat vy = -s*relX + c*relY;
    CGFloat k = [self videoFitScaleForScreen:vs rotation:th];
    if (k <= 0) return CGPointMake(612, 344.5);
    double u = ((vx / k) + 8.0) / 16.0;
    double v = ((vy / k) + 4.5) / 9.0;
    return CGPointMake(u * 1224.0, v * 689.0);
}

/// 基准系(1224×689)点 → 屏幕点（与上式严格互逆）
- (CGPoint)screenPointFromBasePoint:(CGPoint)bp {
    CGSize vs = self.hostView.bounds.size;
    if (vs.width <= 0 || vs.height <= 0) vs = [UIScreen mainScreen].bounds.size;
    CGPoint ctr = CGPointMake(vs.width / 2.0, vs.height / 2.0);
    CGFloat th = self.roiConfig.fullscreenRotation;
    CGFloat k = [self videoFitScaleForScreen:vs rotation:th];
    double u = bp.x / 1224.0, v = bp.y / 689.0;
    CGFloat vx = (u - 0.5) * 16.0 * k;
    CGFloat vy = (v - 0.5) * 9.0 * k;
    CGFloat c = cos(th), s = sin(th);
    CGFloat rx = c*vx - s*vy;    // R(θ)
    CGFloat ry = s*vx + c*vy;
    CGFloat zs = (self.zoomScale > 0) ? self.zoomScale : 1.0;
    return CGPointMake(ctr.x + zs*rx + self.zoomPan.x,
                       ctr.y + zs*ry + self.zoomPan.y);
}

#pragma mark - 2.0.2 App 内全屏层：双指缩放 / 拖动 / 双击复位（不影响 PiP 源层）

/// 2.0.3 交互变换分离：
///   · fullscreenLayer.transform = 固定 90° 旋转（只在 attach 时设一次，永不再碰）；
///   · zoomContainer.transform = 缩放 × 平移，容器不旋转、坐标系 = 屏幕坐标系。
/// 2.0.6 修复：组合顺序为「平移 × 缩放」(Translate × Scale)。CA 变换从右往左作用于点：
/// 点' = Translate(pan) · Scale(s) · 点 = s·点 + pan —— 平移量 pan 不再被缩放倍率放大。
/// 这样 handlePinch 的锚点补偿公式、clampZoomPan 的边界公式(都假设 pan 是未被缩放的屏幕位移)
/// 与底层变换统一到同一套坐标系，偏心放大不再漂移/跳向中心。
/// 之前错误地用 Scale × Translate → 点' = s·(点+pan)，pan 被放大 s 倍 → 越放大跳得越狠。
- (void)applyFullscreenTransform {
    // 2.0.4：显式禁用隐式动画，保证手势逐帧更新即时生效（不跟手/延迟高的根因）。
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    CATransform3D translated = CATransform3DMakeTranslation(self.zoomPan.x, self.zoomPan.y, 0);
    CATransform3D final = CATransform3DScale(translated, self.zoomScale, self.zoomScale, 1.0);
    self.zoomContainer.transform = final;
    [CATransaction commit];
}

/// 承载 view 上装三个手势：双指缩放(含双指拖动)、单指拖动、双击复位。
/// 只作用于 fullscreenLayer；displayLayer(PiP 源)与 PiP 控制器完全不碰。
- (void)installZoomGesturesInView:(UIView *)view {
    view.userInteractionEnabled = YES;
    view.multipleTouchEnabled = YES;

    // 双指捏合缩放
    UIPinchGestureRecognizer *pinch = [[UIPinchGestureRecognizer alloc] initWithTarget:self
                                                                                action:@selector(handlePinch:)];
    pinch.delegate = self;
    [view addGestureRecognizer:pinch];
    self.zoomPinch = pinch;

    // 单指拖动（pinch 期间由 pinch 自己处理双指拖动，pan 设为只认单指避免冲突）
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(handlePan:)];
    pan.minimumNumberOfTouches = 1;
    pan.maximumNumberOfTouches = 1;
    pan.delegate = self;
    [view addGestureRecognizer:pan];
    self.zoomPanG = pan;

    // 双击复位到 1 倍
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self
                                                                          action:@selector(handleDoubleTap:)];
    tap.numberOfTapsRequired = 2;
    [view addGestureRecognizer:tap];
    self.zoomResetTap = tap;
}

/// 双指捏合：以捏合中心为锚点缩放，同时支持双指整体拖动。
- (void)handlePinch:(UIPinchGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        self.pinchLastScale = g.scale;
        self.pinchLastCenter = [g locationInView:self.hostView];
        return;
    }
    if (g.state == UIGestureRecognizerStateChanged) {
        // 2.0.8 手势守卫：捏合必须在双指下才有意义。一指抬起瞬间，系统会先发一次
        // numberOfTouches=1 的 Changed，此时 locationInView 已从"两指中点"突变为
        // "剩余单指位置"。若照常拿它做锚点补偿，zoomPan 被突变值反推 → 画面瞬跳。
        // 直接忽略这种单指中间态：画面停在上一次有效双指帧，不污染 pinchLastScale/Center。
        if (g.numberOfTouches < 2) return;

        // 本帧的增量缩放（g.scale 是相对整段手势的累积值，除以 last 得增量）
        CGFloat factor = (self.pinchLastScale > 0) ? (g.scale / self.pinchLastScale) : 1.0;
        self.pinchLastScale = g.scale;

        CGFloat newScale = MIN(MAX(self.zoomScale * factor, 1.0), 5.0);
        CGPoint center = [g locationInView:self.hostView];

        // 以捏合中心为锚点：让 center 这一点在缩放前后保持不动，反推平移补偿。
        // 视口原点取屏幕中心（layer position 所在）。
        CGPoint viewportCenter = CGPointMake(CGRectGetMidX(self.hostView.bounds),
                                             CGRectGetMidY(self.hostView.bounds));
        CGPoint cRel = CGPointMake(center.x - viewportCenter.x, center.y - viewportCenter.y);
        CGPoint prevRel = CGPointMake(self.pinchLastCenter.x - viewportCenter.x,
                                      self.pinchLastCenter.y - viewportCenter.y);
        // 先把上一帧锚点当作内容点，缩放后它应落在本帧 center：
        // pan_new = center - viewportCenter - (pan_old + cPrevRel) * (newScale/oldScale) + ...
        CGFloat ratio = (self.zoomScale > 0) ? (newScale / self.zoomScale) : 1.0;
        CGPoint anchorContent = CGPointMake(prevRel.x - self.zoomPan.x,
                                            prevRel.y - self.zoomPan.y);
        self.zoomPan = CGPointMake(cRel.x - anchorContent.x * ratio,
                                   cRel.y - anchorContent.y * ratio);
        self.pinchLastCenter = center;
        self.zoomScale = newScale;

        // 2.0.7 全程贴边：缩放(放大+缩小)都套用贴边 clamp。
        // 2.0.5 曾为"跟手优先"取消 clamp、允许露黑边，导致偏心缩放时画面偏移、缩小时黑边不消失，
        // 且靠 if(scale<=1) 硬清零 pan 造成缩到底瞬间跳回中心。2.0.6 修正矩阵顺序后，
        // clamp 边界与锚点公式已统一坐标系，恢复 clamp 不会再跳向中心：
        // 缩小时 pan 随内容溢出量连续收敛，到 1x 时 clamp 自然把 pan 夹为 0，无需硬清零。
        [self clampZoomPan];
        [self applyFullscreenTransform];
        return;
    }
    // 2.0.8：捏合结束/取消时显式收尾——画面保持上一次有效双指帧的状态，不做任何补偿。
    // 关键：此时重置平移手势基准为 0，防止后续单指拖动把"捏合期间累积的 translation"
    // 一次性灌进来造成跳变（pan 与 pinch 共存，捏合时 pan 也在跟踪）。
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled) {
        [self.zoomPanG setTranslation:CGPointZero inView:self.hostView];
    }
}

/// 单指拖动：平移量按当前缩放下的越界范围夹紧，不拖出黑边。
- (void)handlePan:(UIPanGestureRecognizer *)g {
    // 2.0.8：Began 时也把基准清零，保证拖动从干净的 0 位移起步。
    if (g.state == UIGestureRecognizerStateBegan) {
        [g setTranslation:CGPointZero inView:self.hostView];
        return;
    }
    if (g.state != UIGestureRecognizerStateChanged) return;
    CGPoint d = [g translationInView:self.hostView];
    self.zoomPan = CGPointMake(self.zoomPan.x + d.x, self.zoomPan.y + d.y);
    [g setTranslation:CGPointZero inView:self.hostView];
    [self clampZoomPan];
    [self applyFullscreenTransform];
}

/// 2.0.10 双击循环缩放：1→2→3→4→5→1 逐档循环，放大时以双击位置为锚点。
/// 档位判定：当前 ≥5x 回 1x；否则进到下一整数档（捏合产生的无级中间值如 2.7x 进到 3x）。
/// 锚点公式与 handlePinch 同一套：双击点在缩放前后保持不动，pan 由锚点反推，再走贴边 clamp。
- (void)handleDoubleTap:(UITapGestureRecognizer *)g {
    CGFloat cur = self.zoomScale;
    CGFloat next = (cur >= 5.0) ? 1.0 : MIN(floor(cur) + 1.0, 5.0);
    if (next <= 1.0) {
        // 回到 1x：归零居中（clamp 亦会夹为 0，双保险）
        self.zoomScale = 1.0;
        self.zoomPan = CGPointZero;
        [self applyFullscreenTransform];
        RTSPLog(@"[全屏] 双击循环 → 1 倍居中");
        return;
    }
    // 以双击位置为锚点放大：让双击点在缩放前后保持不动。
    // 推导与 handlePinch 一致：prevRel 取双击点自身（它在变换前就显示在该位置），
    // pan_new = cRel − (cRel − pan_old) × ratio。
    CGPoint center = [g locationInView:self.hostView];
    CGPoint viewportCenter = CGPointMake(CGRectGetMidX(self.hostView.bounds),
                                         CGRectGetMidY(self.hostView.bounds));
    CGPoint cRel = CGPointMake(center.x - viewportCenter.x, center.y - viewportCenter.y);
    CGFloat ratio = (cur > 0) ? (next / cur) : 1.0;
    self.zoomPan = CGPointMake(cRel.x - (cRel.x - self.zoomPan.x) * ratio,
                               cRel.y - (cRel.y - self.zoomPan.y) * ratio);
    self.zoomScale = next;
    // 2.0.7 全程贴边策略：放大后同样收敛边界，不露黑边
    [self clampZoomPan];
    [self applyFullscreenTransform];
    RTSPLog(@"[全屏] 双击循环 → %.0f 倍（锚点 %.0f,%.0f）", next, center.x, center.y);
}

/// 2.0.4：按视频内容的真实矩形夹紧平移，保证画面边缘始终贴住屏幕、绝不拖出黑块。
/// 旧版用整屏尺寸算边界，但 16:9 视频旋转 90° 等比显示后上下本就有黑边，
/// 内容并没有铺满屏幕 → 旧边界过宽，能把整幅画面拖出可视区变成全黑。
- (void)clampZoomPan {
    CGSize vs = self.hostView.bounds.size;
    if (vs.width <= 0 || vs.height <= 0) vs = [UIScreen mainScreen].bounds.size;
    CGFloat vw = self.videoPixelWidth, vh = self.videoPixelHeight;

    // 2.0.11：任意旋转角下 1 倍时视频内容的屏幕外接矩形。
    // 等比内接系数 k（16:9 固定宽高比，与 4K/720p 无关），旋转 θ 后外接矩形 = (16k,9k) 旋转的轴对齐包围盒。
    // θ=90° 时 (contentW,contentH)=(9k,16k)=(393,699)，与 2.0.10 完全一致。
    CGFloat theta = self.roiConfig.fullscreenRotation;
    CGFloat k = [self videoFitScaleForScreen:vs rotation:theta];
    CGFloat c = fabs(cos(theta)), s = fabs(sin(theta));
    CGFloat contentW, contentH;
    if (vw > 0 && vh > 0 && k > 0) {
        contentW = (16.0*k)*c + (9.0*k)*s;
        contentH = (16.0*k)*s + (9.0*k)*c;
    } else {
        contentW = vs.width;
        contentH = vs.height;
    }

    // 放大 zoomScale 倍后，内容相对可视窗口每边的溢出量即为最大可拖距离；
    // 某方向内容还没超过屏幕时该方向上限为 0（不允许拖，拖了只会露出更多黑边）。
    CGFloat maxX = MAX(0.0, (contentW * self.zoomScale - vs.width) / 2.0);
    CGFloat maxY = MAX(0.0, (contentH * self.zoomScale - vs.height) / 2.0);
    self.zoomPan = CGPointMake(MIN(MAX(self.zoomPan.x, -maxX), maxX),
                               MIN(MAX(self.zoomPan.y, -maxY), maxY));
}

/// 手势共存：捏合(pinch)、单指拖动(pan)、双击(tap)互不屏蔽，
/// 保证放大后双击能可靠复位（否则 pan/pinch 会吞掉 tap）。
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    NSSet *zoomGestures = [NSSet setWithObjects:self.zoomPinch, self.zoomPanG, self.zoomResetTap, nil];
    return [zoomGestures containsObject:gestureRecognizer]
        && [zoomGestures containsObject:otherGestureRecognizer];
}

/// 创建 PiP 控制器。contentSource 与 displayLayer 全程复用同一份，绝不重建。
- (void)createPiPController {
    if (@available(iOS 15.0, *)) {
        // iOS 15+ 新 API：用 sampleBufferDisplayLayer 直接构造内容源（IPCams 正是这条）
        // 强持有：contentSource 释放会让 AVKit 关联在图层上的 playerController 悬空（闪退根因之一）
        if (!self.contentSource) {
            self.contentSource = [[AVPictureInPictureControllerContentSource alloc]
                                    initWithSampleBufferDisplayLayer:self.displayLayer
                                    playbackDelegate:self];
        }
        self.pipController = [[AVPictureInPictureController alloc] initWithContentSource:self.contentSource];
        // H1：直播源隐藏所有跳转控件（前进/后退/15秒跳转条）。
        // 这是 Apple 给直播的官方开关，设为 YES 后 PiP 不再渲染 seek 控件；不碰起窗/退后台/解码。
        self.pipController.requiresLinearPlayback = YES;
        // H2：静默模式开启"退后台自动起 PiP"，配合送帧后主动退后台压掉黑屏时间。
        // 2.0.0 全屏模式也开启：打开后 App 内全屏播放，用户上滑回桌面时由系统自动
        // 把横屏 PiP 起起来（不再主动 startPictureInPicture）。
        if (@available(iOS 14.2, *)) {
            if (self.silentMode || self.fullscreenMode) {
                self.pipController.canStartPictureInPictureAutomaticallyFromInline = YES;
            }
        }
        RTSPLog(@"[PiP] 控制器创建: source=%@ controller=%@ requiresLinearPlayback=YES autoInline=%d",
                self.contentSource ? @"OK" : @"nil", self.pipController ? @"OK" : @"nil",
                (int)self.pipController.canStartPictureInPictureAutomaticallyFromInline);
    }
    if (!self.pipController) {
        RTSPLog(@"[PiP] 控制器创建失败（系统不支持），后续不再尝试");
        return;
    }
    self.pipController.delegate = self;
    // 立即监听 possible：一旦变 true 就启动 PiP，不等心跳窗口
    @try {
        [self.pipController addObserver:self
                             forKeyPath:@"pictureInPicturePossible"
                                options:NSKeyValueObservingOptionNew
                                context:NULL];
    } @catch (__unused NSException *e) {}
}

/// 旧版本这里会销毁并重建控制器，这是本次闪退的直接来源：
/// AVPictureInPictureController 销毁时，AVKit 关联在 displayLayer 上的 playerController 被释放，
/// 但系统 PiP 代理（PGPictureInPictureProxy）仍在向适配器广播 possible 变化，
/// 一旦适配器去取 videoRect 就会 retain 那个已释放对象 → SIGSEGV。
/// 现在改为：绝不销毁、绝不新建，只用退避 + 持续送帧等系统自己恢复。
- (void)rebuildPiPController {
    self.controllerRebuildCount++;
    RTSPLog(@"[PiP] 连续失败 %ld 次：保持同一控制器与图层不重建（避免系统持有已释放对象），只延长退避",
            (long)self.consecutiveFailures);
    self.nextStartEarliest = CACurrentMediaTime() + MIN(8.0, 0.5 * self.controllerRebuildCount + 1.0);
    self.isStarting = NO;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change context:(void *)context {
    if ([keyPath isEqualToString:@"pictureInPicturePossible"]) {
        if (self.pipController.isPictureInPicturePossible) {
            // 2.0.0 全屏模式：绝不主动起窗，交给系统 autoInline（用户上滑进后台时触发）
            if (self.fullscreenMode) return;
            RTSPLog(@"[PiP] possible 变 true（KVO）→ 立即启动");
            [self ensurePiPActive:YES];
        }
        return;
    }
    [super observeValueForKeyPath:keyPath ofObject:object change:change context:context];
}

- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer) return;

    if (!self.displayLayer.isReadyForMoreMediaData) {
        // 未 ready：保留最新一帧，等 ready 后补送。
        // 之前是直接 return 静默丢弃 —— 如果被丢的正好是 IDR，恢复就要再等一个 GOP（体感就是卡死）。
        if (self.pendingPixelBuffer) CVPixelBufferRelease(self.pendingPixelBuffer);
        self.pendingPixelBuffer = CVPixelBufferRetain(pixelBuffer);
        self.pendingDropCount++;
        if (self.pendingDropCount % 50 == 1) {
            RTSPLog(@"[PiP] displayLayer 未 ready，暂存最新帧（累计 %d 次）", self.pendingDropCount);
        }
        return;
    }

    // ready：先把暂存帧补送，再送当前帧
    if (self.pendingPixelBuffer) {
        CVPixelBufferRef p = self.pendingPixelBuffer;
        self.pendingPixelBuffer = NULL;
        RTSPLog(@"[PiP] displayLayer 恢复 ready，补送暂存帧");
        [self doRenderPixelBuffer:p];
        CVPixelBufferRelease(p);
    }
    [self doRenderPixelBuffer:pixelBuffer];
}

- (void)enableComposition {
    if (self.compositionEnabled) return;
    self.compositionEnabled = YES;
    RTSPLog(@"[合成] 硬解已接管 → 开启双画面：App=原始全景直通，PiP=规格4放大帧(固定分辨率+时间条)");
}

/// CVPixelBuffer → CMSampleBuffer（各帧尺寸可能不同：App 原始帧 / PiP 放大帧，各自建 fmtDesc）。
/// 返回 retain 态样本，调用者负责 CFRelease；失败返回 NULL。
- (CMSampleBufferRef)sampleBufferForPixel:(CVPixelBufferRef)px timing:(CMSampleTimingInfo)timing {
    CMVideoFormatDescriptionRef fmt = NULL;
    CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, px, &fmt);
    if (!fmt) return NULL;
    CMSampleBufferRef sb = NULL;
    OSStatus st = CMSampleBufferCreateForImageBuffer(kCFAllocatorDefault, px, YES, NULL, NULL,
                                                     fmt, &timing, &sb);
    CFRelease(fmt);
    if (st != noErr) { if (sb) CFRelease(sb); return NULL; }
    return sb;
}

- (void)doRenderPixelBuffer:(CVPixelBufferRef)pixelBuffer {
    // 2.0.9 双画面：
    //   App 全屏层 ← 原始全景帧（直通源 4K/720p，无放大框、无时间条）。
    //   PiP 层     ← 独立放大帧（斜框转正放大到固定分辨率 + 时间条，无全景）。
    //   秒开/软解阶段（compositionEnabled=NO 或 isPriming）两路都给原始帧，零额外开销。
    CVPixelBufferRef appFrame = pixelBuffer;    // App 直通原始帧
    CVPixelBufferRef pipFrame = pixelBuffer;    // PiP 默认原始帧，合成成功则换放大帧
    CVPixelBufferRef zoomFrame = NULL;
    BOOL pipUsesZoom = NO;                       // 两路是否不同帧（决定是否复用 sampleBuffer）
    if (self.compositionEnabled && !self.isPriming) {
        int cw = (int)CVPixelBufferGetWidth(pixelBuffer);
        int ch = (int)CVPixelBufferGetHeight(pixelBuffer);
        if (!self.composer) self.composer = [[FrameComposer alloc] init];
        [self.composer prepareForWidth:cw height:ch];
        zoomFrame = [self.composer composeZoomFrame:pixelBuffer];
        if (zoomFrame) { pipFrame = zoomFrame; pipUsesZoom = YES; }
    }

    // 2.0.4：记录视频真实像素宽高，供 clampZoomPan 按内容矩形算平移边界（避免拖出黑边）。
    // App 全屏缩放针对的是原始全景帧（直通），故取原始帧尺寸，与显示内容一致。
    self.videoPixelWidth = (CGFloat)CVPixelBufferGetWidth(appFrame);
    self.videoPixelHeight = (CGFloat)CVPixelBufferGetHeight(appFrame);

    // 关键修复（画面卡死根因）：PTS 用主机时钟的绝对实时时间，不再从 0 手动累加。
    // 用 host clock 绝对时间后，每一帧 PTS 都是"此刻"，PiP 重建后能立即接上实时画面。
    CMTime pts = CMClockGetTime(CMClockGetHostTimeClock());
    self.lastPTS = pts;   // 仅保留用于日志显示，不再作为送帧时间基准
    CMSampleTimingInfo timing = {
        .presentationTimeStamp = pts,
        .decodeTimeStamp = kCMTimeInvalid,
        .duration = CMTimeMake(1, 30)
    };

    // 先记 PiP 帧尺寸（必须在释放 zoomFrame 之前读取，避免悬垂指针）。
    CGSize pipSize = CGSizeMake((CGFloat)CVPixelBufferGetWidth(pipFrame),
                                (CGFloat)CVPixelBufferGetHeight(pipFrame));
    // 两路各自构造 sampleBuffer：尺寸不同（App 原始帧 vs PiP 固定分辨率放大帧），fmtDesc 不能共用。
    CMSampleBufferRef pipSample = [self sampleBufferForPixel:pipFrame timing:timing];
    if (zoomFrame) CVPixelBufferRelease(zoomFrame);   // sampleBuf 已 retain 像素
    if (!pipSample) return;

    // Apple 官方解法：锁屏/后台一段时间后 requiresFlushToResumeDecoding 会变 true，
    // 此时必须 flush 才能恢复解码，否则 PiP 画面冻结/黑屏。这是唯一保留的按需 flush。
    // 2.0.9：软解原始帧→硬解固定分辨率放大帧有一次尺寸切换，切换瞬间也 flush 一次防渲染异常。
    BOOL sizeChanged = (self.lastPipFrameSize.width > 0) &&
        (self.lastPipFrameSize.width != pipSize.width || self.lastPipFrameSize.height != pipSize.height);
    if (self.displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed
        || self.displayLayer.requiresFlushToResumeDecoding || sizeChanged) {
        [self.displayLayer flush];
        RTSPLog(@"[PiP] render: flush（status/requiresFlush/尺寸切换 %@→%@）",
                NSStringFromCGSize(self.lastPipFrameSize), NSStringFromCGSize(pipSize));
    }
    self.lastPipFrameSize = pipSize;
    [self.displayLayer enqueueSampleBuffer:pipSample];

    // 2.0.9：App 全屏层送原始全景帧（与 PiP 放大帧是两张不同的图）。
    // 秒开/软解阶段 pipFrame==appFrame，可直接复用同一 sampleBuffer 省一次构造。
    if (self.fullscreenMode && self.fullscreenLayer.superlayer
        && self.fullscreenLayer.isReadyForMoreMediaData) {
        if (!pipUsesZoom) {
            [self.fullscreenLayer enqueueSampleBuffer:pipSample];
        } else {
            CMSampleBufferRef appSample = [self sampleBufferForPixel:appFrame timing:timing];
            if (appSample) {
                [self.fullscreenLayer enqueueSampleBuffer:appSample];
                CFRelease(appSample);
            }
        }
    }
    CFRelease(pipSample);
    if (!self.isPriming) {
        self.enqueuedFrames++;
        // 每 30 帧记一条：能算出实际到帧率，也能量出"解码输出 → 图层渲染"是否跟得上
        if (self.enqueuedFrames % 30 == 1) {
            RTSPLog(@"[送帧] 第 %lu 帧（layer=%ld ready=%d 暂存丢 %d）",
                    (unsigned long)self.enqueuedFrames, (long)self.displayLayer.status,
                    self.displayLayer.isReadyForMoreMediaData, self.pendingDropCount);
        }
    }

    // 每帧入队都顺手检查一次启动条件：possible 一旦变 true，最迟 1/30 秒内就起窗
    // 2.0.0 全屏模式：不主动起窗，交给系统 autoInline（用户上滑进后台时触发）
    if (self.fullscreenMode) return;
    if (!self.hasRequestedPiPStart) {
        self.hasRequestedPiPStart = YES;
        RTSPLog(@"[PiP] 首帧已入队，开始尝试起窗");
    }
    [self ensurePiPActive:YES];
}

- (void)tryStartPiP {
    // 首次启动：强制拉起
    [self ensurePiPActive:YES];
}

#pragma mark - 首帧前占位（同尺寸、同像素格式，比例天生正确）

- (void)primeWithFormatDescription:(CMVideoFormatDescriptionRef)fmtDesc {
    if (!fmtDesc) return;
    if (self.enqueuedFrames > 0) return;      // 已经有真实画面了，不需要占位
    if (self.isPriming) return;

    CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(fmtDesc);
    if (dim.width <= 0 || dim.height <= 0) return;

    // 关键：像素格式与尺寸都取真实视频的（420v / 1920x1080 之类），
    // 这样 PiP 窗口拿到的几何从一开始就是正确的；真实 IDR 到达时也只是"换内容"，不是"换格式"，
    // 不会重演 v19 那次"窗口里只看到画面被放大后的一个角落"。
    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };
    CVPixelBufferRef pb = NULL;
    CVReturn r = CVPixelBufferCreate(kCFAllocatorDefault,
                                     (size_t)dim.width, (size_t)dim.height,
                                     kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                     (__bridge CFDictionaryRef)attrs, &pb);
    if (r != kCVReturnSuccess || !pb) {
        RTSPLog(@"[PiP] 占位帧创建失败 CVReturn=%d，退回等真实首帧", r);
        return;
    }

    CVPixelBufferLockBaseAddress(pb, 0);
    // video range 黑：Y=16，UV=128
    uint8_t *yPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 0);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0);
    size_t yHeight = CVPixelBufferGetHeightOfPlane(pb, 0);
    if (yPlane) memset(yPlane, 16, yStride * yHeight);
    if (CVPixelBufferGetPlaneCount(pb) > 1) {
        uint8_t *uvPlane = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(pb, 1);
        size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(pb, 1);
        size_t uvHeight = CVPixelBufferGetHeightOfPlane(pb, 1);
        if (uvPlane) memset(uvPlane, 128, uvStride * uvHeight);
    }
    CVPixelBufferUnlockBaseAddress(pb, 0);

    self.isPriming = YES;
    [self doRenderPixelBuffer:pb];
    self.isPriming = NO;
    CVPixelBufferRelease(pb);

    RTSPLog(@"[PiP] 已送 %dx%d 占位黑帧 → 可先出窗，真实画面到达后无缝替换",
            dim.width, dim.height);
}

#pragma mark - 启动诊断 HUD（出窗成功即消失，慢/失败时留证据）

- (void)installHUDInView:(UIView *)view {
    CGFloat scale = [UIScreen mainScreen].scale;
    // 有黑遮罩时 HUD 必须挂到遮罩上，否则被遮罩盖住看不见
    UIView *host = self.blackMask ?: view;
    CGFloat top = 0;
    if (@available(iOS 11.0, *)) top = view.safeAreaInsets.top;   // 用承载 view 的安全区，避开灵动岛
    CGFloat w = MIN(host.bounds.size.width - 16, 360);
    CATextLayer *layer = [CATextLayer layer];
    layer.contentsScale = scale;
    layer.fontSize = 10;
    layer.alignmentMode = kCAAlignmentCenter;
    layer.foregroundColor = [UIColor colorWithWhite:0.88 alpha:0.9].CGColor;
    layer.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.45].CGColor;
    layer.cornerRadius = 4;
    layer.masksToBounds = YES;
    // 两行：第一行状态，第二行阶段耗时分解。CATextLayer 多行必须开 wrapped。
    layer.wrapped = YES;
    layer.frame = CGRectMake((host.bounds.size.width - w) / 2, top + 2, w, 30);
    [host.layer addSublayer:layer];
    self.hudLayer = layer;
    self.stageTimes = [NSMutableDictionary dictionary];
    self.stageName = @"启动";
    [self refreshHUD];
}

/// 阶段耗时摘要：开0.5 流0.1 包0.9 参1.2 帧4.8（只列已经发生的阶段）
- (NSString *)stageSummaryString {
    NSArray<NSString *> *order = @[@"开流", @"流信息", @"首包", @"参数集", @"首帧"];
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (NSString *k in order) {
        NSNumber *v = self.stageTimes[k];
        if (v) [parts addObject:[NSString stringWithFormat:@"%@%.1f", k, v.doubleValue]];
    }
    return [parts componentsJoinedByString:@" "];
}

- (void)markStage:(NSString *)name {
    if (!name.length) return;
    NSTimeInterval e = (self.launchTime > 0) ? (CACurrentMediaTime() - self.launchTime) : 0;
    self.stageName = name;
    if (!self.stageTimes) self.stageTimes = [NSMutableDictionary dictionary];
    self.stageTimes[name] = @(e);
    [self refreshHUD];
}

- (void)refreshHUD {
    CATextLayer *layer = self.hudLayer;
    if (!layer) return;
    NSTimeInterval e = (self.launchTime > 0) ? (CACurrentMediaTime() - self.launchTime) : 0;
    NSInteger possible = self.pipController.isPictureInPicturePossible ? 1 : 0;
    NSString *err = self.lastPiPErrorCode != 0
        ? [NSString stringWithFormat:@" E%ld", (long)self.lastPiPErrorCode] : @"";
    NSString *line1 = [NSString stringWithFormat:@"%.1fs %@  P%d F%lu A%ld%@",
                       e, self.stageName ?: @"启动", (int)possible,
                       (unsigned long)self.enqueuedFrames, (long)self.startAttemptCount, err];
    NSString *summary = [self stageSummaryString];
    layer.string = summary.length ? [NSString stringWithFormat:@"%@\n%@", line1, summary] : line1;
}

- (void)hideHUD {
    [self.hudLayer removeFromSuperlayer];
    self.hudLayer = nil;
}

/// 慢启动时的阶段摘要（保留 2.2s，供用户截图定位瓶颈）
- (void)showStageSummary:(NSTimeInterval)total {
    CATextLayer *layer = self.hudLayer;
    if (!layer) return;
    NSString *summary = [self stageSummaryString];
    layer.string = [NSString stringWithFormat:@"出窗 %.1fs\n%@", total, summary];
}

/// 0.25s 心跳：刷新 HUD + 无人触发时也持续尝试起窗（替代旧的"40 次就放弃"）
- (void)startWatchdog {
    if (self.hudTimer) return;
    // 2.0.0 全屏模式：无启动 HUD、也不主动起窗，不需要心跳
    if (self.fullscreenMode) return;
    __weak typeof(self) weakSelf = self;
    self.hudTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) {
        PiPRenderer *s = weakSelf;
        if (!s) { [t invalidate]; return; }
        if (s.pipController.isPictureInPictureActive) {
            [t invalidate];
            s.hudTimer = nil;
            return;
        }
        NSTimeInterval e = (s.launchTime > 0) ? (CACurrentMediaTime() - s.launchTime) : 0;
        // 心跳只是"重新评估一次"：ensure 内部有前台/渲染/possible/退避四道守卫，不会打爆
        [s ensurePiPActive:YES];
        [s refreshHUD];
        if (e > 30) {   // 30s 还没出窗：停尝试，HUD 留在屏幕上当证据
            [t invalidate];
            s.hudTimer = nil;
        }
    }];
}

/// 唯一的安全启动入口：所有"拉起 PiP"的请求都汇聚到这里
/// v22 重写：单次调用必须同时满足「前台 Active + 图层在渲染 + possible + 退避窗口」，
/// 避免 App 启动动画期间盲调把 -1003 配额吃光（v21 的 A12 就是这么来的）。
- (void)ensurePiPActive:(BOOL)force {
    (void)force;
    if (!self.pipController || self.pipController.isPictureInPictureActive) return;
    if (self.isStarting) return;
    // 2.0.0 全屏模式总闸：
    //  - PiP 从未由系统起来过（首次打开/在 App 内看全屏）→ 绝不主动 start，
    //    等用户上滑进后台由 autoInline 起横屏窗；
    //  - pipEverActivated=YES（曾进过 PiP，来电中断后恢复）→ 放行，保住 1.9.0 来电恢复。
    if (self.fullscreenMode && !self.pipEverActivated) {
        RTSPLog(@"[PiP] 全屏模式：未进过 PiP，不主动起窗（等上滑 autoInline）");
        return;
    }

    UIApplicationState appState = [UIApplication sharedApplication].applicationState;
    BOOL possible = self.pipController.isPictureInPicturePossible;
    NSInteger layerStatus = (NSInteger)self.displayLayer.status;
    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval elapsed = (self.launchTime > 0) ? (now - self.launchTime) : 999;

    // 逐道守卫收集"为什么还不能启动"，只在原因变化时打一条日志：
    // 这样日志里能直接看到 PiP 被卡在哪一步，又不会被 0.25s 心跳刷爆。
    NSString *reason = nil;
    BOOL rendering = (layerStatus == (NSInteger)AVQueuedSampleBufferRenderingStatusRendering);
    if (appState != UIApplicationStateActive) {
        reason = @"App 非 Active";
    } else if (!possible) {
        reason = @"possible=false";
    } else if (!rendering && elapsed < 3.0) {
        reason = @"图层未渲染";
    } else if (now < self.nextStartEarliest) {
        reason = @"退避中";
    } else if (now - self.lastStartAttempt < 0.2) {
        reason = @"同刻去重";
    }

    if (reason) {
        if (![reason isEqualToString:self.lastBlockReason]) {
            self.lastBlockReason = reason;
            RTSPLog(@"[PiP] 暂不启动：%@（t=%.2fs appState=%ld possible=%d layer=%ld A=%ld）",
                    reason, elapsed, (long)appState, possible, (long)layerStatus,
                    (long)self.startAttemptCount);
        }
        return;
    }
    if (self.lastBlockReason) {
        self.lastBlockReason = nil;
        RTSPLog(@"[PiP] 守卫全部放开 → 准备调用 start（t=%.2fs）", elapsed);
    }

    self.isStarting = YES;
    self.lastStartAttempt = now;
    self.startCallTime = now;
    self.startAttemptCount++;
    [self.pipController startPictureInPicture];
    RTSPLog(@"[PiP] 第 %ld 次 startPictureInPicture（t=%.2fs possible=%d layer=%ld 连续失败=%ld）",
            (long)self.startAttemptCount, elapsed, possible, (long)layerStatus,
            (long)self.consecutiveFailures);
    RTSPLogFlush();   // 起窗前落盘：万一系统在起窗瞬间崩溃，日志能留下现场

    // didStart / failedToStart 会清 isStarting；这里 1.5s 兜底，防止回调丢失把状态锁死
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        weakSelf.isStarting = NO;
    });
}

/// 2.0.1 全屏模式：App 回前台时主动关闭 PiP。
/// 关窗前打 closingForForeground 标记，使随后异步到达的 didStop 被识别为"回前台"，
/// 不投递到状态机的"用户划掉→退出"裁决，App 内 fullscreenLayer 单画面继续播放。
- (void)stopPiPForReturningToForeground {
    if (!self.fullscreenMode) return;                       // 仅全屏模式需要"回前台关窗"
    if (!self.pipController.isPictureInPictureActive) return; // 窗口本就不在，无需处理
    self.closingForForeground = YES;
    RTSPLog(@"[PiP] 全屏模式回前台 → 主动关闭 PiP，保留 App 全屏单画面");
    if (@available(iOS 15.0, *)) {
        [self.pipController stopPictureInPicture];
    }
    RTSPLogFlush();
}

- (void)stop {
    [self.hudTimer invalidate];
    self.hudTimer = nil;
    [self hideHUD];
    if (self.pipController) {
        @try {
            [self.pipController removeObserver:self forKeyPath:@"pictureInPicturePossible"];
        } @catch (__unused NSException *e) {}
    }
    if (self.pipController.isPictureInPictureActive) {
        [self.pipController stopPictureInPicture];
    }
    self.pipController.delegate = nil;
    // 不置 nil、不销毁：PiP 关窗与系统代理的清理是异步的，提前释放会让代理在后续回调里
    // 访问已释放对象（本次闪退栈里的 avkit_sampleBufferDisplayLayerPlayerController 就是这种悬空引用）。
    // 整条旧管线的对象挂到静态数组里养老，换地址时也不会有代价（一次最多几个对象）。
    static NSMutableArray *retired;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ retired = [NSMutableArray array]; });
    if (self.pipController) [retired addObject:self.pipController];
    if (self.contentSource) [retired addObject:self.contentSource];
    [retired addObject:self.displayLayer];

    // 换地址会重建管线：把旧送帧层和黑遮罩从承载 view 上摘掉，否则残留在屏幕上
    [self.displayLayer removeFromSuperlayer];
    [self.fullscreenBackdrop removeFromSuperlayer];
    // 2.0.3：容器是 fullscreenLayer 的父层，从 view 上摘容器即可连带摘掉显示层
    [self.zoomContainer removeFromSuperlayer];
    [self.fullscreenLayer removeFromSuperlayer];
    [self.blackMask removeFromSuperview];
    self.blackMask = nil;
    // 2.0.3：换地址重建时缩放状态归零，避免重开后残留上次的放大倍率
    self.zoomScale = 1.0;
    self.zoomPan = CGPointZero;
    self.pinchLastScale = 1.0;
    self.pinchLastCenter = CGPointZero;
    // 2.0.2：一并摘掉缩放手势，避免换地址重建后旧手势 target 悬空/叠加
    UIView *host = self.hostView;
    if (host) {
        if (self.zoomPinch)    [host removeGestureRecognizer:self.zoomPinch];
        if (self.zoomPanG)     [host removeGestureRecognizer:self.zoomPanG];
        if (self.zoomResetTap) [host removeGestureRecognizer:self.zoomResetTap];
    }
    self.zoomPinch = nil;
    self.zoomPanG = nil;
    self.zoomResetTap = nil;
}

- (BOOL)isActive {
    return self.pipController.isPictureInPictureActive;
}

- (BOOL)readyForMoreMediaData {
    return self.displayLayer.isReadyForMoreMediaData;
}

- (void)restartIfNeeded {
    // 兼容旧调用：等于强制拉起（后台恢复/中断恢复场景）
    self.pipTryCount = 0;
    [self ensurePiPActive:YES];
}

- (void)recoverOnAppActive {
    if (self.pipController.isPictureInPictureActive) {
        RTSPLog(@"[PiP] recoverOnAppActive: 仍激活，无需恢复");
        return;
    }
    RTSPLog(@"[PiP] recoverOnAppActive: PiP 未激活，靠持续送帧恢复（不主动 flush，避免丢参考帧卡死）");
    self.pipTryCount = 0;
    // 不主动 flush：拉流/解码一直在跑，displayLayer 持续有新帧。
    // 只在 renderPixelBuffer 里按 requiresFlushToResumeDecoding 按需 flush。
    // 延迟 1.2 秒，等新帧送入 displayLayer、possible 变为 true
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 1.2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [weakSelf ensurePiPActive:YES];
    });
}

/// 每次回前台重置"自动退后台只做一次"的标记：
/// 否则用户在后台关过窗、后来重新点图标出窗，窗口就不会再自动缩回桌面了。
- (void)resetAutoSuspend {
    self.autoSuspendDone = NO;
}

#pragma mark - 自动退后台（一闪而过 → 桌面 + 悬浮窗）
- (void)pictureInPictureControllerDidStartPictureInPicture:(AVPictureInPictureController *)controller {
    self.isStarting = NO;
    self.pipTryCount = 0;
    self.startRetryCount = 0;
    self.consecutiveFailures = 0;
    self.nextStartEarliest = 0;
    // 2.0.0：标记 PiP 已由系统起来过，之后来电中断恢复允许主动 ensure
    self.pipEverActivated = YES;

    NSTimeInterval now = CACurrentMediaTime();
    NSTimeInterval total = (self.launchTime > 0) ? (now - self.launchTime) : 0;
    RTSPLog(@"[PiP] ✅ didStart —— 悬浮窗已出现（启动总耗时 %.2fs）", total);
    (void)now;
    RTSPLogFlush();

    // 窗口已出：现在才激活音频会话（不跟 PiP 启动抢系统资源）
    if (self.onDidStart) self.onDidStart();

    // 心跳停止（已在跑）；HUD：正常速度立刻消失，慢了就留 2.2s 供截图
    [self.hudTimer invalidate];
    self.hudTimer = nil;
    BOOL slow = (total > 1.5);
    if (slow) {
        [self showStageSummary:total];
    } else {
        [self hideHUD];
    }

    // 2.0.0 全屏模式：PiP 由用户上滑进后台触发，App 本就已退后台，不再主动模拟 Home 键
    if (self.fullscreenMode) return;

    if (!self.autoSuspendDone) {
        self.autoSuspendDone = YES;
        __weak typeof(self) weakSelf = self;
        // 0.45s：等 PiP 的起窗动画走完再挂起 App。太快挂起会让系统 PiP 适配器在
        // "App 已经不在前台、窗口还没真正建立"的夹缝里更新状态（本次闪退就发生在这个夹缝）。
        // H1 静默：承载层已离屏，用户看不到界面，0.12s 就够起窗稳定；保留 0.45s 保险以免夹缝闪退。
        NSTimeInterval delay = self.silentMode ? 0.18 : 0.45;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf suspendWhenPiPStable:0];
        });
    }
}

/// 只在 PiP 确实处于激活状态时才挂起 App；未激活就等窗口真正起来（最多 2s）
- (void)suspendWhenPiPStable:(NSInteger)tries {
    if (self.pipController.isPictureInPictureActive) {
        [self trySendToBackgroundAttempt:0];
        return;
    }
    if (tries >= 4) {   // 1.3s 仍未激活：不强行挂起，避免把 App 和半成品窗口一起扔到后台
        RTSPLog(@"[PiP] PiP 尚未激活，跳过自动退后台（保持前台）");
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [weakSelf suspendWhenPiPStable:tries + 1];
    });
}

/// 第 N 轮：取第 N 个"确实存在"的私有 SEL 调用；SEL 用尽后走 HID；都失败则上屏提示
- (void)trySendToBackgroundAttempt:(NSInteger)attempt {
    UIApplication *app = [UIApplication sharedApplication];
    if (app.applicationState == UIApplicationStateBackground) return;   // 已经退到后台了

    NSString *selName = [self suspendSelectorAtIndex:attempt];
    if (selName) {
        BOOL ok = [selName hasSuffix:@":"] ? TPCallBoolArg(app, selName, NO)
                                           : TPCallNoArg(app, selName);
        self.suspendTrace = [(self.suspendTrace ?: @"") stringByAppendingFormat:@"%@:%d ", selName, ok];
        RTSPLog(@"[PiP] 退后台第 %ld 轮 → %@ (%d)", (long)attempt + 1, selName, ok);
        RTSPLogFlush();
    } else if (!self.hidTried) {
        self.hidTried = YES;
        BOOL ok = [self postHIDHomeKeyEvent];
        self.suspendTrace = [(self.suspendTrace ?: @"") stringByAppendingFormat:@"hid:%d ", ok];
        RTSPLog(@"[PiP] 退后台兜底 → HID Home (%d)", ok);
    } else {
        [self showSuspendFailureNote];
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if ([UIApplication sharedApplication].applicationState == UIApplicationStateBackground) {
            RTSPLog(@"[PiP] ✅ 已退到后台（第 %ld 轮生效）", (long)attempt + 1);
            return;
        }
        [weakSelf trySendToBackgroundAttempt:attempt + 1];
    });
}

/// 返回第 index 个"系统上确实存在"的候选 SEL；index 越界返回 nil
- (NSString *)suspendSelectorAtIndex:(NSInteger)index {
    UIApplication *app = [UIApplication sharedApplication];
    NSInteger found = -1;
    for (NSString *name in TPSuspendSelectors()) {
        if (![app respondsToSelector:NSSelectorFromString(name)]) continue;
        found++;
        if (found == index) return name;
    }
    return nil;
}

#pragma mark - HID 模拟 Home 键（兜底手段）

/// 通过 IOKit 私有符号派发 Home 键事件（Consumer Page 0x0C / Menu 0x40，兜底再发 0x223）
- (BOOL)postHIDHomeKeyEvent {
    static void *iokit = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        iokit = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    });
    if (!iokit) return NO;

    typedef TPHIDClientRef (*CreateClientFn)(CFAllocatorRef);
    typedef TPHIDEventRef (*CreateKeyFn)(CFAllocatorRef, uint64_t, uint32_t, uint32_t, Boolean, uint32_t);
    typedef void (*DispatchFn)(TPHIDClientRef, TPHIDEventRef);

    CreateClientFn createClient = (CreateClientFn)dlsym(iokit, "IOHIDEventSystemClientCreate");
    CreateKeyFn createKey = (CreateKeyFn)dlsym(iokit, "IOHIDEventCreateKeyboardEvent");
    DispatchFn sendEvent = (DispatchFn)dlsym(iokit, "IOHIDEventSystemClientDispatchEvent");
    if (!createClient || !createKey || !sendEvent) return NO;

    TPHIDClientRef client = createClient(kCFAllocatorDefault);
    if (!client) return NO;

    uint32_t usages[2] = {0x40, 0x223};   // kHIDUsage_Csmr_Menu / kHIDUsage_Csmr_ACHome
    for (int i = 0; i < 2; i++) {
        TPHIDEventRef down = createKey(kCFAllocatorDefault, mach_absolute_time(), 0x0C, usages[i], true, 0);
        if (down) sendEvent(client, down);
        TPHIDEventRef up = createKey(kCFAllocatorDefault, mach_absolute_time(), 0x0C, usages[i], false, 0);
        if (up) sendEvent(client, up);
    }
    return YES;
}

/// 所有手段都失败：屏幕中央闪一行小字，把探测结果带出来（用户截图即可定位）
/// 同样只用 CATextLayer，避免 Auto Layout 在视频队列提交事务时被后台线程求解
- (void)showSuspendFailureNote {
    UIView *host = self.hostView;
    if (!host) return;
    NSString *detail = self.suspendTrace.length ? self.suspendTrace : @"none";
    RTSPLog(@"[PiP] 自动退后台全部失败：%@", detail);

    CGFloat scale = [UIScreen mainScreen].scale;
    CGFloat w = host.bounds.size.width - 32;
    CATextLayer *layer = [CATextLayer layer];
    layer.contentsScale = scale;
    layer.fontSize = 12;
    layer.alignmentMode = kCAAlignmentCenter;
    layer.foregroundColor = [UIColor colorWithWhite:0.95 alpha:1.0].CGColor;
    layer.string = [NSString stringWithFormat:@"自动退后台未生效 %@", detail];
    layer.frame = CGRectMake(16, (host.bounds.size.height - 20) / 2, w, 20);
    [host.layer addSublayer:layer];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [layer removeFromSuperlayer];
    });
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller
       failedToStartPictureInPictureWithError:(NSError *)error {
    self.isStarting = NO;
    self.lastPiPErrorCode = error.code;
    self.consecutiveFailures++;

    // 指数退避：0.5 / 1 / 2 / 4 / 8 秒。绝不连续硬怼 —— 那会触发系统的拒绝保护，
    // 越试越失败，最终把真正可行的窗口也错过（v21 的 A12 E-1003 就是这么来的）。
    NSTimeInterval backoff[] = {0.5, 1.0, 2.0, 4.0, 8.0};
    NSInteger idx = MIN(self.consecutiveFailures - 1, 4);
    NSTimeInterval delay = backoff[idx < 0 ? 0 : idx];
    self.nextStartEarliest = CACurrentMediaTime() + delay;

    RTSPLog(@"[PiP] ❌ failedToStart: domain=%@ code=%ld %@（连续 %ld 次，退避 %.1fs，A=%ld）",
            error.domain, (long)error.code, error.localizedDescription,
            (long)self.consecutiveFailures, delay, (long)self.startAttemptCount);
    RTSPLogFlush();
    [self refreshHUD];

    // 连续失败两次就换一个全新的控制器：同一实例被系统拒绝后不会自愈。
    if (self.consecutiveFailures >= 2) {
        [self rebuildPiPController];
    }
}
/// 2.0.1：用户点 PiP 小窗的"展开/返回 App"按钮时系统回调。
/// 标记本次 stop 为"回前台"，使紧随的 didStop 不裁决为用户关窗退出；
/// App 全屏层本就一直在渲染，直接回调 restored=YES 即可回到单画面。
- (void)pictureInPictureController:(AVPictureInPictureController *)controller
restoreUserInterfaceForPictureInPictureStopWithCompletionHandler:(void (^)(BOOL restored))completionHandler {
    RTSPLog(@"[PiP] 用户点展开按钮返回 App → 恢复全屏单画面，不退出");
    self.closingForForeground = YES;
    RTSPLogFlush();
    if (completionHandler) completionHandler(YES);
}

- (void)pictureInPictureControllerDidStopPictureInPicture:(AVPictureInPictureController *)controller {
    self.isStarting = NO;
    UIApplicationState appState = [UIApplication sharedApplication].applicationState;

    // 2.0.1：本次 didStop 若由"回前台主动关窗"触发，消费标记并直接返回。
    // 绝不投递到状态机——否则会被裁成"用户划掉×"→ exit(0)，
    // 表现就是"一点开 App 就闪退/退出"。App 全屏层一直在渲染，无需其它动作。
    if (self.closingForForeground) {
        self.closingForForeground = NO;
        RTSPLog(@"[PiP] didStop：识别为回前台主动关窗 → 跳过退出裁决，App 继续全屏播放");
        RTSPLogFlush();
        return;
    }

    // 1.1.6：后台关窗后回前台仍要自动起窗+自动缩小（核心功能），不再记为"用户主动关闭"。
    RTSPLog(@"[PiP] didStop (appState=%ld) —— 不 flush，等回前台自动恢复", (long)appState);
    RTSPLogFlush();
    // 关键修复（画面卡死根因）：
    //  1) 绝不主动 flush —— flush 会清空参考帧队列，恢复后新进的多是 P 帧，
    //     要等下一个 IDR 才能显示，就是"划掉再开卡死"的直接原因；
    //     解码/送帧一直在后台跑，队列里始终有帧，flush 纯属破坏。
    //  2) 绝不重置 PTS —— 时间戳回退会让后续帧被判为"过期帧"丢弃。
    //  3) 不在这里 startPictureInPicture：后台 iOS 硬性禁止（实测 failedToStart），
    //     统一等 applicationDidBecomeActive → recoverOnAppActive 恢复。
    // L：关窗——通知 AppDelegate 延迟 exit(0)，下次点图标为全新进程冷启动。异步弹到下一个 runloop，
    // 绝不在 AVKit 关窗回调栈里同步做退出（那样会触发已知的悬空引用闪退）。
    if (self.onDidStop) {
        void (^cb)(void) = self.onDidStop;
        dispatch_async(dispatch_get_main_queue(), ^{ cb(); });
    }
}

#pragma mark - AVPictureInPictureSampleBufferPlaybackDelegate（直播：无时间轴/不可跳转）
- (void)pictureInPictureController:(AVPictureInPictureController *)controller setPlaying:(BOOL)playing {
    // 直播常播，无需响应暂停
}
- (CMTimeRange)pictureInPictureControllerTimeRangeForPlayback:(AVPictureInPictureController *)controller {
    // 直播无时间轴：给一个足够大的范围（10 年），等效无限
    return CMTimeRangeMake(kCMTimeZero, CMTimeMakeWithSeconds(315360000, 1));
}
- (BOOL)pictureInPictureControllerIsPlaybackPaused:(AVPictureInPictureController *)controller {
    return NO;
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller
         didTransitionToRenderSize:(CMVideoDimensions)newRenderSize {
    // PiP 尺寸变化，直播源无需处理
}
- (void)pictureInPictureController:(AVPictureInPictureController *)controller
                   skipByInterval:(CMTime)skipInterval
                completionHandler:(void (^)(void))completionHandler {
    // 直播不可跳转，立即回调
    if (completionHandler) completionHandler();
}

- (void)dealloc {
    if (_pipController) {
        @try {
            [_pipController removeObserver:self forKeyPath:@"pictureInPicturePossible"];
        } @catch (__unused NSException *e) {}
    }
    if (_pendingPixelBuffer) {
        CVPixelBufferRelease(_pendingPixelBuffer);
        _pendingPixelBuffer = NULL;
    }
}

@end
