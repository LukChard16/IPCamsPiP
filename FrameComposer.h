#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
@class RoiConfig;

/// 1.4.0 放大窗每帧合成器。
/// 输入硬解 CVPixelBuffer(420YpCbCr8BiPlanarVideoRange)，输出同尺寸新帧：
///   全景照常显示 + 左下角叠加放大窗(斜框转正·规格4) + 放大窗底部贴源视频真实时间条。
/// 全程 vImage 双平面仿射/缩放，参数按源帧尺寸比例计算，不写死像素。
@interface FrameComposer : NSObject

/// 2.0.11：更新取景框运行时配置，下一帧自动重算仿射矩阵（线程安全）。
- (void)setConfig:(RoiConfig *)config;

/// 源帧尺寸变化时调用：预计算放大窗矩形、斜框仿射矩阵、时间条坐标。
/// 线程：解码线程内串行调用。
- (void)prepareForWidth:(int)w height:(int)h;

/// 合成一帧，返回新 CVPixelBuffer（调用者负责 CFRelease）。
/// 返回 NULL 表示失败，调用方应退回原帧（防黑屏）。
- (CVPixelBufferRef)composeFrame:(CVPixelBufferRef)src;

/// 2.0.9 双画面：输出独立的 PiP 放大帧（只含斜框转正放大 + 时间条，无全景）。
/// 目标分辨率按源档固定：4K(w>=2000)→1920×1080，720p→1280×720，均为 16:9 等比。
/// 返回新 CVPixelBuffer（调用者负责 CFRelease）；NULL 表示失败，调用方退回原帧。
- (CVPixelBufferRef)composeZoomFrame:(CVPixelBufferRef)src;

@end
