#import "StreamCoordinator.h"
#import "RTSPPuller.h"
#import "H265Decoder.h"
#import "PiPRenderer.h"
#import "AudioPlayer.h"
#import "BoundedFrameQueue.h"
#import "RTSPLog.h"
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

@interface StreamCoordinator () <PipelineStateDelegate>
@property (nonatomic, strong) RTSPPuller *puller;
@property (nonatomic, strong) H265Decoder *decoder;
@property (nonatomic, strong) PiPRenderer *pip;
@property (nonatomic, strong) AudioPlayer *audioPlayer;
@property (nonatomic, strong) BoundedFrameQueue *frameQueue;
@property (nonatomic, strong) PipelineState *stateMachine;

@property (nonatomic, copy) NSString *url;
@property (nonatomic, assign) NSTimeInterval launchTime;
@property (nonatomic, assign) BOOL silentMode;
@property (nonatomic, assign) BOOL audioSessionConfigured;
@property (nonatomic, assign) BOOL hasBeenBackground;

// —— 断流重连（策略 a）——
@property (nonatomic, assign) NSInteger reconnectAttempt;      // 连续重连次数
@property (nonatomic, strong) dispatch_source_t reconnectTimer; // 退避定时器
@property (nonatomic, assign) BOOL stopRequested;              // 是否已请求停止（阻止在途重连回调）
@property (nonatomic, assign) BOOL pullerIsConnecting;         // 本次 open_input 是否在途（防止重复重连）

// —— 渲染泵（有界队列消费者）——
@property (nonatomic, strong) dispatch_source_t renderPump;
@property (nonatomic, assign) BOOL firstFrameMarked;
@end

@implementation StreamCoordinator

- (instancetype)init {
    self = [super init];
    if (self) {
        _stateMachine = [[PipelineState alloc] init];
        _stateMachine.delegate = self;
        // 1.9.0 重构：PiP 存活事件统一投递给状态机，退出/挂起/恢复只由它裁决。
        _pipSession = [[PiPSession alloc] init];
        _pipSession.delegate = self;
    }
    return self;
}

#pragma mark - 启动 / 停止

- (void)startWithURL:(NSString *)url
            hostView:(UIView *)hostView
          launchTime:(NSTimeInterval)launchTime
         silentMode:(BOOL)silentMode {
    RTSPLog(@"[协调器] ---- 启动管线 ----");
    [self stop];   // 幂等：先清掉旧管线
    self.stopRequested = NO;
    self.url = url;
    self.launchTime = launchTime;
    self.silentMode = silentMode;
    self.reconnectAttempt = 0;
    self.firstFrameMarked = NO;

    // 音频会话在启动早期激活（PiP possible 依赖 active playback 会话）
    [self activateAudioSession];

    // 有界帧队列先建好：decoder 回调可能在首帧像素到达时同步访问它
    self.frameQueue = [[BoundedFrameQueue alloc] initWithCapacity:3];

    // 1) PiP 承载层
    // 2.0.0：非静默启动 = 全屏模式（App 内全屏看旋转后的画面，上滑进后台由系统起横屏 PiP）；
    // 静默启动（外部 App 调 rtsppip://?silent=1）保持原样：承载层移屏、主动起窗、自动退后台。
    self.pip = [[PiPRenderer alloc] init];
    self.pip.launchTime = self.launchTime;
    self.pip.silentMode = self.silentMode;
    self.pip.fullscreenMode = !self.silentMode;
    __weak typeof(self) weakSelf = self;
    self.pip.onDidStart = ^{
        [weakSelf activateAudioSession];
        // 事件投递给状态机：窗口真正起来了 → Active。
        [weakSelf.pipSession postEvent:PiPSessionEventDidStart];
    };
    // 代际标记：只有"当前这一代"PiPRenderer 的 didStop 才算用户关窗。
    // 换地址/重开时旧实例的 didStop 可能异步晚到，那时 stopRequested 已被重置为 NO，
    // 单靠 stopRequested 过滤会漏掉 → 误判为用户关窗 → 误退出。用闭包捕获本代实例指针精确过滤。
    PiPRenderer *thisGeneration = self.pip;
    self.pip.onDidStop = ^{
        // 1.9.0 重构：didStop 不再直接 exit。交给 PiPSession 裁决：
        //  中断中（来电）→ 挂起不退出；非中断（用户划掉）→ 通知退出。
        if (weakSelf.stopRequested || weakSelf.pip != thisGeneration) {
            RTSPLog(@"[协调器] 非当前管线/主动停止中的 didStop，忽略（非用户关窗）");
            return;
        }
        RTSPLog(@"[协调器] PiP didStop → 投递给状态机裁决");
        [weakSelf.pipSession postEvent:PiPSessionEventDidStop];
    };
    [self.pip attachToView:hostView];

    // 2) H.265 解码器
    self.decoder = [[H265Decoder alloc] init];
    self.decoder.onError = ^(NSString *msg) {
        RTSPLog(@"[解码器错误] %@", msg);
    };
    self.decoder.onHardDecoderReady = ^{
        [weakSelf.pip enableComposition];
    };
    // R2 核心：解码输出不再直灌 PiP，改入有界队列；渲染泵按背压取最新帧。
    self.decoder.onPixelBuffer = ^(CVPixelBufferRef pb) {
        [weakSelf.frameQueue enqueue:pb];
        if (!weakSelf.firstFrameMarked) {
            weakSelf.firstFrameMarked = YES;
            [weakSelf.pip markStage:@"首帧"];
        }
    };
    self.decoder.onFormatDescriptionReady = ^(CMVideoFormatDescriptionRef fmtDesc) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf.pip primeWithFormatDescription:fmtDesc];
        });
    };

    // 3) 渲染泵（追帧：消费者落后时一步跳到最新帧）
    [self startRenderPump];

    // 4) 音频播放器
    self.audioPlayer = [[AudioPlayer alloc] init];

    // 5) 拉流
    [self createPuller];

    // 6) 管线状态机：Idle → Connecting
    [self.stateMachine transitionTo:PipelineStateConnecting event:PipelineEventStart];
    // 7) PiP 生命周期状态机：重置到 Starting（换地址重开时，从 Closed→Starting）
    [self.pipSession postEvent:PiPSessionEventStart];
    RTSPLog(@"[协调器] ---- 管线已发起 ----");
}

/// 创建（或重连时重建）拉流实例并接线。保留 decoder/pipeline/PiP，只换 puller。
- (void)createPuller {
    RTSPPuller *puller = [[RTSPPuller alloc] initWithURL:self.url];
    self.puller = puller;
    __weak typeof(self) weakSelf = self;
    puller.onStage = ^(NSString *stage) {
        [weakSelf.pip markStage:stage];
    };
    puller.onParameterSets = ^(NSData *vps, NSData *sps, NSData *pps) {
        RTSPLog(@"[参数集] VPS=%lu SPS=%lu PPS=%lu → 配置硬解器",
                (unsigned long)vps.length, (unsigned long)sps.length, (unsigned long)pps.length);
        [weakSelf.pip markStage:@"参数集"];
        [weakSelf.decoder configureWithVPS:vps SPS:sps PPS:pps];
    };
    // 首包 → Playing
    puller.onFirstPacket = ^{
        if ([weakSelf.stateMachine current] == PipelineStateConnecting) {
            [weakSelf.stateMachine transitionTo:PipelineStatePlaying event:PipelineEventFirstFrame];
            weakSelf.reconnectAttempt = 0;   // 连上即重置退避阶梯
        }
    };
    puller.onError = ^(NSString *msg) {
        RTSPLog(@"[拉流错误] %@", msg);
    };
    // 断流 → 协调器重连（策略 a）
    puller.onDisconnect = ^(NSString *msg) {
        [weakSelf handleDisconnect:msg];
    };
    puller.onPacket = ^(const uint8_t *data, size_t len, BOOL isKeyFrame) {
        [weakSelf.decoder decodeH265Data:data length:len keyFrame:isKeyFrame];
    };
    puller.onAudioFormat = ^(int sampleRate, int channels) {
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
        [weakSelf.audioPlayer configureSampleRate:sampleRate channels:channels];
        [weakSelf.audioPlayer start];
        RTSPLog(@"[音频] 真音频接入 → 会话播放态，PiP 可后台保活");
    };
    puller.onAudioPCM = ^(const uint8_t *data, size_t len) {
        [weakSelf.audioPlayer feedPCM:data length:len];
    };
    puller.onNoAudio = ^{
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
        [weakSelf.audioPlayer configureSampleRate:16000 channels:1];
        [weakSelf.audioPlayer start];
        RTSPLog(@"[音频] 无音轨 → 静音 AudioQueue 保活");
    };

    self.pullerIsConnecting = YES;
    [puller start];
}

- (void)stop {
    RTSPLog(@"[协调器] 停止整条管线");
    self.stopRequested = YES;
    [self cancelReconnectTimer];
    [self stopRenderPump];

    if (self.puller) { [self.puller stop]; self.puller = nil; }
    if (self.pip) { [self.pip stop]; self.pip = nil; }
    if (self.audioPlayer) { [self.audioPlayer stop]; self.audioPlayer = nil; }
    if (self.frameQueue) { [self.frameQueue clear]; self.frameQueue = nil; }
    self.decoder = nil;

    [self.stateMachine transitionTo:PipelineStateStopped event:PipelineEventStop];
}

- (BOOL)isRunning {
    return self.stateMachine.current != PipelineStateIdle &&
           self.stateMachine.current != PipelineStateStopped;
}

- (PipelineStateValue)currentState {
    return self.stateMachine.current;
}

- (PiPRenderer *)currentRenderer {
    return self.pip;
}

#pragma mark - 渲染泵（有界队列消费者）

- (void)startRenderPump {
    [self stopRenderPump];
    __weak typeof(self) weakSelf = self;
    dispatch_queue_t q = dispatch_queue_create("com.rtsp.pippip.renderpump", DISPATCH_QUEUE_SERIAL);
    self.renderPump = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    uint64_t interval = (uint64_t)(1.0 / 30.0 * NSEC_PER_SEC);   // 30Hz 泵
    dispatch_source_set_timer(self.renderPump, dispatch_walltime(NULL, 0), interval,
                              (uint64_t)(0.005 * NSEC_PER_SEC));
    dispatch_source_set_event_handler(self.renderPump, ^{
        [weakSelf pumpOneFrame];
    });
    dispatch_resume(self.renderPump);
}

- (void)stopRenderPump {
    if (self.renderPump) {
        dispatch_source_cancel(self.renderPump);
        self.renderPump = nil;
    }
}

/// 泵一帧：仅当 PiP 送帧层 ready 且管线在运行，取队列最新帧送 PiP；否则本轮跳过（背压/追帧）。
- (void)pumpOneFrame {
    if (self.stopRequested) return;
    if (![self.stateMachine isStreaming]) return;
    PiPRenderer *pip = self.pip;
    BoundedFrameQueue *q = self.frameQueue;
    if (!pip || !q) return;

    // 追帧：取最新一帧、丢弃队列里的旧帧。取帧在串行泵里做，保证帧序。
    CVPixelBufferRef pb = [q dequeueLatestAndDiscardOlder];
    if (!pb) return;

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        // 背压检查放到主线程、送帧前一刻再做：图层满则丢弃本帧，杜绝排队 block 各自送帧。
        StreamCoordinator *s = weakSelf;
        if (!s || s.stopRequested || s.pip != pip) { CVPixelBufferRelease(pb); return; }
        if (!pip.readyForMoreMediaData) { CVPixelBufferRelease(pb); return; }
        [pip renderPixelBuffer:pb];
        CVPixelBufferRelease(pb);
    });
}

#pragma mark - 断流重连（策略 a）

- (void)handleDisconnect:(NSString *)msg {
    if (self.stopRequested) return;
    RTSPLog(@"[协调器] 断流收到，进入重连流程：%@", msg);
    self.pullerIsConnecting = NO;
    // 清空积压旧帧：恢复后只送新到达的帧，不让几十秒前的旧帧追上来
    [self.frameQueue clear];
    [self.stateMachine transitionTo:PipelineStateReconnecting event:PipelineEventDisconnect];
    [self scheduleReconnect];
}

- (void)scheduleReconnect {
    [self cancelReconnectTimer];
    // 指数退避：0.5/1/2/4/8/8…秒封顶
    NSTimeInterval backoff[] = {0.5, 1.0, 2.0, 4.0, 8.0};
    NSInteger idx = MIN(self.reconnectAttempt, 4);
    NSTimeInterval delay = backoff[idx < 0 ? 0 : idx];
    self.reconnectAttempt++;
    RTSPLog(@"[协调器] 第 %ld 次重连，退避 %.1fs", (long)self.reconnectAttempt, delay);

    __weak typeof(self) weakSelf = self;
    dispatch_queue_t q = dispatch_queue_create("com.rtsp.pippip.reconnect", DISPATCH_QUEUE_SERIAL);
    self.reconnectTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    dispatch_source_set_timer(self.reconnectTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_source_set_event_handler(self.reconnectTimer, ^{
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf reconnectNow];
        });
    });
    dispatch_resume(self.reconnectTimer);
}

- (void)cancelReconnectTimer {
    if (self.reconnectTimer) {
        dispatch_source_cancel(self.reconnectTimer);
        self.reconnectTimer = nil;
    }
}

- (void)reconnectNow {
    if (self.stopRequested) return;
    if (self.pullerIsConnecting) {
        RTSPLog(@"[协调器] 上次开流仍在途，跳过本次重连触发");
        return;
    }
    RTSPLog(@"[协调器] 重连：重建拉流（保留 PiP 窗口与解码会话）");
    if (self.puller) { [self.puller stop]; self.puller = nil; }

    // 重连后若解码会话已停滞（后台被回收），先强制重建，等新 IDR
    if (self.decoder && self.decoder.configured) {
        NSTimeInterval silent = CACurrentMediaTime() - self.decoder.lastOutputTime;
        if (silent > 1.5) {
            RTSPLog(@"[协调器] 重连前重建停滞的解码会话（%.1fs 无帧）", silent);
            [self.decoder rebuildSession];
        }
    }

    [self.stateMachine transitionTo:PipelineStateConnecting event:PipelineEventRetryTick];
    [self createPuller];
}

#pragma mark - PipelineStateDelegate

- (void)pipelineState:(PipelineState *)machine
           didChange:(PipelineStateValue)newState
                from:(PipelineStateValue)oldState
               event:(PipelineEvent)event {
    // 副作用集中在这里：目前主要是日志记录，重连定时器在 handleDisconnect 里已排。
    // 保留此入口，后续任何"状态切换时要做的事"都只加这一处。
    RTSPLog(@"[协调器] 状态副作用：%lu → %lu（事件 %lu）",
            (unsigned long)oldState, (unsigned long)newState, (unsigned long)event);
}

#pragma mark - 生命周期事件

- (void)activateAudioSession {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (!weakSelf.audioSessionConfigured) {
            weakSelf.audioSessionConfigured = YES;
            [session setCategory:AVAudioSessionCategoryPlayback error:nil];
            [[NSNotificationCenter defaultCenter] addObserver:weakSelf
                                                     selector:@selector(audioInterruption:)
                                                         name:AVAudioSessionInterruptionNotification
                                                       object:session];
        }
        [session setActive:YES error:nil];
    });
}

- (void)applicationDidEnterBackground {
    RTSPLog(@"[协调器] 进入后台：保活音频");
    [self.pipSession postEvent:PiPSessionEventEnterBackground];
    self.hasBeenBackground = YES;
    [[AVAudioSession sharedInstance] setActive:YES error:nil];
    if (self.audioPlayer.isReady) [self.audioPlayer start];
    RTSPLogFlush();
}

- (void)applicationDidBecomeActive {
    RTSPLog(@"[协调器] 回前台：检查解码会话与 PiP");
    [self.pipSession postEvent:PiPSessionEventEnterForeground];
    if (!self.hasBeenBackground) return;   // 首次激活，无需恢复
    if (self.decoder && self.decoder.configured) {
        NSTimeInterval silent = CACurrentMediaTime() - self.decoder.lastOutputTime;
        if (silent > 1.5) {
            RTSPLog(@"[协调器] 前台恢复：%.1fs 无帧 → 重建解码会话", silent);
            [self.decoder rebuildSession];
        }
    }
    [self.pip resetAutoSuspend];
    if (!self.silentMode) {
        // 2.0.1 全屏模式：从 PiP 点开 App → 关掉悬浮窗，保留 App 全屏单画面。
        // 不能走 recoverOnAppActive——它 1.2s 后会 ensurePiPActive 把刚关的窗又拉起来，
        // 正是"画中画不消失 + 双重画面"的根因。静默模式保持原恢复逻辑不变。
        RTSPLog(@"[协调器] 全屏模式回前台 → 关闭 PiP，回到单画面");
        [self.pip stopPiPForReturningToForeground];
    } else {
        [self.pip recoverOnAppActive];
    }
}

- (void)handleAudioInterruptionBegan {
    RTSPLog(@"[协调器] 音频中断开始 → 投递状态机（标记来电中）");
    [self.pipSession postEvent:PiPSessionEventAudioBegan];
}

- (void)handleAudioInterruptionEnded {
    RTSPLog(@"[协调器] 音频中断结束 → 投递状态机裁决是否恢复");
    // 恢复音频会话本身与是否重起 PiP 无关：两者都做，但"是否重起 PiP"由状态机决定。
    // 只有处于 Suspended/Interrupted 时状态机才会回调 piPSessionRequestResumePiP。
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0.3 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
        if (weakSelf.audioPlayer.isReady) [weakSelf.audioPlayer start];
        [weakSelf.pipSession postEvent:PiPSessionEventAudioEnded];
    });
}

#pragma mark - PiPSessionDelegate（退出/恢复的唯一执行点）

/// 状态机裁决："非中断的 didStop = 用户手动关窗" → 执行退出。
- (void)piPSessionRequestUserClose:(PiPSession *)session {
    RTSPLog(@"[协调器] 状态机裁决：用户关窗 → 执行退出策略");
    void (^cb)(void) = self.onPiPStoppedByUser;
    if (cb) {
        dispatch_async(dispatch_get_main_queue(), ^{ cb(); });
    }
}

/// 状态机裁决："来电结束 + 之前挂起" → 复用原控制器重新拉起 PiP（绝不重建）。
- (void)piPSessionRequestResumePiP:(PiPSession *)session {
    RTSPLog(@"[协调器] 状态机裁决：来电结束 → 复用原控制器重新拉起 PiP");
    __weak typeof(self) weakSelf = self;
    // 稍等音频会话激活 + displayLayer 恢复渲染，再复用同一控制器起窗。
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 0.5 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        StreamCoordinator *s = weakSelf;
        if (!s || s.stopRequested) return;
        // 若窗口其实还在（来电没停 PiP），ensurePiPActive 内部有 isActive 守卫，幂等无害。
        [s.pip recoverOnAppActive];
    });
}

- (void)audioInterruption:(NSNotification *)note {
    NSInteger type = [note.userInfo[AVAudioSessionInterruptionTypeKey] integerValue];
    if (type == AVAudioSessionInterruptionTypeBegan) {
        [self handleAudioInterruptionBegan];
    } else if (type == AVAudioSessionInterruptionTypeEnded) {
        [self handleAudioInterruptionEnded];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stopRenderPump];
    [self cancelReconnectTimer];
}

@end
