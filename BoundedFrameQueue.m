#import "BoundedFrameQueue.h"
#import <pthread.h>

@interface BoundedFrameQueue () {
    pthread_mutex_t _lock;
    NSMutableArray<NSValue *> *_buffers;   // 每个元素包装 CVPixelBufferRef 指针
    NSUInteger _capacity;
    NSUInteger _dropped;
}
@end

@implementation BoundedFrameQueue

- (instancetype)initWithCapacity:(NSUInteger)capacity {
    self = [super init];
    if (self) {
        _capacity = capacity > 0 ? capacity : 3;
        _buffers = [NSMutableArray arrayWithCapacity:_capacity];
        pthread_mutex_init(&_lock, NULL);
    }
    return self;
}

static NSValue *TPWrapPB(CVPixelBufferRef pb) {
    return [NSValue valueWithPointer:(const void *)pb];
}
static CVPixelBufferRef TPUnwrapPB(NSValue *v) {
    return (CVPixelBufferRef)[v pointerValue];
}

- (void)enqueue:(CVPixelBufferRef)pixelBuffer {
    if (!pixelBuffer) return;
    CVPixelBufferRetain(pixelBuffer);
    NSValue *wrapped = TPWrapPB(pixelBuffer);
    pthread_mutex_lock(&_lock);
    // 满：丢最旧的一帧，释放其 retain
    while (_buffers.count >= _capacity) {
        NSValue *old = _buffers.firstObject;
        [_buffers removeObjectAtIndex:0];
        CVPixelBufferRelease(TPUnwrapPB(old));
        _dropped++;
    }
    [_buffers addObject:wrapped];
    pthread_mutex_unlock(&_lock);
}

- (CVPixelBufferRef)dequeue {
    pthread_mutex_lock(&_lock);
    CVPixelBufferRef pb = NULL;
    if (_buffers.count > 0) {
        NSValue *first = _buffers.firstObject;
        [_buffers removeObjectAtIndex:0];
        pb = TPUnwrapPB(first);
        CVPixelBufferRetain(pb);   // 交给调用方
    }
    pthread_mutex_unlock(&_lock);
    return pb;
}

- (CVPixelBufferRef)dequeueLatestAndDiscardOlder {
    pthread_mutex_lock(&_lock);
    CVPixelBufferRef pb = NULL;
    if (_buffers.count > 0) {
        NSValue *last = _buffers.lastObject;
        pb = TPUnwrapPB(last);
        CVPixelBufferRetain(pb);   // 交给调用方
        // 释放其余全部（含 last 自身在队列里的那份 retain）
        for (NSValue *v in _buffers) {
            CVPixelBufferRelease(TPUnwrapPB(v));
        }
        [_buffers removeAllObjects];
    }
    pthread_mutex_unlock(&_lock);
    return pb;
}

- (void)clear {
    pthread_mutex_lock(&_lock);
    for (NSValue *v in _buffers) {
        CVPixelBufferRelease(TPUnwrapPB(v));
    }
    [_buffers removeAllObjects];
    pthread_mutex_unlock(&_lock);
}

- (NSUInteger)count {
    pthread_mutex_lock(&_lock);
    NSUInteger n = _buffers.count;
    pthread_mutex_unlock(&_lock);
    return n;
}

- (NSUInteger)droppedCount {
    pthread_mutex_lock(&_lock);
    NSUInteger d = _dropped;
    pthread_mutex_unlock(&_lock);
    return d;
}

- (void)dealloc {
    [self clear];
    pthread_mutex_destroy(&_lock);
}

@end
