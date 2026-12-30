#import "RTSPPuller.h"
#import "RTSPLog.h"
#import <libavformat/avformat.h>
#import <libavcodec/avcodec.h>
#import <libavutil/avutil.h>
#import <QuartzCore/QuartzCore.h>
#include <pthread.h>

/* ---------- 音频解码工具（avcodec，替代失效的 AudioConverter） ---------- */

// 把 avcodec 解码出的 AVFrame 转成 S16 交错 PCM。
// AAC 解码输出通常是 FLTP(planar float)，G711 输出 S16；统一转 S16 交错。
static NSData *audio_frame_to_s16(AVFrame *frame) {
    if (!frame || frame->nb_samples <= 0) return nil;
    int nb = frame->nb_samples;
    int ch = frame->channels > 0 ? frame->channels : 1;
    NSMutableData *out = [NSMutableData dataWithLength:(NSUInteger)nb * ch * 2];
    int16_t *dst = (int16_t *)out.mutableBytes;

    enum AVSampleFormat fmt = (enum AVSampleFormat)frame->format;
    if (fmt == AV_SAMPLE_FMT_FLTP || fmt == AV_SAMPLE_FMT_FLT) {
        // planar float：每个声道一个平面
        for (int c = 0; c < ch; c++) {
            const float *src = (const float *)frame->data[fmt == AV_SAMPLE_FMT_FLTP ? c : 0];
            for (int i = 0; i < nb; i++) {
                float v = src[fmt == AV_SAMPLE_FMT_FLTP ? i : i * ch + c];
                if (v > 1.0f) v = 1.0f; if (v < -1.0f) v = -1.0f;
                dst[i * ch + c] = (int16_t)(v * 32767.0f);
            }
        }
    } else if (fmt == AV_SAMPLE_FMT_S16P) {
        for (int c = 0; c < ch; c++) {
            const int16_t *src = (const int16_t *)frame->data[c];
            for (int i = 0; i < nb; i++) dst[i * ch + c] = src[i];
        }
    } else if (fmt == AV_SAMPLE_FMT_S16) {
        memcpy(dst, frame->data[0], (size_t)nb * ch * 2);
    } else {
        // 兜底：其它格式原样拷贝前 nb*ch*2 字节（多数为 packed）
        size_t bytes = (size_t)nb * ch * 2;
        const uint8_t *src = frame->data[0];
        if (src && frame->linesize[0] >= bytes) memcpy(dst, src, bytes);
        else return nil;
    }
    return out;
}

/* ---------- HEVC 工具函数（纯 C，不依赖 libavcodec） ---------- */

// 在 hvcC 里找 NAL type 对应的参数集（VPS=32,SPS=33,PPS=34）
static NSData * __attribute__((unused)) hvcC_find_param(const uint8_t *data, int size, int nalType) {
    if (size < 23) return nil;
    int numArrays = data[22];
    int off = 23;
    for (int i = 0; i < numArrays && off + 3 <= size; i++) {
        int type = data[off] & 0x3F;
        int numNalus = (data[off+1] << 8) | data[off+2];
        off += 3;
        if (type == nalType && numNalus > 0 && off + 2 <= size) {
            int nalLen = (data[off] << 8) | data[off+1];
            off += 2;
            if (off + nalLen <= size) {
                // Annex-B: 4 字节 start code + NAL
                NSMutableData *out = [NSMutableData dataWithBytes:"\x00\x00\x00\x01" length:4];
                [out appendBytes:data+off length:nalLen];
                return out;
            }
        }
        // 跳过这个 array 的所有 NAL
        for (int j = 0; j < numNalus && off + 2 <= size; j++) {
            int l = (data[off] << 8) | data[off+1];
            off += 2 + l;
        }
    }
    return nil;
}

// avformat 输出的 HEVC packet 长度前缀(hvcC) → Annex-B(start code)
static NSData * __attribute__((unused)) hev_packet_to_annexb(const uint8_t *data, int size, int nalSizeBytes) {
    if (nalSizeBytes < 1 || nalSizeBytes > 4) nalSizeBytes = 4;
    NSMutableData *out = [NSMutableData data];
    const uint8_t *p = data;
    const uint8_t *end = data + size;
    const uint8_t startcode[4] = {0,0,0,1};
    while (p + nalSizeBytes <= end) {
        int nalLen = 0;
        for (int i = 0; i < nalSizeBytes; i++) nalLen = (nalLen << 8) | p[i];
        p += nalSizeBytes;
        if (nalLen <= 0 || p + nalLen > end) break;
        [out appendBytes:startcode length:4];
        [out appendBytes:p length:nalLen];
        p += nalLen;
    }
    // 若没解析出任何 NAL（可能已是 Annex-B），原样返回
    if (out.length == 0 && size > 0) return [NSData dataWithBytes:data length:size];
    return out;
}

// 前若干字节 hex（调试用）
static NSString * __attribute__((unused)) hexPrefix(const uint8_t *data, size_t len) {
    size_t n = len < 16 ? len : 16;
    NSMutableString *s = [NSMutableString stringWithCapacity:n * 2];
    for (size_t i = 0; i < n; i++) [s appendFormat:@"%02x", data[i]];
    if (len > n) [s appendString:@"..."];
    return s;
}

// 把单个裸 NAL 包装成 Annex-B（4 字节 start code + NAL）
static NSData *annexb_wrap(const uint8_t *nal, size_t len) {
    NSMutableData *out = [NSMutableData dataWithBytes:"\x00\x00\x00\x01" length:4];
    [out appendBytes:nal length:len];
    return out;
}

// 遍历 Annex-B 数据里的每个 NAL，回调 (nalType, nal起始, nal长度)
// HEVC NAL header 2 字节：nal_unit_type = (byte0 >> 1) & 0x3F
static void annexb_enumerate_nals(const uint8_t *data, size_t size,
                                  void (^block)(int nalType, const uint8_t *nal, size_t nalLen)) {
    size_t i = 0;
    while (i + 3 <= size) {
        int scLen = 0;
        if (data[i] == 0 && data[i+1] == 0 && data[i+2] == 1) scLen = 3;
        else if (i + 4 <= size && data[i] == 0 && data[i+1] == 0 && data[i+2] == 0 && data[i+3] == 1) scLen = 4;
        if (!scLen) { i++; continue; }
        size_t nalStart = i + scLen;
        size_t j = nalStart;
        int nextSc = 0;
        while (j + 3 <= size) {
            if (data[j] == 0 && data[j+1] == 0 && data[j+2] == 1) { nextSc = 3; break; }
            if (j + 4 <= size && data[j] == 0 && data[j+1] == 0 && data[j+2] == 0 && data[j+3] == 1) { nextSc = 4; break; }
            j++;
        }
        size_t nalEnd = nextSc ? j : size;
        // 去掉结尾的 0x00（start code 前的 trailing zero）
        while (nalEnd > nalStart && data[nalEnd-1] == 0) nalEnd--;
        if (nalStart + 2 <= nalEnd) {
            int nalType = (data[nalStart] >> 1) & 0x3F;
            block(nalType, data + nalStart, nalEnd - nalStart);
        }
        if (!nextSc) break;
        i = j;
    }
}

@interface RTSPPuller ()
@property (nonatomic, copy) NSString *url;
@property (nonatomic, assign) AVFormatContext *fmt;
@property (nonatomic, assign) int videoStream;
@property (nonatomic, assign) BOOL stopFlag;
@property (nonatomic, assign) int nalSizeBytes;
@property (nonatomic, assign) BOOL isAnnexB;              // RTSP 裸流为 Annex-B，无需长度前缀转换
@property (nonatomic, assign) BOOL paramSetsDelivered;     // 是否已从码流中提取并送出参数集
@property (nonatomic, strong) NSData *vpsData;
@property (nonatomic, strong) NSData *spsData;
@property (nonatomic, strong) NSData *ppsData;
// 音频解码（avcodec）
@property (nonatomic, assign) AVCodecContext *audioCtx;
@property (nonatomic, assign) int audioStream;
@property (nonatomic, assign) int audioSampleRate;
@property (nonatomic, assign) int audioChannels;
@property (nonatomic, assign) BOOL audioFormatDelivered;
@end

@implementation RTSPPuller

- (instancetype)initWithURL:(NSString *)url {
    self = [super init];
    if (self) {
        _url = [url copy];
        _videoStream = -1;
        _nalSizeBytes = 4;
    }
    return self;
}

- (void)start {
    self.stopFlag = NO;
    self.paramSetsDelivered = NO;
    self.audioFormatDelivered = NO;
    self.vpsData = nil; self.spsData = nil; self.ppsData = nil;
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [weakSelf pullLoop];
    });
}

- (void)pullLoop {
    avformat_network_init();

    AVFormatContext *fmt = NULL;
    AVDictionary *opts = NULL;
    // sub 流优先 TCP，低延迟；5 秒超时
    av_dict_set(&opts, "rtsp_transport", "tcp", 0);
    av_dict_set(&opts, "stimeout", "5000000", 0);
    // 低延迟三件套：不缓冲、低延迟解码路径、不做重排。
    // 这两项直接决定"点图标 → 首帧"能压到多少：默认的缓冲/重排会白等半个 GOP。
    av_dict_set(&opts, "max_delay", "0", 0);
    av_dict_set(&opts, "reorder_queue_size", "0", 0);
    av_dict_set(&opts, "fflags", "nobuffer", 0);
    av_dict_set(&opts, "flags", "low_delay", 0);
    // 缩短开流探测窗口（默认 probe 5MB/analyze 5s）：H.265 靠 SDP 已明确识别，
    // 探测过久只是白等，直接压到 0.1s / 64KB，缩短"点图标 → 出首帧"的黑屏时间。
    av_dict_set(&opts, "analyzeduration", "100000", 0);
    av_dict_set(&opts, "probesize", "65536", 0);

    RTSPLog(@"[拉流] TCP 连接中: %@", RTSPMaskedURL(self.url));
    int ret = avformat_open_input(&fmt, self.url.UTF8String, NULL, &opts);
    av_dict_free(&opts);
    if (ret < 0 || !fmt) {
        char errbuf[128] = {0};
        av_strerror(ret, errbuf, sizeof(errbuf));
        RTSPLog(@"[拉流] open_input 失败 ret=%d %s", ret, errbuf);
        [self fail:[NSString stringWithFormat:@"avformat_open_input 失败 ret=%d %s", ret, errbuf]];
        return;
    }
    RTSPLog(@"[拉流] open_input 成功");
    if (self.onStage) self.onStage(@"开流");
    self.fmt = fmt;

    // 快路径：RTSP 的 SDP 已经把流类型/编码写清楚了，不必再等 find_stream_info 去"探测"。
    // find_stream_info 往往会一直读到拿到关键帧才返回，这段等待会直接叠加在"点图标 → 首帧"上。
    int quickVideo = -1;
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        AVCodecParameters *cp = fmt->streams[i]->codecpar;
        if (cp->codec_type == AVMEDIA_TYPE_VIDEO &&
            (cp->codec_id == AV_CODEC_ID_HEVC || cp->codec_id == AV_CODEC_ID_H264)) {
            quickVideo = (int)i;
            break;
        }
    }
    if (quickVideo >= 0) {
        RTSPLog(@"[拉流] SDP 已给出视频流(index=%d codec=%d) → 跳过 find_stream_info",
                quickVideo, (int)fmt->streams[quickVideo]->codecpar->codec_id);
        if (self.onStage) self.onStage(@"流信息");
    } else if (avformat_find_stream_info(fmt, NULL) < 0) {
        RTSPLog(@"[拉流] find_stream_info 失败");
        [self fail:@"avformat_find_stream_info 失败"];
        avformat_close_input(&fmt);
        return;
    } else {
        RTSPLog(@"[拉流] find_stream_info 成功，流数量=%u", fmt->nb_streams);
        if (self.onStage) self.onStage(@"流信息");
    }
    // 找 H.265 (HEVC) 视频流；兼容 H.264 备胎
    int hevcIdx = -1, h264Idx = -1;
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        AVCodecParameters *cp = fmt->streams[i]->codecpar;
        if (cp->codec_type != AVMEDIA_TYPE_VIDEO) continue;
        if (cp->codec_id == AV_CODEC_ID_HEVC) { hevcIdx = i; break; }
        if (cp->codec_id == AV_CODEC_ID_H264 && h264Idx < 0) h264Idx = i;
    }
    int vidx = hevcIdx >= 0 ? hevcIdx : h264Idx;
    RTSPLog(@"[拉流] 流扫描: HEVC索引=%d H264索引=%d 选定=%d", hevcIdx, h264Idx, vidx);
    if (vidx < 0) {
        [self fail:@"未找到 H.265/H.264 视频流"];
        avformat_close_input(&fmt);
        return;
    }
    self.videoStream = vidx;
    AVCodecParameters *cp = fmt->streams[vidx]->codecpar;
    RTSPLog(@"[拉流] 视频流: codec=%d 分辨率=%dx%d", (int)cp->codec_id, cp->width, cp->height);

    // 找音频流，用 avcodec 创建解码器（AAC / G711 / PCM 统一解成 S16）
    int audioIdx = -1;
    for (unsigned i = 0; i < fmt->nb_streams; i++) {
        AVCodecParameters *ap = fmt->streams[i]->codecpar;
        if (ap->codec_type != AVMEDIA_TYPE_AUDIO) continue;
        audioIdx = (int)i;
        self.audioStream = (int)i;
        RTSPLog(@"[拉流] 音频流: index=%d codec=%d 采样率=%d 声道=%d extradata=%d字节",
                i, (int)ap->codec_id, ap->sample_rate, ap->channels, ap->extradata_size);

        const AVCodec *acodec = avcodec_find_decoder(ap->codec_id);
        if (!acodec) {
            RTSPLog(@"[拉流] 音频: 未找到 codec=%d 的解码器，跳过音频", (int)ap->codec_id);
            audioIdx = -1;
            break;
        }
        AVCodecContext *actx = avcodec_alloc_context3(acodec);
        if (!actx) { audioIdx = -1; break; }
        int pr = avcodec_parameters_to_context(actx, ap);
        if (pr < 0) {
            char eb[128] = {0}; av_strerror(pr, eb, sizeof(eb));
            RTSPLog(@"[拉流] 音频 parameters_to_context 失败: %s", eb);
            avcodec_free_context(&actx); audioIdx = -1; break;
        }
        int or_ = avcodec_open2(actx, acodec, NULL);
        if (or_ < 0) {
            char eb[128] = {0}; av_strerror(or_, eb, sizeof(eb));
            RTSPLog(@"[拉流] 音频 avcodec_open2 失败: %s", eb);
            avcodec_free_context(&actx); audioIdx = -1; break;
        }
        self.audioCtx = actx;
        self.audioSampleRate = actx->sample_rate > 0 ? actx->sample_rate : ap->sample_rate;
        self.audioChannels = actx->channels > 0 ? actx->channels : (ap->channels > 0 ? ap->channels : 1);
        self.audioFormatDelivered = NO;
        RTSPLog(@"[拉流] 音频解码器就绪: %s, %dHz %dch, 输出格式=%d",
                acodec->name, self.audioSampleRate, self.audioChannels, actx->sample_fmt);
        break;
    }
    if (audioIdx < 0) {
        RTSPLog(@"[拉流] 未发现可用音频流 → 通知 App 启动静音 AudioQueue 保活 PiP");
        // V1.3.0：无音轨源（如本地 slideshow.mp4）也要保持 AVAudioSession 活跃，
        // 否则 PiP 在后台无音频活动会被系统回收。回调在流扫描阶段触发，早于首帧。
        if (self.onNoAudio) self.onNoAudio();
    }

    // V1.3.0 核心修复：libavformat 的 RTSP/HEVC 输出本来就是 Annex-B（带 00 00 00 01 start code），
    // 即便 SDP 塞了 hvcC extradata 也一样。旧版据此判定 isAnnexB=NO 并做长度前缀转换，
    // 把 start code 误当长度 → 每帧从 90 字节被砍成 5 字节 → 无有效帧 → PiP -1003。
    // 现在强制 Annex-B 直通；参数集一律从码流 in-band 提取，不读 extradata。
    self.isAnnexB = YES;
    self.nalSizeBytes = 4; // 字段保留兼容，V1.3.0 起不再用于任何转换
    RTSPLog(@"[拉流] V1.3.0 Annex-B 直通：忽略 extradata(%d字节)，参数集从码流 in-band 提取",
            cp->extradata_size);

    AVPacket *pkt = av_packet_alloc();
    __block int packetCount = 0;
    __block int audioCount = 0;
    // —— 5 秒滚动统计：实际码率 / 关键帧间隔，用于判断"画面慢"到底是网络、GOP 还是解码 ——
    NSTimeInterval statWindowStart = CACurrentMediaTime();
    long long statBytes = 0;
    int statPackets = 0;
    int statKeyFrames = 0;
    while (!self.stopFlag) {
        ret = av_read_frame(fmt, pkt);
        if (ret < 0) {
            if (!self.stopFlag) {
                char errbuf[128] = {0};
                av_strerror(ret, errbuf, sizeof(errbuf));
                RTSPLog(@"[拉流] av_read_frame 结束 ret=%d %s（已收包 %d）", ret, errbuf, packetCount);
                [self fail:[NSString stringWithFormat:@"av_read_frame 结束 ret=%d %s", ret, errbuf]];
            }
            break;
        }
        if (pkt->stream_index == vidx && self.onPacket) {
            // V1.3.0：始终 Annex-B 直通，不做任何 AVCC/length-prefix 转换（转换会破坏数据）。
            NSData *annexb = [NSData dataWithBytes:pkt->data length:pkt->size];
            BOOL key = !!(pkt->flags & AV_PKT_FLAG_KEY);

            // 打印首包 hex + NAL 类型，确认格式
            if (packetCount == 0) {
                RTSPLog(@"[拉流] 首包 原始=%d字节 转换后=%lu字节 key=%d hex=%@",
                        pkt->size, (unsigned long)annexb.length, key, hexPrefix(pkt->data, pkt->size));
                if (hevcIdx >= 0) {
                    NSMutableArray *types = [NSMutableArray array];
                    annexb_enumerate_nals(annexb.bytes, annexb.length, ^(int t, const uint8_t *n, size_t l) {
                        [types addObject:@(t)];
                    });
                    RTSPLog(@"[拉流] 首包 NAL 类型列表: %@", [types componentsJoinedByString:@", "]);
                }
            }
            packetCount++;
            if (key) statKeyFrames++;
            if (packetCount == 1) {
                if (self.onStage) self.onStage(@"首包");
                if (self.onFirstPacket) self.onFirstPacket();
            }

            // V1.3.0：in-band 提取 VPS/SPS/PPS。repeat-headers=1 时每个 IDR 前都带三集。
            // 不再"只提取一次"——每个 key 帧都重新扫描比对，内容变化即回调重建 fmtDesc/session，
            // 换分辨率/换源也能跟上，且不依赖 configured 标记。
            if (hevcIdx >= 0 && key) {
                __block NSData *newVPS = nil, *newSPS = nil, *newPPS = nil;
                annexb_enumerate_nals(annexb.bytes, annexb.length, ^(int t, const uint8_t *nal, size_t nalLen) {
                    if (t == 32 && !newVPS) newVPS = annexb_wrap(nal, nalLen);
                    else if (t == 33 && !newSPS) newSPS = annexb_wrap(nal, nalLen);
                    else if (t == 34 && !newPPS) newPPS = annexb_wrap(nal, nalLen);
                });
                if (newVPS && newSPS && newPPS && self.onParameterSets) {
                    BOOL changed = !self.paramSetsDelivered ||
                                   ![newVPS isEqualToData:self.vpsData] ||
                                   ![newSPS isEqualToData:self.spsData] ||
                                   ![newPPS isEqualToData:self.ppsData];
                    if (changed) {
                        self.vpsData = newVPS; self.spsData = newSPS; self.ppsData = newPPS;
                        RTSPLog(@"[拉流] in-band 参数集%@ VPS=%lu SPS=%lu PPS=%lu → 重建硬解器",
                                self.paramSetsDelivered ? @"变化" : @"首次",
                                (unsigned long)newVPS.length, (unsigned long)newSPS.length,
                                (unsigned long)newPPS.length);
                        self.onParameterSets(newVPS, newSPS, newPPS);
                        self.paramSetsDelivered = YES;
                    }
                }
            }

            if (packetCount % 100 == 0) RTSPLog(@"[拉流] 已收包 %d", packetCount);
            self.onPacket(annexb.bytes, annexb.length, key);
        }
        // 音频 packet → avcodec 解码成 S16 PCM → AudioPlayer
        if (audioIdx >= 0 && pkt->stream_index == audioIdx && self.audioCtx) {
            if (audioCount == 0) RTSPLog(@"[拉流] 收到首个音频包 %d字节 hex=%@", pkt->size, hexPrefix(pkt->data, pkt->size));
            audioCount++;
            if (audioCount % 200 == 0) RTSPLog(@"[拉流] 已收音频包 %d", audioCount);

            int sr = avcodec_send_packet(self.audioCtx, pkt);
            if (sr < 0) {
                static int eonce = 0;
                if (eonce++ < 3) RTSPLog(@"[拉流] 音频 send_packet 失败 ret=%d", sr);
            } else {
                AVFrame *frame = av_frame_alloc();
                int rr = avcodec_receive_frame(self.audioCtx, frame);
                while (rr == 0) {
                    if (!self.audioFormatDelivered && self.onAudioFormat) {
                        self.audioFormatDelivered = YES;
                        self.onAudioFormat(self.audioSampleRate, self.audioChannels);
                        RTSPLog(@"[拉流] 音频首个解码帧: %dHz %dch sample_fmt=%d",
                                self.audioSampleRate, self.audioChannels, frame->format);
                    }
                    NSData *pcm = audio_frame_to_s16(frame);
                    if (pcm.length > 0 && self.onAudioPCM) {
                        static int pcmOnce = 0;
                        if (pcmOnce++ < 2) RTSPLog(@"[拉流] 音频解出 PCM %lu字节 → AudioQueue", (unsigned long)pcm.length);
                        self.onAudioPCM(pcm.bytes, pcm.length);
                    }
                    av_frame_unref(frame);
                    rr = avcodec_receive_frame(self.audioCtx, frame);
                }
                av_frame_free(&frame);
            }
        }
        // 5 秒滚动统计：码率与关键帧密度是"画面为什么慢"最直接的证据
        statBytes += pkt->size;
        statPackets++;
        NSTimeInterval statNow = CACurrentMediaTime();
        if (statNow - statWindowStart >= 5.0) {
            double dt = statNow - statWindowStart;
            RTSPLog(@"[统计] %.1fs: 视频包 %d(累计 %d) 关键帧 %d 音频包 %d | 流量 %.1fKB/s (%.0fkbps) | 均包 %lldB | 估算GOP %.1fs",
                    dt, statPackets, packetCount, statKeyFrames, audioCount,
                    statBytes / 1024.0 / dt, statBytes * 8.0 / 1000.0 / dt,
                    statPackets ? (statBytes / statPackets) : 0,
                    statKeyFrames ? (dt / statKeyFrames) : 0.0);
            statWindowStart = statNow;
            statBytes = 0;
            statPackets = 0;
            statKeyFrames = 0;
        }
        av_packet_unref(pkt);
    }
    av_packet_free(&pkt);
    avformat_close_input(&fmt);
    self.fmt = NULL;
    if (self.audioCtx) {
        avcodec_free_context(&_audioCtx);
        self.audioCtx = NULL;
    }
}

- (void)stop {
    self.stopFlag = YES;
}

- (void)fail:(NSString *)msg {
    // R2 重构：断流统一升级为"可重试断开"事件，交给协调器做指数退避重连。
    // 同时保留 onError 供日志/诊断。策略：所有 av_read_frame 失败(open/EOF/超时)都可重试。
    RTSPLog(@"[拉流] 断流事件：%@ → 通知协调器重连", msg);
    if (self.onError) self.onError(msg);
    if (self.onDisconnect) self.onDisconnect(msg);
}

- (void)dealloc {
    [self stop];
}

@end
