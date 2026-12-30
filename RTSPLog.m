#import "RTSPLog.h"
#import <QuartzCore/QuartzCore.h>
#import <pthread.h>

NSString *RTSPLogFilePath(void) {
    static NSString *path;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
        if (!docs.length) docs = NSTemporaryDirectory();
        path = [docs stringByAppendingPathComponent:@"ipcams-log.txt"];
    });
    return path;
}

#if RTSPLogEnabled

// ===== 日志引擎（宏关闭时整体不编译，零代码体积）=====
// 内存缓冲 + 后台串行队列落盘：
// 拉流/解码线程每帧都可能打日志，绝不能在这里做同步 I/O，否则会直接把首帧和播放节奏拖慢。
static NSTimeInterval gStartTime = 0;
static NSMutableString *gBuffer = nil;
static dispatch_queue_t gQueue = NULL;
static void *kQueueKey = &kQueueKey;

static const NSUInteger kFlushThreshold = 4 * 1024;           // 缓冲到 4KB 落一次盘（闪退最多丢 4KB）
static const unsigned long long kMaxFileBytes = 4 * 1024 * 1024;  // 单文件上限 4MB，超出滚动

static void RTSPLogInit(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gStartTime = CACurrentMediaTime();
        gBuffer = [NSMutableString stringWithCapacity:64 * 1024];
        gQueue = dispatch_queue_create("com.rtsp.pippip.log", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(gQueue, kQueueKey, (void *)1, NULL);
    });
}

/// 线程名：FFmpeg 的 rtsp/vt 线程各有名字，直接带上，能一眼看出是谁在打日志
static void RTSPThreadTag(char *buf, size_t len) {
    buf[0] = 0;
    if (pthread_getname_np(pthread_self(), buf, len) != 0 || buf[0] == 0) {
        snprintf(buf, len, "%s", [NSThread isMainThread] ? "main" : "bg");
    }
    buf[len - 1] = 0;
    if (len > 10) buf[10] = 0;
}

/// 只在 gQueue 上调用
static void RTSPLogFlushLocked(void) {
    if (gBuffer.length == 0) return;
    NSString *path = RTSPLogFilePath();
    NSData *data = [gBuffer dataUsingEncoding:NSUTF8StringEncoding];
    [gBuffer setString:@""];
    if (!data.length) return;

    NSFileManager *fm = [NSFileManager defaultManager];
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
    if (!attrs) {
        [fm createFileAtPath:path contents:nil attributes:nil];
        attrs = [fm attributesOfItemAtPath:path error:NULL];
    }
    unsigned long long size = attrs ? [attrs fileSize] : 0;

    if (size + data.length > kMaxFileBytes) {
        // 滚动：丢弃前半，保留后半，避免长期运行把磁盘写满
        NSData *old = [NSData dataWithContentsOfFile:path];
        NSUInteger keep = (NSUInteger)(kMaxFileBytes / 2);
        NSMutableData *merged = [NSMutableData dataWithCapacity:keep + data.length];
        if (old.length > keep) {
            [merged appendData:[old subdataWithRange:NSMakeRange(old.length - keep, keep)]];
        } else if (old) {
            [merged appendData:old];
        }
        [merged appendData:data];
        [merged writeToFile:path atomically:YES];
        return;
    }

    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) {
        [data writeToFile:path atomically:YES];
        return;
    }
    @try {
        [fh seekToEndOfFile];
        [fh writeData:data];
    } @catch (__unused NSException *e) {
        // 磁盘写失败不应该影响播放
    }
    [fh closeFile];
}

void RTSPLogFlush(void) {
    RTSPLogInit();
    if (dispatch_get_specific(kQueueKey)) {
        RTSPLogFlushLocked();
        return;
    }
    dispatch_sync(gQueue, ^{
        RTSPLogFlushLocked();
    });
}

void RTSPLogClear(void) {
    RTSPLogInit();
    dispatch_sync(gQueue, ^{
        [gBuffer setString:@""];
        [[NSFileManager defaultManager] removeItemAtPath:RTSPLogFilePath() error:NULL];
    });
}

void RTSPLog(NSString *fmt, ...) {
    RTSPLogInit();
    va_list args;
    va_start(args, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);

    char tag[16];
    RTSPThreadTag(tag, sizeof(tag));
    NSTimeInterval t = CACurrentMediaTime() - gStartTime;
    NSString *line = [NSString stringWithFormat:@"[%9.3f] %-10s| %@\n", t, tag, msg];

    // 不再走 NSLog：它要过一遍 os_log 与 stderr，多线程高频调用会打乱启动时序，
    // 上一版就是因为时序被推后，正好撞上 AVKit 的窗口状态夹缝。文件日志已经足够。
    dispatch_async(gQueue, ^{
        [gBuffer appendString:line];
        if (gBuffer.length >= kFlushThreshold) RTSPLogFlushLocked();
    });
}

#endif // RTSPLogEnabled

NSString *RTSPMaskedURL(NSString *url) {
    if (!url) return @"(nil)";
    NSURLComponents *c = [NSURLComponents componentsWithString:url];
    if (!c) return @"(无法解析 URL)";
    NSString *user = c.user ?: @"";
    NSString *masked = [NSString stringWithFormat:@"%@://%@%@@%@%@%@",
        c.scheme ?: @"rtsp", user, user.length ? @":***" : @"",
        c.host ?: @"", c.port ? [NSString stringWithFormat:@":%@", c.port] : @"",
        c.path ?: @""];
    return masked;
}
