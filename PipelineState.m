#import "PipelineState.h"
#import "RTSPLog.h"

@implementation PipelineState

- (instancetype)init {
    self = [super init];
    if (self) {
        _current = PipelineStateIdle;
    }
    return self;
}

static NSString *TPStateName(PipelineStateValue s) {
    switch (s) {
        case PipelineStateIdle:         return @"Idle";
        case PipelineStateConnecting:   return @"Connecting";
        case PipelineStatePlaying:      return @"Playing";
        case PipelineStateReconnecting: return @"Reconnecting";
        case PipelineStateStopped:      return @"Stopped";
    }
    return @"?";
}

static NSString *TPEventName(PipelineEvent e) {
    switch (e) {
        case PipelineEventStart:        return @"Start";
        case PipelineEventConnected:    return @"Connected";
        case PipelineEventFirstFrame:   return @"FirstFrame";
        case PipelineEventDisconnect:   return @"Disconnect";
        case PipelineEventRetryTick:    return @"RetryTick";
        case PipelineEventStop:         return @"Stop";
        case PipelineEventInterruption: return @"Interruption";
    }
    return @"?";
}

/// 合法转换表：Idle→Connecting/Stopped；Connecting→Playing/Reconnecting/Stopped；
/// Playing→Reconnecting/Stopped；Reconnecting→Connecting/Playing/Stopped；任何→Stopped。
/// Reconnecting→Connecting 表示"退避结束、重新开流"；→Playing 表示"重连后首帧已到"。
- (BOOL)isLegalFrom:(PipelineStateValue)from to:(PipelineStateValue)to {
    if (from == to) return NO;
    if (to == PipelineStateStopped) return YES;         // 任何状态都能主动停止
    switch (from) {
        case PipelineStateIdle:
            return to == PipelineStateConnecting;
        case PipelineStateConnecting:
            return to == PipelineStatePlaying || to == PipelineStateReconnecting;
        case PipelineStatePlaying:
            return to == PipelineStateReconnecting;
        case PipelineStateReconnecting:
            return to == PipelineStateConnecting || to == PipelineStatePlaying;
        case PipelineStateStopped:
            return to == PipelineStateConnecting;        // 停止后可再次启动
    }
    return NO;
}

- (BOOL)transitionTo:(PipelineStateValue)target event:(PipelineEvent)event {
    PipelineStateValue old = _current;
    if (old == target) return NO;
    if (![self isLegalFrom:old to:target]) {
        RTSPLog(@"[状态机] 拒绝非法迁移 %@→%@ (事件 %@)", TPStateName(old), TPStateName(target), TPEventName(event));
        return NO;
    }
    _current = target;
    RTSPLog(@"[状态机] %@ → %@ (事件 %@)", TPStateName(old), TPStateName(target), TPEventName(event));
    id<PipelineStateDelegate> d = self.delegate;
    if (d && [d respondsToSelector:@selector(pipelineState:didChange:from:event:)]) {
        [d pipelineState:self didChange:target from:old event:event];
    }
    return YES;
}

- (BOOL)isStreaming {
    return _current == PipelineStatePlaying || _current == PipelineStateReconnecting;
}

@end
