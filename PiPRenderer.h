#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
@class RoiConfig;

/// 系统画中画送帧器（复用 IPCams 反编译架构：AVSampleBufferDisplayLayer + ContentSource）
@interface PiPRenderer : NSObject
/// 把送帧 layer 挂到承载 view（隐藏承载层，用户看不见但 PiP 必须有源）
- (void)attachToView:(UIView *)view;
/// 记录一个启动阶段（开流/流信息/首包/首帧），用于启动耗时上屏诊断
- (void)markStage:(NSString *)name;
/// 用真实视频格式（尺寸/像素格式）立刻送一帧黑占位：
/// 让 PiP 在首个 IDR 到达前就能起窗，且窗口比例天生正确（不会重演"放大到只看到一个角落"）。
- (void)primeWithFormatDescription:(CMVideoFormatDescriptionRef)fmtDesc;
/// 送一帧硬解后的 CVPixelBuffer → PiP
- (void)renderPixelBuffer:(CVPixelBufferRef)pixelBuffer;
/// 1.4.0：硬解接管后开启放大窗逐帧合成（软解阶段不调用，保住秒开）。
/// 线程安全：内部置位，下一帧 renderPixelBuffer 生效。
- (void)enableComposition;
/// 停止 PiP
- (void)stop;
/// 2.0.1 全屏模式：App 回前台时主动关闭 PiP，保留 App 内单画面继续播放。
/// 内部标记本次关窗为"回 App"，使随后的 didStop 不被误判为用户划掉×而退出 App。
- (void)stopPiPForReturningToForeground;
/// 统一的安全启动入口：内部去重（2秒节流 + isStarting 锁）。所有"需要拉起 PiP"的场景都走这里。
/// force 参数保留兼容（当前实现中 didStop/回前台都会尝试恢复，不再区分前台主动关闭）。
- (void)ensurePiPActive:(BOOL)force;
/// 兼容旧调用的别名（等价于 ensurePiPActive:YES）
- (void)restartIfNeeded;
/// 应用重新激活（didBecomeActive）时调用：若 PiP 未激活则 flush 送帧层并重新拉起，修复"缩小/关闭后再开卡死"
/// v1.1.4：若上一次 didStop 发生在后台（用户点了小窗的关闭/回到 App），本次不再自动起窗，
/// 避免"划掉小窗 → 回 App → 1.5 秒后它自己又弹出来"这种关不掉的行为。
- (void)recoverOnAppActive;
/// 每次回前台重置"自动退后台只做一次"的标记，保证下一次真正起窗后仍能自动缩回桌面
- (void)resetAutoSuspend;
/// H1 静默模式：承载 view 移出屏幕（layer 仍渲染）+ 起窗后立即退后台，用户看不到黑屏跳转
@property (nonatomic, assign) BOOL silentMode;
/// 2.0.0 全屏模式：打开后 App 内全屏显示（视频旋转 90° 铺满竖屏），不起 PiP；
/// 用户上滑回桌面后由系统 autoInline 自动进入横屏 PiP。silentMode 与此互斥。
@property (nonatomic, assign) BOOL fullscreenMode;
/// PiP 是否激活
@property (nonatomic, readonly) BOOL isActive;
/// 送帧层是否可继续接收帧（R2 渲染泵据此背压：NO 时泵跳过本轮，避免堆积）
@property (nonatomic, readonly) BOOL readyForMoreMediaData;
/// PiP 真正起来的回调（AppDelegate 用来在"窗口已出"之后再激活音频会话，避免抢资源）
@property (nonatomic, copy) void (^onDidStart)(void);
/// PiP 被关闭的回调（用户划掉小窗/系统停止）。J 方案：AppDelegate 收到后断开整条管线。
@property (nonatomic, copy) void (^onDidStop)(void);
/// App 启动时刻（CACurrentMediaTime），用于判断"启动 → 出窗"是否异常慢
@property (nonatomic, assign) NSTimeInterval launchTime;

#pragma mark - 2.0.11 取景/旋转调试
/// 取景斜框与全屏旋转角配置；赋值后实时重算全屏几何、贴边边界与 PiP 放大矩阵
@property (nonatomic, strong) RoiConfig *roiConfig;
/// 调试覆盖层打开时暂停 App 内的缩放/拖动/双击手势，退出后恢复
- (void)setZoomGesturesEnabled:(BOOL)enabled;
/// 屏幕点 → 取景基准系(1224×689)坐标（逆容器缩放 + 逆旋转 + 逆等比内接）
- (CGPoint)basePointFromScreenPoint:(CGPoint)p;
/// 取景基准系(1224×689)点 → 屏幕点
- (CGPoint)screenPointFromBasePoint:(CGPoint)bp;
@end
