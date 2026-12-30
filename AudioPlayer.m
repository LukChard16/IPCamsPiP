#import "AudioPlayer.h"
#import "RTSPLog.h"
#import <AudioToolbox/AudioToolbox.h>

/*
 AudioPlayer 只负责播放：RTSPPuller 已用 FFmpeg avcodec 把 AAC/G711 解成 S16 PCM。
 之前用 AudioConverter 直接在 App 内解海康 AAC 全部 PCM=0（cookie/ADTS/剥头都试过），
 改用 avcodec（与 VLC 等普通播放器同源）后解码可靠，这里退化为纯播放层。
*/
@interface AudioPlayer () {
    AudioQueueRef _queue;
    AudioQueueBufferRef _buffers[2];
    AudioStreamBasicDescription _outASBD;
    int _sampleRate;
    int _channels;
    NSMutableData *_pcmBuffer;
    NSLock *_lock;
    BOOL _started;
    BOOL _ready;
    size_t _maxBufBytes;
    size_t _maxPCMBytes;   // PCM 队列上限（约 150ms），超出丢最旧，避免延迟无限累积
    NSUInteger _pcmFeeds;      // 诊断：累计喂入次数
    NSUInteger _pcmBytesTotal; // 诊断：累计喂入字节
    NSUInteger _droppedBytes;  // 诊断：累计因限长丢弃的字节
    NSUInteger _restartCount;  // 诊断：AudioQueue 重启次数
}
@end

@implementation AudioPlayer

- (instancetype)init {
    self = [super init];
    if (self) {
        _pcmBuffer = [NSMutableData data];
        _lock = [[NSLock alloc] init];
        _sampleRate = 16000;
        _channels = 1;
        _started = NO;
        _ready = NO;
    }
    return self;
}

- (BOOL)isReady { return _ready; }

static void aqCallback(void *inUserData, AudioQueueRef inAQ, AudioQueueBufferRef inBuffer) {
    AudioPlayer *self = (__bridge AudioPlayer *)inUserData;
    [self fillBuffer:inBuffer queue:inAQ];
}

- (void)fillBuffer:(AudioQueueBufferRef)buffer queue:(AudioQueueRef)queue {
    UInt32 want = buffer->mAudioDataBytesCapacity;
    UInt32 filled = 0;
    [_lock lock];
    NSUInteger avail = _pcmBuffer.length;
    NSUInteger take = MIN(avail, want);
    if (take > 0) {
        memcpy(buffer->mAudioData, _pcmBuffer.bytes, take);
        filled = (UInt32)take;
        [_pcmBuffer replaceBytesInRange:NSMakeRange(0, take) withBytes:NULL length:0];
    }
    [_lock unlock];
    if (filled < want) {
        memset((uint8_t *)buffer->mAudioData + filled, 0, want - filled);  // 不足补静音，保证会话持续活跃
    }
    buffer->mAudioDataByteSize = want;
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
}

- (void)configureSampleRate:(int)sampleRate channels:(int)channels {
    _sampleRate = sampleRate > 0 ? sampleRate : 16000;
    _channels = channels > 0 ? channels : 1;

    memset(&_outASBD, 0, sizeof(_outASBD));
    _outASBD.mSampleRate = (Float64)_sampleRate;
    _outASBD.mFormatID = kAudioFormatLinearPCM;
    _outASBD.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    _outASBD.mBytesPerPacket = (UInt32)(_channels * 2);
    _outASBD.mFramesPerPacket = 1;
    _outASBD.mBytesPerFrame = (UInt32)(_channels * 2);
    _outASBD.mChannelsPerFrame = (UInt32)_channels;
    _outASBD.mBitsPerChannel = 16;

    // 即使 start 尚未调用，也先设好队列上限，防止边界情况下缓冲无限增长
    _maxPCMBytes = (size_t)_sampleRate * _channels * 2 * 150 / 1000;

    _ready = YES;
    RTSPLog(@"[音频] PCM 播放配置就绪 %dHz %dch S16", _sampleRate, _channels);
}

- (void)feedPCM:(const uint8_t *)data length:(size_t)len {
    if (!_ready || len == 0) return;
    [_lock lock];
    [_pcmBuffer appendBytes:data length:len];
    // 环形限长：缓冲超过上限（≈150ms）就丢掉最旧的数据，让延迟封顶而不是无限增长。
    // 网络包 burst 到达时喂入速度会瞬间超过播放速度(32KB/s)，不限长就会越积越久。
    NSUInteger over = 0;
    if (_maxPCMBytes > 0 && _pcmBuffer.length > _maxPCMBytes) {
        over = _pcmBuffer.length - _maxPCMBytes;
        [_pcmBuffer replaceBytesInRange:NSMakeRange(0, over) withBytes:NULL length:0];
    }
    NSUInteger q = _pcmBuffer.length;
    _pcmFeeds++;
    _pcmBytesTotal += len;
    _droppedBytes += over;
    [_lock unlock];
    (void)q;   // 正式版 RTSPLog 为空宏，避免 unused 警告
    static int qonce = 0;
    static int donce = 0;
    if (qonce++ < 3) RTSPLog(@"[音频] PCM 缓冲 %lu字节 → AudioQueue（上限%zu）", (unsigned long)q, _maxPCMBytes);
    if (over > 0 && donce++ < 3) RTSPLog(@"[音频] 延迟封顶：丢弃最旧 %lu字节", (unsigned long)over);
    // 每 50 次喂入记一条：能看出音频是否持续、有没有大量丢帧（音画不同步的来源）
    if (_pcmFeeds % 50 == 1) {
        RTSPLog(@"[音频] 第 %lu 次喂入 | 累计 %.1fKB | 当前缓冲 %luB | 累计丢弃 %.1fKB | 队列 %@ | 重启 %lu 次",
                (unsigned long)_pcmFeeds, _pcmBytesTotal / 1024.0,
                (unsigned long)q, _droppedBytes / 1024.0,
                _started ? @"运行" : @"停止", (unsigned long)_restartCount);
    }
}

- (void)start {
    if (_started || !_ready) return;
    OSStatus st = AudioQueueNewOutput(&_outASBD, aqCallback, (__bridge void *)self,
                                      NULL, NULL, 0, &_queue);
    if (st != noErr) {
        RTSPLog(@"[音频] AudioQueue 创建失败 status=%d", (int)st);
        return;
    }
    // 低延迟：每个 buffer ≈64ms，共 2 个（排队总量≈128ms），避免启动 prefill 384ms 静音
    _maxBufBytes = (size_t)_sampleRate * _channels * 2 * 64 / 1000;
    if (_maxBufBytes < 1024) _maxBufBytes = 1024;
    // PCM 队列上限 ≈150ms：超过就丢最旧，把端到端延迟封顶在约 300ms 内
    _maxPCMBytes = (size_t)_sampleRate * _channels * 2 * 150 / 1000;
    for (int i = 0; i < 2; i++) {
        AudioQueueAllocateBuffer(_queue, (UInt32)_maxBufBytes, &_buffers[i]);
        [self fillBuffer:_buffers[i] queue:_queue];
    }
    st = AudioQueueStart(_queue, NULL);
    _started = (st == noErr);
    _restartCount++;
    RTSPLog(@"[音频] AudioQueue 启动 %@ (%dHz %dch, buf=%zu×2, PCM上限=%zu) 第 %lu 次 → PiP 后台保活",
            _started ? @"OK" : @"失败", _sampleRate, _channels, _maxBufBytes, _maxPCMBytes,
            (unsigned long)_restartCount);
}

- (void)stop {
    if (_queue) {
        AudioQueueStop(_queue, true);
        AudioQueueDispose(_queue, true);
        _queue = NULL;
    }
    _started = NO;
}

- (void)dealloc {
    [self stop];
}

@end
