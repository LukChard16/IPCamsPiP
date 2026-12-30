#import <UIKit/UIKit.h>
@class RoiConfig, PiPRenderer;

/// 2.0.11 全屏取景/旋转调试覆盖层（像截图软件一样拖框、拉角、旋转、调全屏角度）。
/// 退出时由 onFinish 回调通知 AppDelegate 移除并恢复手势。
@interface DebugOverlayView : UIView

- (instancetype)initWithFrame:(CGRect)frame
                       config:(RoiConfig *)config
                      renderer:(PiPRenderer *)renderer;

@property (nonatomic, copy) void (^onFinish)(void);

@end
