#import <Foundation/Foundation.h>

/// RTSP 纯解封装拉流（avformat，不含软解）。输出 H.265 Annex-B packet 与 SPS/PPS/VPS 参数集。
@interface RTSPPuller : NSObject

/// 收到 H.265 NAL 数据（Annex-B，含 start code）。isKeyFrame 表示含 IDR。
@property (nonatomic, copy) void (^onPacket)(const uint8_t *data, size_t len, BOOL isKeyFrame);
/// 收到参数集回调（hvcC 解析出的 VPS/SPS/PPS，Annex-B 格式），在首帧前触发。
@property (nonatomic, copy) void (^onParameterSets)(NSData *vps, NSData *sps, NSData *pps);
/// 音频格式回调（在首帧解码前触发）：sampleRate, channels（已是 avcodec 解码输出的 PCM 格式）
@property (nonatomic, copy) void (^onAudioFormat)(int sampleRate, int channels);
/// 解码后的 S16 交错 PCM 回调（avcodec 解 AAC/G711 → PCM）
@property (nonatomic, copy) void (^onAudioPCM)(const uint8_t *data, size_t len);
/// 无音频流回调（V1.3.0）：此流没有音轨，App 应启动静音 AudioQueue 保持 PiP 后台保活
@property (nonatomic, copy) void (^onNoAudio)(void);
/// 错误回调（致命/一次性错误，仅记录）
@property (nonatomic, copy) void (^onError)(NSString *msg);
/// 可重试断流回调（R2 重构）：open/读包失败、EOF、超时都走这里。
/// 由协调器决定指数退避重连；拉流线程会在回调后正常退出，重连时由协调器新建实例。
@property (nonatomic, copy) void (^onDisconnect)(NSString *msg);
/// 阶段回调（开流/流信息/首包），仅用于启动耗时上屏诊断
@property (nonatomic, copy) void (^onStage)(NSString *stage);
/// 首个视频包到达回调（R2 重构）：协调器据此把状态机从 Connecting 推进到 Playing。
@property (nonatomic, copy) void (^onFirstPacket)(void);

- (instancetype)initWithURL:(NSString *)url;
- (void)start;
- (void)stop;

@end
