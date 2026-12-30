#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>

/// H.265 VideoToolbox 硬解器。输入 Annex-B H.265，输出 CVPixelBuffer。
@interface H265Decoder : NSObject
/// 收到硬解后的像素缓冲（720p），交给 PiP 送帧
@property (nonatomic, copy) void (^onPixelBuffer)(CVPixelBufferRef pixelBuffer);
/// 错误回调
@property (nonatomic, copy) void (^onError)(NSString *msg);
/// 1.4.0：硬解首帧成功接管的信号（只触发一次）。AppDelegate 收到后开启放大窗合成：
/// 软解阶段保持纯全景以不影响秒开，硬解接管后才有算力做逐帧合成。
@property (nonatomic, copy) void (^onHardDecoderReady)(void);
/// 参数集解析完成、format description 就绪（带真实视频尺寸与像素格式）。
/// PiP 用它在首个 IDR 到达前先造一帧同尺寸黑图，实现"先出窗、后出画"，且比例天然正确。
/// 注意：fmtDesc 由解码器持有，回调内不可释放，需要保存时自行 CFRetain。
@property (nonatomic, copy) void (^onFormatDescriptionReady)(CMVideoFormatDescriptionRef fmtDesc);

/// 收到参数集（VPS/SPS/PPS，Annex-B），缓存并建立 decode session
- (void)configureWithVPS:(NSData *)vps SPS:(NSData *)sps PPS:(NSData *)pps;
/// 送一帧 Annex-B H.265 硬解
- (void)decodeH265Data:(const uint8_t *)data length:(size_t)len keyFrame:(BOOL)keyFrame;

/// 用缓存的参数集重建解码会话（App 回前台 / 解码停滞时调用）。内部 2 秒节流，无参数集时静默返回。
- (void)rebuildSession;
/// 是否已配置（有可用会话）
@property (nonatomic, readonly) BOOL configured;
/// 最后一次成功输出帧的时间（CACurrentMediaTime），用于停滞检测
@property (atomic, readonly) NSTimeInterval lastOutputTime;
@end
