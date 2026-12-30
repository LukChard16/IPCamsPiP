#import "H265Decoder.h"
#import "RTSPLog.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <QuartzCore/QuartzCore.h>
#import <unistd.h>
// D1 软解首帧补位：libavcodec HEVC 软解（hevcdec.o 已在 vendor/lib/libavcodec.a 内）
#import <libavcodec/avcodec.h>
#import <libavutil/frame.h>
#import <libavutil/imgutils.h>
#import <libavutil/error.h>

// 前若干字节 hex（调试用）
static NSString * __attribute__((unused)) decHexPrefix(const uint8_t *data, size_t len) {
    size_t n = len < 16 ? len : 16;
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", data[i]];
    if (len > n) [s appendString:@"..."];
    return s;
}

/* 去掉 Annex-B start code（3 或 4 字节），返回裸 NAL 数据范围 */
static void annexb_split(const uint8_t *data, size_t len,
                         NSMutableArray<NSData *> **outNals) {
    NSMutableArray *nals = [NSMutableArray array];
    size_t i = 0;
    size_t start = 0;
    while (i + 2 < len) {
        int sc = 0;
        if (data[i] == 0 && data[i+1] == 0 && data[i+2] == 1) sc = 3;
        else if (i + 3 < len && data[i] == 0 && data[i+1] == 0 && data[i+2] == 0 && data[i+3] == 1) sc = 4;
        if (sc) {
            if (i > start) {
                // 去掉末尾连续 0（可能是 3 字节 start code 前的 trailing zero）。
                // 注意：v1.1.3 曾怀疑这里削掉 1 字节导致 -12909，本地用 ffmpeg 验证过
                // 「削掉末尾 0 的码流仍能完整解出 1080p」，所以这段保留，不再是嫌疑点。
                size_t end = i;
                while (end > start && data[end-1] == 0) end--;
                if (end > start) [nals addObject:[NSData dataWithBytes:data+start length:end-start]];
            }
            i += sc;
            start = i;
        } else {
            i++;
        }
    }
    if (start < len) {
        size_t end = len;
        while (end > start && data[end-1] == 0) end--;
        if (end > start) [nals addObject:[NSData dataWithBytes:data+start length:end-start]];
    }
    *outNals = nals;
}

/* 从 Annex-B 参数集里提取单个 NAL 的裸数据（去 start code） */
static NSData *annexb_single_nal_payload(NSData *annexb) {
    NSMutableArray *nals = nil;
    annexb_split(annexb.bytes, annexb.length, &nals);
    return nals.firstObject;
}

/// HEVC 参数集 NAL：VPS(32) / SPS(33) / PPS(34)
static BOOL tp_isHevcParamSet(NSData *nal) {
    if (nal.length < 2) return NO;
    const uint8_t *b = (const uint8_t *)nal.bytes;
    int t = (b[0] >> 1) & 0x3F;
    return (t == 32 || t == 33 || t == 34);
}

// D1 软解：AVFrame(8bit YUV420P) → CVPixelBuffer(420YpCbCr8BiPlanar)。
// 只处理 8bit 4:2:0（本机摄像头是 yuv420p）；其它格式记日志跳过，交硬解兜底。
static CVPixelBufferRef tp_pixelbuffer_from_avframe(AVFrame *frame) {
    if (!frame || frame->width <= 0 || frame->height <= 0) return NULL;
    int fmt = frame->format;
    if (fmt != AV_PIX_FMT_YUV420P && fmt != AV_PIX_FMT_YUVJ420P) {
        static int once = 0;
        if (once++ < 2) RTSPLog(@"[软解] 不支持的像素格式 fmt=%d，跳过该帧", fmt);
        return NULL;
    }
    int w = frame->width, h = frame->height;
    CVPixelBufferRef px = NULL;
    // G1：PiP 窗口是跨进程合成，帧必须带 IOSurface 才能被合成进程取到像素。
    // 占位帧与硬解帧都带 IOSurface（所以能显示），此前软解帧第4参数传 NULL → 入队但窗口黑屏。
    // 照抄 PiPRenderer 占位帧的 attrs 写法。
    NSDictionary *attrs = @{
        (__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey: @{},
        (__bridge NSString *)kCVPixelBufferPixelFormatTypeKey:
            @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
    };
    CVReturn cr = CVPixelBufferCreate(kCFAllocatorDefault, w, h,
                                      kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                      (__bridge CFDictionaryRef)attrs, &px);
    if (cr != kCVReturnSuccess || !px) return NULL;
    if (CVPixelBufferLockBaseAddress(px, 0) != kCVReturnSuccess) { CFRelease(px); return NULL; }
    uint8_t *yDst = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(px, 0);
    uint8_t *uvDst = (uint8_t *)CVPixelBufferGetBaseAddressOfPlane(px, 1);
    size_t yStride = CVPixelBufferGetBytesPerRowOfPlane(px, 0);
    size_t uvStride = CVPixelBufferGetBytesPerRowOfPlane(px, 1);
    for (int r = 0; r < h; r++) {
        memcpy(yDst + r * yStride, frame->data[0] + r * frame->linesize[0], (size_t)w);
    }
    for (int r = 0; r < h / 2; r++) {
        uint8_t *dst = uvDst + r * uvStride;
        const uint8_t *u = frame->data[1] + r * frame->linesize[1];
        const uint8_t *v = frame->data[2] + r * frame->linesize[2];
        for (int c = 0; c < w / 2; c++) {
            dst[2 * c]     = u[c];
            dst[2 * c + 1] = v[c];
        }
    }
    CVPixelBufferUnlockBaseAddress(px, 0);
    return px;
}

@interface H265Decoder ()
@property (nonatomic, assign) VTDecompressionSessionRef session;
@property (nonatomic, assign) CMFormatDescriptionRef fmtDesc;
@property (nonatomic, assign) BOOL configured;
@property (nonatomic, assign) int frameIndex;

// 缓存参数集：VideoToolbox 会话被系统回收后，只能靠它重建
@property (nonatomic, strong) NSData *vpsData;
@property (nonatomic, strong) NSData *spsData;
@property (nonatomic, strong) NSData *ppsData;

// 缓存最近一个关键帧原始 Annex-B：重建会话后直接重放它，
// 不用干等下一个 GOP（摄像头 GOP 实测 2.5~5 秒，这是"回前台卡 4 秒"的主因之一）。

@property (atomic, assign) NSTimeInterval lastOutputTime;      // 最后成功输出帧的时刻
@property (atomic, assign) NSTimeInterval lastRebuildTime;     // 上次重建时刻（节流）
@property (atomic, assign) int consecutiveDecodeErrors;        // 连续 DecodeFrame 失败计数
@property (atomic, assign) int consecutiveOutputErrors;        // 连续输出回调失败计数
@property (atomic, assign) BOOL waitingForKeyframe;            // 重建后等 IDR
@property (atomic, assign) NSTimeInterval waitingStartTime;    // 开始等 IDR 的时刻
@property (atomic, assign) BOOL pendingFastRebuild;            // 输出连续失败 → 下帧开头立刻重建

// D1 软解首帧补位：avcodec HEVC 软解器，仅在硬解 attach 成功前顶替出画
@property (nonatomic, assign) AVCodecContext *swCtx;         // 软解上下文（懒创建）
@property (nonatomic, assign) AVFrame *swFrame;
@property (nonatomic, assign) AVPacket *swPacket;
@property (atomic, assign) BOOL swDecoderFailed;             // 软解初始化失败，不再重试
@property (atomic, assign) int swFramesDecoded;              // 已软解输出帧数
@property (atomic, assign) BOOL hardDecoderAlive;            // 硬解首次成功输出 → 停软解切回

@end

@implementation H265Decoder

static void vtOutputCallback(void *CM_NULLABLE opaque,
                             void *CM_NULLABLE sourceFrameRefCon,
                             OSStatus status,
                             VTDecodeInfoFlags flags,
                             CVImageBufferRef CM_NULLABLE imageBuffer,
                             CMTime presentationTimeStamp,
                             CMTime presentationDuration) {
    H265Decoder *self = (__bridge H265Decoder *)opaque;

    if (status != noErr) {
        int errs = self.consecutiveOutputErrors + 1;
        self.consecutiveOutputErrors = errs;
        static int errOnce = 0;
        if (errOnce++ < 3) RTSPLog(@"[硬解] 输出回调错误 status=%d（连续 %d）", (int)status, errs);
        // 首帧探测已定论后还连续失败：说明这一路参数确实解不动，立刻换会话 + 重放 IDR
        if (errs >= 3 && !self.waitingForKeyframe) {
            self.pendingFastRebuild = YES;
        }
        return;
    }
    if (imageBuffer && [self onPixelBuffer]) {
        CVPixelBufferRef px = (CVPixelBufferRef)imageBuffer;
        self.consecutiveOutputErrors = 0;
        static int frameCount = 0;
        if (frameCount++ == 0) {
            // D1：硬解真正出画了 → 标记其可用，软解从此退场，后续全走硬解（省电/低延迟）。
            self.hardDecoderAlive = YES;
            RTSPLog(@"[硬解] 首帧解码成功 %zux%zu → 送 PiP（软解已退场，累计软解 %d 帧）",
                    CVPixelBufferGetWidth(px), CVPixelBufferGetHeight(px), self.swFramesDecoded);
            // 1.4.0：通知上层开启放大窗合成（仅此一次，软解期间不合成，保住秒开）。
            if (self.onHardDecoderReady) self.onHardDecoderReady();
        }
        if (frameCount % 150 == 0) RTSPLog(@"[硬解] 已输出 %d 帧", frameCount);
        self.lastOutputTime = CACurrentMediaTime();
        self.consecutiveDecodeErrors = 0;

        self.onPixelBuffer(px);
    }
}

- (void)configureWithVPS:(NSData *)vps SPS:(NSData *)sps PPS:(NSData *)pps {
    NSData *vpsNal = annexb_single_nal_payload(vps);
    NSData *spsNal = annexb_single_nal_payload(sps);
    NSData *ppsNal = annexb_single_nal_payload(pps);
    if (!vpsNal || !spsNal || !ppsNal) {
        RTSPLog(@"[硬解] 参数集 NAL 解析失败 vps=%d sps=%d pps=%d",
                vpsNal != nil, spsNal != nil, ppsNal != nil);
        if (self.onError) self.onError(@"参数集解析失败");
        return;
    }
    // 缓存参数集：会话被系统回收后靠它重建，否则只能重启 App
    self.vpsData = vpsNal;
    self.spsData = spsNal;
    self.ppsData = ppsNal;
    // 1.1.6：探测/warmup/重放三条路径实测无效 —— 分界线是「缓存帧 vs 实时帧」。
    // 固定用已验证可出画的打包（带参数集/不显式 size），首帧来了直接送。
    RTSPLog(@"[硬解] 配置参数集 VPS=%lu SPS=%lu PPS=%lu（已缓存，支持重建）",
            (unsigned long)vpsNal.length, (unsigned long)spsNal.length, (unsigned long)ppsNal.length);

    [self createSessionFromCachedParams];
}

/// 用缓存的参数集创建（或重建）VTDecompressionSession
- (void)createSessionFromCachedParams {
    if (!self.vpsData || !self.spsData || !self.ppsData) {
        RTSPLog(@"[硬解] 创建会话中止：无缓存参数集");
        return;
    }

    // 先销毁旧会话/描述，避免泄漏和旧状态干扰
    if (_session) {
        VTDecompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
    if (_fmtDesc) {
        CFRelease(_fmtDesc);
        _fmtDesc = NULL;
    }
    self.configured = NO;

    const uint8_t *sets[3] = { self.vpsData.bytes, self.spsData.bytes, self.ppsData.bytes };
    size_t sizes[3] = { self.vpsData.length, self.spsData.length, self.ppsData.length };
    OSStatus st = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
        NULL, 3, sets, sizes, 4, NULL, &_fmtDesc);
    if (st != noErr) {
        RTSPLog(@"[硬解] format description 创建失败 status=%d", (int)st);
        if (self.onError) self.onError([NSString stringWithFormat:@"format desc 创建失败 %d", (int)st]);
        return;
    }

    // iOS 默认硬解，decoderSpecification 传 NULL 即可
    VTDecompressionOutputCallbackRecord cb = { vtOutputCallback, (__bridge void *)self };
    st = VTDecompressionSessionCreate(NULL, _fmtDesc, NULL, NULL, &cb, &_session);
    if (st != noErr) {
        RTSPLog(@"[硬解] VTDecompressionSession 创建失败 status=%d", (int)st);
        if (self.onError) self.onError([NSString stringWithFormat:@"硬解会话创建失败 %d", (int)st]);
        return;
    }

    self.configured = YES;
    self.frameIndex = 0;
    self.consecutiveDecodeErrors = 0;
    self.consecutiveOutputErrors = 0;
    self.lastOutputTime = CACurrentMediaTime();
    // 1.1.7：lastRebuildTime 初值必须是「此刻」，不能留 0。
    // CACurrentMediaTime() 是开机至今天数，0 会让第一次提前重建的日志打出
    // 「距上次重建 144210.7s」这种假数字（设备开机 40 小时）。
    if (self.lastRebuildTime <= 0) self.lastRebuildTime = self.lastOutputTime;
    // 关键（v1.1.5 根因）：VTDecompressionSessionCreate 返回 ≠ 硬解器可用。
    // 硬件解码器 attach 是异步的，这期间 DecodeFrame 会在几毫秒内直接返回 -12909(BadData)，
    // 看起来像"码流坏了"，其实只是还没挂上。1.1.4 日志里所有失败样本的会话年龄都 <100ms，
    // 所有成功样本都 >350ms（含同一个 IDR 在 age=0 失败、age=362ms 成功的对照），
    // 所以这里记下会话创建时刻，送首帧/重放前先等过 warmup 窗口。
    CMVideoDimensions dim = CMVideoFormatDescriptionGetDimensions(_fmtDesc);
    (void)dim;
    RTSPLog(@"[硬解] 会话就绪（configured=YES, session=%p），等待视频帧", _session);
    RTSPLog(@"[硬解] 视频尺寸 %dx%d → 可用于首帧前占位", dim.width, dim.height);
    if (self.onFormatDescriptionReady) self.onFormatDescriptionReady(_fmtDesc);
}

- (void)rebuildSession {
    [self rebuildSessionForce:NO];
}

- (void)rebuildSessionForce:(BOOL)force {
    if (!self.vpsData || !self.spsData || !self.ppsData) return;   // 尚未配置过，静默返回

    NSTimeInterval now = CACurrentMediaTime();
    if (!force && now - self.lastRebuildTime < 2.0) return;        // 2 秒节流，避免重建风暴
    self.lastRebuildTime = now;

    // 注意：中文绝不能走 C 字符串 %s —— 那会按 Latin-1 逐字节解释，日志里变成
    // "ÔºåÂº∫Âà∂" 这种乱码（1.1.4 就栽在这）。一律用 %@ 传 NSString。
    RTSPLog(@"[硬解] 重建解码会话（距上次输出 %.1f 秒%@）",
            now - self.lastOutputTime, force ? @"，强制" : @"");
    [self createSessionFromCachedParams];
    if (self.configured) {
        self.waitingForKeyframe = YES;
        self.waitingStartTime = now;
        RTSPLog(@"[硬解] 重建完成，等待 IDR 关键帧后恢复送帧");
    }
}

#pragma mark - D1 软解首帧补位（avcodec HEVC）

/// 懒创建 HEVC 软解器。Annex-B 裸流的 in-band VPS/SPS/PPS 由 avcodec 自行解析，无需 extradata。
/// 返回 YES 表示软解器可用。线程：拉流线程（与 decodeH265Data 同一线程，串行无竞争）。
- (BOOL)ensureSoftDecoder {
    if (self.swCtx) return YES;
    if (self.swDecoderFailed) return NO;
    const AVCodec *codec = avcodec_find_decoder(AV_CODEC_ID_HEVC);
    if (!codec) {
        RTSPLog(@"[软解] avcodec_find_decoder(HEVC) 失败 → 退回硬解兜底");
        self.swDecoderFailed = YES;
        return NO;
    }
    AVCodecContext *ctx = avcodec_alloc_context3(codec);
    if (!ctx) { self.swDecoderFailed = YES; return NO; }
    ctx->thread_count = 2;               // 低延迟：软解只顶启动前几秒，别开满线程抢资源
    ctx->thread_type = FF_THREAD_SLICE;
    int ret = avcodec_open2(ctx, codec, NULL);
    if (ret < 0) {
        char eb[128] = {0};
        av_strerror(ret, eb, sizeof(eb));
        RTSPLog(@"[软解] avcodec_open2 失败 ret=%d %s → 退回硬解兜底", ret, eb);
        avcodec_free_context(&ctx);
        self.swDecoderFailed = YES;
        return NO;
    }
    self.swCtx = ctx;
    self.swFrame = av_frame_alloc();
    self.swPacket = av_packet_alloc();
    RTSPLog(@"[软解] HEVC 软解器就绪，冷启动先顶住出画，硬解 attach 后自动切回");
    return YES;
}

/// 软解一帧 Annex-B → CVPixelBuffer → onPixelBuffer。硬解已成功则直接 no-op。
- (void)softDecodeData:(const uint8_t *)data length:(size_t)len {
    if (self.hardDecoderAlive || len == 0) return;
    if (![self ensureSoftDecoder]) return;

    av_packet_unref(self.swPacket);
    self.swPacket->data = (uint8_t *)data;   // 指向拉流缓冲，同步解码期间有效
    self.swPacket->size = (int)len;
    int ret = avcodec_send_packet(self.swCtx, self.swPacket);
    if (ret < 0) {
        static int once = 0;
        if (once++ < 2) {
            char eb[128] = {0};
            av_strerror(ret, eb, sizeof(eb));
            RTSPLog(@"[软解] send_packet 失败 ret=%d %s", ret, eb);
        }
        av_packet_unref(self.swPacket);
        return;
    }
    // 每次送一帧取一帧（HEVC 低延迟流，B 帧少）；取不到就等下一帧，不报错。
    ret = avcodec_receive_frame(self.swCtx, self.swFrame);
    if (ret == 0 && !self.hardDecoderAlive) {
        CVPixelBufferRef px = tp_pixelbuffer_from_avframe(self.swFrame);
        int fmt = self.swFrame->format;
        int w = self.swFrame->width, h = self.swFrame->height;
        if (px) {
            if (self.onPixelBuffer) self.onPixelBuffer(px);
            CFRelease(px);
            int n = self.swFramesDecoded + 1;
            self.swFramesDecoded = n;
            if (n == 1) RTSPLog(@"[软解] 首帧软解出画 %dx%d (fmt=%d) → 送 PiP，无需等硬解 attach", w, h, fmt);
            else if (n % 150 == 0) RTSPLog(@"[软解] 已软解 %d 帧（硬解仍未接管）", n);
        }
    } else if (ret < 0 && ret != AVERROR(EAGAIN) && ret != AVERROR_EOF) {
        static int once = 0;
        if (once++ < 2) {
            char eb[128] = {0};
            av_strerror(ret, eb, sizeof(eb));
            RTSPLog(@"[软解] receive_frame 失败 ret=%d %s", ret, eb);
        }
    }
    if (ret == 0) av_frame_unref(self.swFrame);   // 统一在末尾释放，避免重复 unref
    av_packet_unref(self.swPacket);
}

- (void)decodeH265Data:(const uint8_t *)data length:(size_t)len keyFrame:(BOOL)keyFrame {
    if (!self.configured || !_session) {
        static int warnOnce = 0;
        if (warnOnce++ < 2) RTSPLog(@"[硬解] 丢弃视频帧：解码器未配置(configured=%d, session=%p)", self.configured, _session);
        return;
    }

    NSTimeInterval now = CACurrentMediaTime();

    // D1：硬解 attach 成功前，先用 avcodec 软解这一帧送 PiP，实现冷启动秒出画。
    // 软解与硬解不抢帧：硬解失败帧(status!=noErr)不会回调送 PiP，只有成功帧才送；
    // 硬解一旦首次成功(hardDecoderAlive=YES)，softDecodeData 自动 no-op 全面退场。
    if (!self.hardDecoderAlive) {
        [self softDecodeData:data length:len];
    }

    // 0) 输出连续失败 → 立刻重建（不等看门狗那 2 秒）
    if (self.pendingFastRebuild) {
        self.pendingFastRebuild = NO;
        if (now - self.lastRebuildTime >= 0.5) {
            RTSPLog(@"[硬解] 输出连续失败 → 提前重建（距上次重建 %.1fs）", now - self.lastRebuildTime);
            [self rebuildSessionForce:YES];
            return;
        }
    }

    // 1) 停滞看门狗。关键修复：等 IDR 期间不计时。
    // 旧逻辑在"重建完等 IDR"时仍然计时，而 GOP 实测能到 5 秒 → 2 秒一到又重建 →
    // 永远等不到 IDR（1.1.3 日志 17.06 重建、19.16 又重建、20.88 才收到 IDR 就是这个打转）。
    if (!self.waitingForKeyframe) {
        NSTimeInterval silent = now - self.lastOutputTime;
        if (silent > 2.0 && now - self.lastRebuildTime >= 2.0) {
            RTSPLog(@"[硬解] 看门狗触发：已 %.1f 秒无帧输出，重建会话", silent);
            [self rebuildSessionForce:YES];
            return;
        }
    }

    // 3) 重建后必须从 IDR 开始，否则全是无参考帧的 P 帧，解码器只会连续报错
    if (self.waitingForKeyframe) {
        NSTimeInterval waited = CACurrentMediaTime() - self.waitingStartTime;
        if (keyFrame) {
            self.waitingForKeyframe = NO;
            RTSPLog(@"[硬解] 收到 IDR 关键帧，恢复送帧（重建后已等 %.1f 秒）", waited);
        } else if (waited < 6.0) {
            return;
        } else {
            self.waitingForKeyframe = NO;
            RTSPLog(@"[硬解] 等 IDR 超时 %.1f 秒，强制恢复送帧", waited);
        }
    }

    [self feedData:data length:len keyFrame:keyFrame];
}

// 1.1.6：首帧 4 模式探测 + warmup + 缓存重放整段移除（实测无效：500ms warmup 后仍全 -12909，
// 而实时 IDR 在会话年龄 33ms 时就成功；分界线是缓存帧 vs 实时帧，与模式/年龄无关）。
// 现在直接用已验证可出画的 B 模式，首帧来了就送，失败等下一个 IDR。

/// 唯一的送帧实现：Annex-B → length-prefixed，sample 带参数集、不显式 size（1.1.6 验证的 B 模式）。
- (OSStatus)feedData:(const uint8_t *)data length:(size_t)len keyFrame:(BOOL)keyFrame {
    // Annex-B → length-prefixed（每个 NAL 前 4 字节长度），VTDecompressionSession 要求
    NSMutableArray *nals = nil;
    annexb_split(data, len, &nals);
    if (nals.count == 0) {
        static int emptyOnce = 0;
        if (emptyOnce++ < 2) RTSPLog(@"[硬解] 警告: 帧 %zu字节拆不出 NAL, hex=%@", len, decHexPrefix(data, len));
        return -1;
    }

    // 前 2 帧打印 NAL 明细，确认格式
    static int decodeDump = 0;
    BOOL dump = (decodeDump < 2);
    if (dump) decodeDump++;

    NSMutableData *sampleData = [NSMutableData data];
    NSInteger vclCount = 0;
    for (NSData *nal in nals) {
        BOOL isParam = tp_isHevcParamSet(nal);
        uint32_t nalLen = (uint32_t)nal.length;
        uint8_t lenBytes[4] = {
            (nalLen >> 24) & 0xFF, (nalLen >> 16) & 0xFF, (nalLen >> 8) & 0xFF, nalLen & 0xFF
        };
        [sampleData appendBytes:lenBytes length:4];
        [sampleData appendBytes:nal.bytes length:nal.length];
        if (!isParam) vclCount++;
        if (dump && nal.length >= 2) {
            const uint8_t *nb = nal.bytes;
            int type = (nb[0] >> 1) & 0x3F;
            RTSPLog(@"[硬解]   NAL type=%d len=%lu head=%02x %02x", type, (unsigned long)nal.length, nb[0], nb[1]);
        }
    }
    // 极端情况：整帧只有参数集（没有 VCL），剥离后为空 → 退回全带
    if (sampleData.length == 0) {
        for (NSData *nal in nals) {
            uint32_t nalLen = (uint32_t)nal.length;
            uint8_t lenBytes[4] = {
                (nalLen >> 24) & 0xFF, (nalLen >> 16) & 0xFF, (nalLen >> 8) & 0xFF, nalLen & 0xFF
            };
            [sampleData appendBytes:lenBytes length:4];
            [sampleData appendBytes:nal.bytes length:nal.length];
            vclCount++;
        }
    }

    if (dump) {
        RTSPLog(@"[硬解] 组装 sample %lu字节, 原始帧 %zu字节 key=%d VCL=%ld",
                (unsigned long)sampleData.length, len, keyFrame, (long)vclCount);
    }

    // 包装成 CMSampleBuffer
    //
    // 关键：必须让 CoreMedia 自己持有一份内存。
    // 旧写法用 kCFAllocatorNull 直接指向 NSMutableData 的内部缓冲 —— 方法一返回就被释放；
    // 而 VTDecompressionSessionDecodeFrame 是异步的，解码线程随后读到已复用的堆内存，
    // 于是每一帧都报 -12909。改 malloc+memcpy+kCFAllocatorMalloc，生命周期覆盖整个异步解码。
    size_t sampleLen = sampleData.length;
    void *sampleMem = malloc(sampleLen);
    if (!sampleMem) return -2;
    memcpy(sampleMem, sampleData.bytes, sampleLen);

    CMBlockBufferRef blockBuf = NULL;
    OSStatus st = CMBlockBufferCreateWithMemoryBlock(
        NULL, sampleMem, sampleLen, kCFAllocatorMalloc,
        NULL, 0, sampleLen, 0, &blockBuf);
    if (st != noErr) {
        free(sampleMem);   // 创建失败时所有权还在我们手里
        static int blockErrOnce = 0;
        if (blockErrOnce++ < 2) RTSPLog(@"[硬解] CMBlockBuffer 创建失败 status=%d", (int)st);
        return st;
    }

    CMSampleBufferRef sampleBuf = NULL;
    CMSampleTimingInfo timing = {
        .presentationTimeStamp = CMTimeMake(self.frameIndex++, 30000),
        .decodeTimeStamp = kCMTimeInvalid,
        .duration = CMTimeMake(1, 30000)
    };
    st = CMSampleBufferCreateReady(
        NULL, blockBuf, _fmtDesc, 1, 1, &timing,
        0, NULL, &sampleBuf);
    CFRelease(blockBuf);
    if (st != noErr || !sampleBuf) {
        static int sbErrOnce = 0;
        if (sbErrOnce++ < 2) RTSPLog(@"[硬解] CMSampleBuffer 创建失败 status=%d", (int)st);
        return st;
    }

    VTDecodeFrameFlags flags = 0; // 异步硬解
    OSStatus dst = VTDecompressionSessionDecodeFrame(_session, sampleBuf, flags, NULL, NULL);
    CFRelease(sampleBuf);

    if (dst != noErr) {
        int errs = self.consecutiveDecodeErrors + 1;
        self.consecutiveDecodeErrors = errs;
        if (errs <= 3) RTSPLog(@"[硬解] DecodeFrame 失败 status=%d（连续 %d）", (int)dst, errs);
        // v1.1.4：连续 3 次就重建（1.1.3 要 10 次，回前台白白多错 0.7 秒）
        if (errs >= 3) {
            self.consecutiveDecodeErrors = 0;
            RTSPLog(@"[硬解] 连续 %d 次解码失败 → 立即重建", errs);
            [self rebuildSessionForce:YES];
        }
    } else {
        self.consecutiveDecodeErrors = 0;
    }
    return dst;
}

- (void)dealloc {
    if (_session) { VTDecompressionSessionInvalidate(_session); CFRelease(_session); }
    if (_fmtDesc) CFRelease(_fmtDesc);
    // D1 软解资源
    if (_swFrame)  av_frame_free(&_swFrame);
    if (_swPacket) av_packet_free(&_swPacket);
    if (_swCtx)    avcodec_free_context(&_swCtx);
}

@end
