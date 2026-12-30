#import "RoiConfig.h"

static NSString * const kRoiConfigKey = @"com.rtsp.pippip.roi_config_v1";
static const double kBaseW = 1224.0;
static const double kBaseH = 689.0;

// 1.6.0 定稿默认几何（FrameComposer.m 原静态常量）
static const double kDefCx = 931.817;
static const double kDefCy = 240.843;
static const double kDefUX = 368.0, kDefUY = 126.0;
static const double kDefSpecW = 304.858;

@implementation RoiConfig

- (instancetype)init {
    if ((self = [super init])) {
        [self resetToDefault];
    }
    return self;
}

+ (instancetype)defaultConfig {
    return [[self alloc] init];
}

- (void)resetToDefault {
    _cx = kDefCx;
    _cy = kDefCy;
    _angle = atan2(kDefUY, kDefUX);   // ≈18.91°；正交左边与原 (-82,237) 方向差 <0.1°
    _specW = kDefSpecW;
    _fullscreenRotation = M_PI / 2.0; // 90° 竖屏全屏
}

+ (instancetype)loadFromDefaults {
    RoiConfig *cfg = [self defaultConfig];
    NSDictionary *d = [[NSUserDefaults standardUserDefaults] dictionaryForKey:kRoiConfigKey];
    if (![d isKindOfClass:[NSDictionary class]]) return cfg;
    if (d[@"cx"]) cfg.cx = [d[@"cx"] doubleValue];
    if (d[@"cy"]) cfg.cy = [d[@"cy"] doubleValue];
    if (d[@"angle"]) cfg.angle = [d[@"angle"] doubleValue];
    if (d[@"specW"]) cfg.specW = [d[@"specW"] doubleValue];
    if (d[@"rotation"]) cfg.fullscreenRotation = [d[@"rotation"] doubleValue];
    // 安全钳制，防止异常存档导致仿射矩阵退化或画面倒转
    cfg.specW = MIN(MAX(cfg.specW, 40.0), kBaseW * 0.9);
    cfg.cx = MIN(MAX(cfg.cx, 0.0), kBaseW);
    cfg.cy = MIN(MAX(cfg.cy, 0.0), kBaseH);
    return cfg;
}

- (void)saveToDefaults {
    NSDictionary *d = @{
        @"cx": @(_cx), @"cy": @(_cy), @"angle": @(_angle),
        @"specW": @(_specW), @"rotation": @(_fullscreenRotation)
    };
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setObject:d forKey:kRoiConfigKey];
    [ud synchronize];
}

- (id)copyWithZone:(NSZone *)zone {
    RoiConfig *c = [[RoiConfig allocWithZone:zone] init];
    c.cx = _cx; c.cy = _cy; c.angle = _angle;
    c.specW = _specW; c.fullscreenRotation = _fullscreenRotation;
    return c;
}

@end
