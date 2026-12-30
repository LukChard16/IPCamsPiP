//
//  PiPSession.h
//  IPCamsPiP
//
//  1.9.0 重构核心：PiP 生命周期状态机。
//  所有影响"PiP 窗口存活"的事件（didStart / didStop / 来电 / 挂断 / 前后台）
//  都投递到这里，由唯一决策点决定"退出 / 挂起 / 恢复"，
//  取代此前散落在 AppDelegate / StreamCoordinator / PiPRenderer 三处的各自为政。
//
//  关键区分（用户选定方案 A）：来电必发音频中断通知，用户划掉小窗不发。
//  · 中断中的 didStop  → 系统因来电停窗 → 挂起，绝不退出，等挂断恢复；
//  · 非中断的 didStop  → 用户主动关窗   → 执行退出策略（exit(0)）。
//

#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, PiPSessionState) {
    PiPSessionStateIdle = 0,        // 未启动
    PiPSessionStateStarting,        // 正在起窗
    PiPSessionStateActive,          // 窗口显示中
    PiPSessionStateInterrupted,     // 来电中断中（窗口可能在、也可能已被系统停）
    PiPSessionStateSuspended,       // 因来电被系统停窗 → 挂起等待恢复
    PiPSessionStateClosed,          // 用户主动关窗
};

typedef NS_ENUM(NSInteger, PiPSessionEvent) {
    PiPSessionEventStart = 0,       // 管线启动，准备起窗
    PiPSessionEventDidStart,        // PiP 窗口已出现
    PiPSessionEventDidStop,         // PiP 窗口消失（按中断状态区分来源）
    PiPSessionEventAudioBegan,      // 音频中断开始（来电）
    PiPSessionEventAudioEnded,      // 音频中断结束（挂断 / 拒接）
    PiPSessionEventEnterBackground, // App 进后台
    PiPSessionEventEnterForeground, // App 回前台
};

@class PiPSession;

@protocol PiPSessionDelegate <NSObject>
/// 判定为"用户主动关窗" → 执行退出策略（由 AppDelegate 提供的 exit(0)）
- (void)piPSessionRequestUserClose:(PiPSession *)session;
/// 判定为"来电结束" → 恢复音频会话 + 复用原控制器重新拉起 PiP
- (void)piPSessionRequestResumePiP:(PiPSession *)session;
@end

@interface PiPSession : NSObject
@property (nonatomic, weak) id<PiPSessionDelegate> delegate;
@property (nonatomic, readonly) PiPSessionState state;
@property (nonatomic, readonly) BOOL interruptionActive;   // 当前是否处于音频中断（来电）中

/// 唯一事件入口：所有状态迁移与副作用决策都从这里走
- (void)postEvent:(PiPSessionEvent)event;
- (NSString *)stateName;
@end
