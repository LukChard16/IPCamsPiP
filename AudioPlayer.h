#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudioTypes.h>

/// RTSP 音频播放器：RTSPPuller 已用 avcodec 解出 S16 PCM，这里只负责 AudioQueue 播放，保持 AVAudioSession 活跃（PiP 后台保活）
@interface AudioPlayer : NSObject

/// 配置 PCM 格式（收到首个解码帧时调用）
- (void)configureSampleRate:(int)sampleRate channels:(int)channels;
/// 送解码后的 S16 交错 PCM
- (void)feedPCM:(const uint8_t *)data length:(size_t)len;
/// 开始播放（AudioQueue 预热 + 播放静音帧，立即让会话进入播放态）
- (void)start;
- (void)stop;

/// 是否已成功配置并播放
@property (nonatomic, assign, readonly) BOOL isReady;

@end
