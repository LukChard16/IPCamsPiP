#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>

/// 有界像素缓冲队列（R2 重构）：解码线程 enqueue，渲染线程 dequeue。
/// 容量固定，满时丢弃"最旧"帧并 retain 新帧 —— 保证队列里永远是最新 N 帧，
/// 消费者落后时只承受有界延迟（追帧），不会像旧直灌那样无限堆积旧帧。
/// 线程安全：pthread_mutex 保护，enqueue/dequeue 可跨线程并发。
@interface BoundedFrameQueue : NSObject

/// capacity 默认 3（约 100ms@30fps 的缓冲，够吸收码流抖动又不累积延迟）
- (instancetype)initWithCapacity:(NSUInteger)capacity;

/// 入队一帧（内部 CVPixelBufferRetain）。满则丢弃最旧的一帧。
- (void)enqueue:(CVPixelBufferRef)pixelBuffer;

/// 出队最旧的一帧（内部已 CVPixelBufferRetain，调用方负责 CVPixelBufferRelease）。空返回 NULL。
- (CVPixelBufferRef)dequeue;

/// 取"最新"一帧并清空队列其余帧（追帧：消费者落后时一步跳到最新，丢掉全部积压）。
/// 返回帧已 retain，调用方负责释放。空返回 NULL。
- (CVPixelBufferRef)dequeueLatestAndDiscardOlder;

/// 清空队列（重连/断流时用，避免送旧帧）。
- (void)clear;

/// 当前帧数（线程安全快照）。
- (NSUInteger)count;

/// 累计因满而丢弃的帧数（诊断用）。
- (NSUInteger)droppedCount;

@end
