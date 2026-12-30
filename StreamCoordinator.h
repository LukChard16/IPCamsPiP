#import <Foundation/Foundation.h>
#import "PipelineState.h"
#import "PiPSession.h"

@class UIView;   // 仅需指针类型，前向声明避免头文件耦合 UIKit
@class PiPRenderer;

/// 管线协调器（R2 重构核心）：集中持有整条推流管线并编排其生命周期。
/// 职责边界：
///  - AppDelegate 只保留 UI（地址配置/快捷项/URL Scheme）与生命周期事件转发；
///  - 所有"拉流→解码→送帧"对象的装配、断流重连、前后台/中断恢复，全部收敛到这里；
///  - 状态迁移只走 PipelineState 状态机，恢复逻辑只有一个决策点。
///
/// 断流策略(a)：断流后保留 PiP 窗口与解码会话，指数退避(0.5/1/2/4/8s)重建拉流，
/// 不必用户重开 App；重连期间送帧层保持最后一帧，不 flush、不黑屏。
@interface StreamCoordinator : NSObject <PiPSessionDelegate>

/// PiP 生命周期状态机（1.9.0 重构核心）：didStop 时由它唯一裁决"退出 / 挂起 / 恢复"。
@property (nonatomic, strong, readonly) PiPSession *pipSession;

/// 以某个 RTSP 地址启动整条管线（幂等：内部先 stop 再建）。
/// @param url        RTSP 地址
/// @param hostView   PiP 承载 view（隐藏渲染用）
/// @param launchTime App 启动时刻（CACurrentMediaTime），用于启动耗时诊断
/// @param silentMode 静默出窗标志
- (void)startWithURL:(NSString *)url
            hostView:(UIView *)hostView
          launchTime:(NSTimeInterval)launchTime
         silentMode:(BOOL)silentMode;

/// 彻底停止并释放整条管线（换地址/关窗）。停止后不再自愈重连。
- (void)stop;

/// 当前是否正在运行（Playing/Reconnecting/Connecting）。
- (BOOL)isRunning;
/// 当前状态（诊断/日志用）。
- (PipelineStateValue)currentState;
/// 2.0.11：当前送帧器（供调试覆盖层做取景/旋转实时联动）。
- (PiPRenderer *)currentRenderer;

#pragma mark - 生命周期事件（由 AppDelegate 转发）
/// App 进入后台：落盘日志 + 保活音频。
- (void)applicationDidEnterBackground;
/// App 回到前台：激活音频 + 视情况重建解码会话 + PiP 恢复。
- (void)applicationDidBecomeActive;
/// 音频中断开始/结束。
- (void)handleAudioInterruptionBegan;
- (void)handleAudioInterruptionEnded;

/// 用户主动关窗的退出动作（由 AppDelegate 提供 exit(0)）。
/// 注意：是否触发由 pipSession 裁决——只有"非来电中断"的 didStop 才会回调它。
@property (nonatomic, copy) void (^onPiPStoppedByUser)(void);

@end
