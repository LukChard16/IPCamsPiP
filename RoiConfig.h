#import <Foundation/Foundation.h>

/// 2.0.11 可自定义取景配置。
/// 取景框几何统一在基准系 1224×689 表达，与 4K/720p 源分辨率无关；
/// 默认值严格等于 1.6.0 定稿的静态常量（斜框角度误差 <0.1°）。
@interface RoiConfig : NSObject <NSCopying>

@property (nonatomic, assign) double cx;                  // 取景框中心 X（基准系）
@property (nonatomic, assign) double cy;                  // 取景框中心 Y（基准系）
@property (nonatomic, assign) double angle;               // 顶边方向角（弧度），左边 = angle + π/2
@property (nonatomic, assign) double specW;               // 取景宽（基准系），高 = specW × 9/16
@property (nonatomic, assign) double fullscreenRotation;  // App 全屏旋转角（弧度），默认 π/2

+ (instancetype)defaultConfig;
+ (instancetype)loadFromDefaults;
- (void)saveToDefaults;
- (void)resetToDefault;

@end
