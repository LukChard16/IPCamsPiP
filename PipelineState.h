#import <Foundation/Foundation.h>

/// 管线状态（R2 重构）：整条推流管线的生命周期收敛到这 5 个状态。
/// 所有状态迁移必须走 PipelineState.transitionTo，禁止散落的 BOOL 各自为政。
typedef NS_ENUM(NSUInteger, PipelineStateValue) {
    PipelineStateIdle = 0,        // 未启动 / 已停止
    PipelineStateConnecting,     // 正在开流（首次连接）
    PipelineStatePlaying,        // 拉流+解码+送帧正常
    PipelineStateReconnecting,   // 断流后指数退避重连（PiP 窗口保留）
    PipelineStateStopped,        // 主动停止（换地址/关窗），不再自愈
};

/// 触发状态迁移的事件来源（仅用于日志可追溯）。
typedef NS_ENUM(NSUInteger, PipelineEvent) {
    PipelineEventStart = 0,
    PipelineEventConnected,
    PipelineEventFirstFrame,
    PipelineEventDisconnect,
    PipelineEventRetryTick,
    PipelineEventStop,
    PipelineEventInterruption,
};

@class PipelineState;

/// 状态机代理：状态机只负责"合法迁移 + 日志"，具体副作用由持有者(coordinator)在此回调里做。
@protocol PipelineStateDelegate <NSObject>
- (void)pipelineState:(PipelineState *)machine
           didChange:(PipelineStateValue)newState
                from:(PipelineStateValue)oldState
               event:(PipelineEvent)event;
@end

@interface PipelineState : NSObject
@property (nonatomic, assign, readonly) PipelineStateValue current;
@property (nonatomic, weak) id<PipelineStateDelegate> delegate;

/// 请求迁移。内部按合法转换表校验：非法请求记日志并忽略，返回 NO。
- (BOOL)transitionTo:(PipelineStateValue)target event:(PipelineEvent)event;

/// 是否处于"流在运行"的状态（Playing 或 Reconnecting）——渲染泵据此决定是否继续送帧。
- (BOOL)isStreaming;

@end
