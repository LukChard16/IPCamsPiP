//
//  PiPSession.m
//  IPCamsPiP
//
//  1.9.0 重构核心：PiP 生命周期状态机的唯一决策点。
//

#import "PiPSession.h"
#import "RTSPLog.h"

@interface PiPSession ()
@property (nonatomic, readwrite) PiPSessionState state;
@property (nonatomic, readwrite) BOOL interruptionActive;
@property (nonatomic, assign) NSInteger didStopSequence;

// 竞态处理：iOS 来电时"音频中断 Began"与"PiP didStop"到达顺序不固定。
// 若 didStop 先于 Began 到达，只看当时的中断标志会误判为用户关窗而退出——正是要修的 bug。
// 做法：didStop 不立刻裁决，开一个短裁决窗口，窗口内出现任何音频中断事件即判为来电。
@property (nonatomic, assign) BOOL stopVerdictPending;          // didStop 裁决是否挂起中
@property (nonatomic, assign) BOOL interruptionSeenInWindow;    // 裁决窗口内是否见到中断事件
@end

@implementation PiPSession

- (instancetype)init {
    self = [super init];
    if (self) {
        _state = PiPSessionStateIdle;
        _interruptionActive = NO;
        _didStopSequence = 0;
    }
    return self;
}

#pragma mark - 唯一事件入口

- (void)postEvent:(PiPSessionEvent)event {
    PiPSessionState old = _state;

    switch (event) {
        case PiPSessionEventStart:
            // 从 Idle/Closed 进入启动态。从 Closed（换地址重开）也允许。
            _state = PiPSessionStateStarting;
            break;

        case PiPSessionEventDidStart:
            // 窗口真的起来了。来电中也可能 didStart（复用控制器重新拉起）。
            _state = PiPSessionStateActive;
            break;

        case PiPSessionEventAudioBegan:
            // 来电：先置中断标志，再把 Active/Starting 挂到 Interrupted。
            _interruptionActive = YES;
            // 若正在 didStop 裁决窗口内，标记"见到中断" → 这次 didStop 判为来电。
            if (_stopVerdictPending) _interruptionSeenInWindow = YES;
            if (_state == PiPSessionStateActive || _state == PiPSessionStateStarting) {
                _state = PiPSessionStateInterrupted;
            }
            break;

        case PiPSessionEventDidStop: {
            _didStopSequence++;
            RTSPLog(@"[PiPSession] didStop#%ld 中断中=%d 当前态=%@",
                    (long)_didStopSequence, _interruptionActive, [self nameOfState:old]);
            if (_interruptionActive) {
                // 中断标志已置 → 明确是来电导致停窗，立即挂起，绝不 exit。
                _state = PiPSessionStateSuspended;
            } else {
                // 中断标志未置，但 Began 可能在途：开裁决窗口等一小段，避免误杀。
                [self scheduleStopVerdict];
            }
            break;
        }

        case PiPSessionEventAudioEnded:
            // 挂断/拒接：清中断标志。
            _interruptionActive = NO;
            if (_stopVerdictPending) _interruptionSeenInWindow = YES;
            if (_state == PiPSessionStateSuspended || _state == PiPSessionStateInterrupted) {
                // 从挂起态恢复：请求协调器复用控制器重新拉起 PiP。
                _state = PiPSessionStateStarting;
                [self notifyResumePiP];
            }
            break;

        case PiPSessionEventEnterBackground:
            // 前后台不改变"来电 vs 手动关"的判定，仅记录；保活/解码重建由协调器负责。
            break;

        case PiPSessionEventEnterForeground:
            break;
    }

    if (old != _state) {
        RTSPLog(@"[PiPSession] %@ --(%@)--> %@  [中断=%d]",
                [self nameOfState:old], [self nameOfEvent:event],
                [self stateName], _interruptionActive);
    }
}

#pragma mark - didStop 裁决窗口

/// didStop 时若中断标志还没置（来电 Began 可能在途），延迟一小段再裁决：
/// 窗口内出现 Began/Ended → 判为来电 → 挂起不退出；否则判为用户关窗 → 退出。
/// 这样不依赖事件到达顺序，避免"来电误杀进程"或"手动关窗卡住不退"。
- (void)scheduleStopVerdict {
    if (_stopVerdictPending) return;   // 窗口已开，合并
    _stopVerdictPending = YES;
    _interruptionSeenInWindow = NO;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        PiPSession *s = weakSelf;
        if (!s || !s.stopVerdictPending) return;
        s.stopVerdictPending = NO;
        if (s.interruptionSeenInWindow) {
            RTSPLog(@"[PiPSession] 裁决窗口内见到中断 → 判为来电停窗，挂起不退出");
            s.state = PiPSessionStateSuspended;
        } else {
            RTSPLog(@"[PiPSession] 裁决窗口内无中断 → 判为用户关窗，执行退出");
            s.state = PiPSessionStateClosed;
            [s notifyUserClose];
        }
    });
}

#pragma mark - 副作用（经 delegate 回调出去，状态机本身不碰 UI / 进程）

- (void)notifyUserClose {
    id<PiPSessionDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(piPSessionRequestUserClose:)]) {
        [d piPSessionRequestUserClose:self];
    }
}

- (void)notifyResumePiP {
    id<PiPSessionDelegate> d = self.delegate;
    if ([d respondsToSelector:@selector(piPSessionRequestResumePiP:)]) {
        [d piPSessionRequestResumePiP:self];
    }
}

#pragma mark - 名称（日志）

- (NSString *)stateName {
    return [self nameOfState:self.state];
}

- (NSString *)nameOfState:(PiPSessionState)s {
    switch (s) {
        case PiPSessionStateIdle:        return @"Idle";
        case PiPSessionStateStarting:    return @"Starting";
        case PiPSessionStateActive:      return @"Active";
        case PiPSessionStateInterrupted: return @"Interrupted";
        case PiPSessionStateSuspended:   return @"Suspended";
        case PiPSessionStateClosed:      return @"Closed";
    }
    return @"Unknown";
}

- (NSString *)nameOfEvent:(PiPSessionEvent)e {
    switch (e) {
        case PiPSessionEventStart:           return @"Start";
        case PiPSessionEventDidStart:        return @"DidStart";
        case PiPSessionEventDidStop:         return @"DidStop";
        case PiPSessionEventAudioBegan:      return @"AudioBegan";
        case PiPSessionEventAudioEnded:      return @"AudioEnded";
        case PiPSessionEventEnterBackground: return @"EnterBackground";
        case PiPSessionEventEnterForeground: return @"EnterForeground";
    }
    return @"Unknown";
}

@end
