#import "AppDelegate.h"
#import "StreamCoordinator.h"
#import "RTSPLog.h"
#import "RoiConfig.h"
#import "PiPRenderer.h"
#import "DebugOverlayView.h"
#import <AVFoundation/AVFoundation.h>
#import <AVKit/AVKit.h>
#import <UIKit/UIWindow.h>
#import <QuartzCore/QuartzCore.h>

// 唯一配置源：NSUserDefaults，启动只读这一处，永不碰剪贴板
// 1.7.0：单地址拆成 4K/720p 双通道 + 记住上次通道
static NSString * const kURL4KKey       = @"com.rtsp.pippip.url_4k";
static NSString * const kURL720Key      = @"com.rtsp.pippip.url_720";
static NSString * const kLastChannelKey = @"com.rtsp.pippip.last_channel";
static NSString * const kLegacyURLKey   = @"com.rtsp.pippip.saved_url";  // 老版本单地址，仅迁移用
static NSString * const kChannel4K      = @"4k";
static NSString * const kChannel720     = @"720p";
static NSString * const kShortcutSetURL = @"com.rtsp.pippip.seturl";
static NSString * const kShortcut4K     = @"com.rtsp.pippip.4k";
static NSString * const kShortcut720    = @"com.rtsp.pippip.720p";
static NSString * const kShortcutDebug  = @"com.rtsp.pippip.debug";
static NSString * const kDebugModeKey   = @"com.rtsp.pippip.debug_mode";

@interface AppDelegate ()
// R2 重构：整条推流管线由 StreamCoordinator 统一持有与编排，AppDelegate 只管 UI + 生命周期转发。
@property (nonatomic, strong) StreamCoordinator *coordinator;
@property (nonatomic, assign) BOOL addressEditorVisible;   // 防止冷启动时 launchOptions 与 delegate 双触发弹两次
@property (nonatomic, assign) NSTimeInterval launchTime;       // 启动时刻，用于统计"启动 → 出窗"耗时
@property (nonatomic, assign) BOOL silentLaunch;            // H1：rtsppip://?silent=1 → 静默出窗（无黑屏跳转）
@property (nonatomic, strong) DebugOverlayView *debugOverlay; // 2.0.11 取景调试覆盖层
@end

@implementation AppDelegate

- (BOOL)application:(UIApplication *)application
didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    UIDevice *dev = [UIDevice currentDevice];
    (void)dev;
    RTSPLog(@"===== App 启动 =====");
    RTSPLog(@"设备: %@ / iOS %@ / 机型 %@", dev.name, dev.systemVersion, dev.model);
    CGRect scr = [UIScreen mainScreen].bounds;
    RTSPLog(@"屏幕: %.0fx%.0f @%.0fx | PiP 支持: %d",
            scr.size.width, scr.size.height, [UIScreen mainScreen].scale,
            [AVPictureInPictureController isPictureInPictureSupported]);

    // 音频会话必须在启动早期就激活：iOS 判断 isPictureInPicturePossible 依赖 App 有 active 的
    // playback 会话。上一版把它挪到 didStart 之后 → 死锁（PiP 起不来 → 音频不激活 → PiP 永远起不来），
    // 表现就是"全屏画面 16 秒不缩、连提示都不出现"。异步执行，不占启动主路径。
    self.launchTime = CACurrentMediaTime();
    // 启动早期激活 playback 会话（PiP possible 依赖它）。中断监听由 StreamCoordinator 在管线启动时注册。
    AVAudioSession *session = [AVAudioSession sharedInstance];
    [session setCategory:AVAudioSessionCategoryPlayback error:nil];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [session setActive:YES error:nil];
    });

    // 正式版：无主界面。纯黑空 VC，不挂任何控件；PiP 起来后自动退后台，用户只看到悬浮窗。
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor blackColor];
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];

    // H1：URL 冷启动带 silent=1 时，先把 window 与根视图背景置透明，避免起窗前闪黑屏。
    // 承载 view（含 displayLayer/黑遮罩/HUD）由 PiPRenderer 在 silentMode 下整体移出屏幕。
    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if (launchURL && [[launchURL absoluteString] rangeOfString:@"silent=1"].location != NSNotFound) {
        self.silentLaunch = YES;
        self.window.backgroundColor = [UIColor clearColor];
        root.view.backgroundColor = [UIColor clearColor];
        RTSPLog(@"[H1] 静默启动：window 透明，承载层将移出屏幕");
    }

    if (![AVPictureInPictureController isPictureInPictureSupported]) {
        [self showTipAndExit:@"此设备不支持画中画（PiP）"];
        return YES;
    }

    __weak typeof(self) weakSelf = self;

    // 1.7.0：老版本单地址迁移到 4K 通道（一次性，不丢配置）
    [self migrateLegacyURLIfNeeded];
    [self refreshShortcutItems];

    // 长按图标快捷项冷启动：系统只给 launchOptions，不走 performActionForShortcutItem
    UIApplicationShortcutItem *shortcut = launchOptions[UIApplicationLaunchOptionsShortcutItemKey];
    if (shortcut) {
        RTSPLog(@"冷启动来自快捷菜单：%@", shortcut.type);
        // 2.0.11：【调试】切换取景调试模式，之后继续正常起管线（不提前 return）
        if ([shortcut.type isEqualToString:kShortcutDebug]) {
            [self toggleDebugMode];
        }
        if ([shortcut.type isEqualToString:kShortcutSetURL]) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf showChannelPicker];
            });
            return YES;
        }
        if ([shortcut.type isEqualToString:kShortcut4K] || [shortcut.type isEqualToString:kShortcut720]) {
            NSString *ch = [shortcut.type isEqualToString:kShortcut4K] ? kChannel4K : kChannel720;
            [self setLastChannel:ch];   // 点了就成默认通道
            NSString *addr = [self savedURLForChannel:ch];
            if (addr.length) {
                RTSPLog(@"快捷启动 %@ 通道: %@", ch, RTSPMaskedURL(addr));
                [self startPipelineWithURL:addr];
            } else {
                // 该通道没存过：弹输入框预填（空），存为这个通道的地址
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    [weakSelf showAddressEditorForChannel:ch draft:nil
                                                  message:[NSString stringWithFormat:@"首次使用 %@，请输入 RTSP 地址", [ch uppercaseString]]];
                });
            }
            return YES;
        }
    }

    // URL Scheme 冷启动：openURL 会紧接着处理地址，这里跳过自动启动，避免建两次管线
    if (launchOptions[UIApplicationLaunchOptionsURLKey]) return YES;

    // 1.7.0：普通启动 = 用"上次通道"的地址
    NSString *ch = [self lastChannel];
    NSString *saved = [self savedURLForChannel:ch];
    if (saved.length) {
        RTSPLog(@"使用上次通道(%@)地址启动: %@", ch, RTSPMaskedURL(saved));
        [self startPipelineWithURL:saved];
    } else {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf showAddressEditorForChannel:ch draft:nil message:@"首次使用，请输入摄像头 RTSP 地址"];
        });
    }
    // 2.0.11：调试模式开启时，等管线/承载层就绪后挂上调试覆盖层
    if ([[NSUserDefaults standardUserDefaults] boolForKey:kDebugModeKey]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf setDebugOverlayVisible:YES];
        });
    }
    return YES;
}

#pragma mark - 外部 App 拉起（URL Scheme: rtsppip://）

/// 其他 App 调用：rtsppip://              → 用已保存地址启动（单纯启动）
///              rtsppip://?url=<rtsp地址> → 覆盖地址并启动（换地址看）
/// rtsp 地址含 :// 和 ?&，调用方须 percent-encode（addingPercentEncoding）。
- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
    if (![[url.scheme lowercaseString] isEqualToString:@"rtsppip"]) return NO;
    NSString *full = url.absoluteString;
    NSString *newURL = nil;

    // H1：silent=1 → 静默出窗（含 ?silent=1 与 &silent=1 两种拼法）
    if ([full rangeOfString:@"silent=1"].location != NSNotFound) {
        self.silentLaunch = YES;
        self.window.backgroundColor = [UIColor clearColor];
        self.window.rootViewController.view.backgroundColor = [UIColor clearColor];
        RTSPLog(@"[H1] openURL 静默标志：window 透明");
    }

    // 解析 query 里的 url 参数（手动 decode，兼容 NSURLComponents 的内存释放问题）
    NSRange q = [full rangeOfString:@"?url="];
    if (q.location != NSNotFound) {
        NSString *enc = [full substringFromIndex:NSMaxRange(q)];
        // H1：兼容 ?url=<地址>&silent=1 —— 剥掉 &silent 尾巴，别让它混进 rtsp 地址
        NSRange amp = [enc rangeOfString:@"&silent"];
        if (amp.location != NSNotFound) enc = [enc substringToIndex:amp.location];
        newURL = [enc stringByRemovingPercentEncoding];
    }

    // 1.7.0：URL Scheme 换地址 → 存到"上次通道"（保持原有外部调用行为不变）
    NSString *ch = [self lastChannel];
    if (newURL.length) {
        NSString *trimmed = [newURL stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([trimmed.lowercaseString hasPrefix:@"rtsp://"] && trimmed.length >= 12) {
            [self saveURL:trimmed forChannel:ch];
            [self startPipelineWithURL:trimmed];
        } else {
            // 传了非法地址：退回已存地址，不打断
            NSString *saved = [self savedURLForChannel:ch];
            if (saved.length) [self startPipelineWithURL:saved];
        }
    } else {
        // 裸 rtsppip:// —— 用上次通道地址启动；若从未配置则弹输入框
        NSString *saved = [self savedURLForChannel:ch];
        if (saved.length) {
            [self startPipelineWithURL:saved];
        } else {
            [self showAddressEditorForChannel:ch draft:nil message:nil];
        }
    }
    return YES;
}

#pragma mark - 地址配置（1.7.0：4K/720p 双通道 + 上次通道记忆）

/// 老版本单地址迁移到 4K 通道（一次性）
- (void)migrateLegacyURLIfNeeded {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    NSString *legacy = [ud stringForKey:kLegacyURLKey];
    if (legacy.length && ![ud stringForKey:kURL4KKey]) {
        [ud setObject:legacy forKey:kURL4KKey];
        if (![ud stringForKey:kLastChannelKey]) [ud setObject:kChannel4K forKey:kLastChannelKey];
        [ud synchronize];
        RTSPLog(@"[迁移] 老单地址 → 4K 通道: %@", RTSPMaskedURL(legacy));
    }
}

- (NSString *)lastChannel {
    NSString *c = [[NSUserDefaults standardUserDefaults] stringForKey:kLastChannelKey];
    return [c isEqualToString:kChannel720] ? kChannel720 : kChannel4K;   // 默认 4K
}

- (void)setLastChannel:(NSString *)ch {
    [[NSUserDefaults standardUserDefaults] setObject:ch forKey:kLastChannelKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    RTSPLog(@"默认通道 → %@", ch);
}

- (NSString *)savedURLForChannel:(NSString *)ch {
    NSString *key = [ch isEqualToString:kChannel720] ? kURL720Key : kURL4KKey;
    return [[NSUserDefaults standardUserDefaults] stringForKey:key];
}

- (void)saveURL:(NSString *)url forChannel:(NSString *)ch {
    NSString *key = [ch isEqualToString:kChannel720] ? kURL720Key : kURL4KKey;
    [[NSUserDefaults standardUserDefaults] setObject:url forKey:key];
    [[NSUserDefaults standardUserDefaults] synchronize];
    RTSPLog(@"[保存] %@ 通道地址: %@", ch, RTSPMaskedURL(url));
}

/// 「设置地址」弹通道选择：点哪个就把哪个设为默认通道（不播放一次），再预填该通道旧地址改
- (void)showChannelPicker {
    if (self.addressEditorVisible) return;
    NSString *cur = [self lastChannel];
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:@"设置哪个通道的地址？"
                                                                  message:[NSString stringWithFormat:@"当前默认通道：%@", [cur uppercaseString]]
                                                           preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"4K%@", [cur isEqualToString:kChannel4K] ? @"（当前）" : @""]
                                              style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf setLastChannel:kChannel4K];   // 点了就成默认通道，先不播放
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf showAddressEditorForChannel:kChannel4K draft:nil message:nil];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:[NSString stringWithFormat:@"720p%@", [cur isEqualToString:kChannel720] ? @"（当前）" : @""]
                                              style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        [weakSelf setLastChannel:kChannel720];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf showAddressEditorForChannel:kChannel720 draft:nil message:nil];
        });
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    [self.window.rootViewController presentViewController:sheet animated:YES completion:nil];
}

/// 地址输入框：预填该通道已存地址（或传入 draft）；保存后设为默认通道并播放
- (void)showAddressEditorForChannel:(NSString *)ch draft:(NSString *)draft message:(NSString *)message {
    if (self.addressEditorVisible) return;
    self.addressEditorVisible = YES;

    NSString *saved = [self savedURLForChannel:ch];
    if (!draft.length) draft = saved ?: @"";

    // 进设置先停掉正在跑的管线，避免旧地址继续拉流/解码/占音频
    [self stopPipeline];

    __weak typeof(self) weakSelf = self;
    UIAlertController *alert =
        [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"%@ 通道地址", [ch uppercaseString]]
                                            message:(message ?: @"输入 rtsp:// 开头的摄像头地址")
                                     preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = draft;
        tf.placeholder = @"rtsp://user:pass@192.168.1.10:554/...";
        tf.keyboardType = UIKeyboardTypeURL;
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    __weak UIAlertController *weakAlert = alert;
    [alert addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:^(UIAlertAction *a) {
        weakSelf.addressEditorVisible = NO;
        // 有旧地址就继续播该通道旧地址；从未配置过则退出，避免停在黑屏不知所措
        if (saved.length) {
            [weakSelf startPipelineWithURL:saved];
        } else {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                exit(0);
            });
        }
    }]];

    [alert addAction:[UIAlertAction actionWithTitle:@"保存并播放" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
        weakSelf.addressEditorVisible = NO;
        NSString *text = weakAlert.textFields.firstObject.text ?: @"";
        NSString *trimmed = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        // 粗校验：必须 rtsp:// 开头且够长（真正的合法性交给 avformat 报错）
        if (![trimmed.lowercaseString hasPrefix:@"rtsp://"] || trimmed.length < 12) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [weakSelf showAddressEditorForChannel:ch draft:trimmed message:@"地址格式不对，必须以 rtsp:// 开头（且不能太短）"];
            });
            return;
        }
        [weakSelf setLastChannel:ch];       // 保存即设为默认通道
        [weakSelf saveURL:trimmed forChannel:ch];
        [weakSelf startPipelineWithURL:trimmed];
    }]];

    [self.window.rootViewController presentViewController:alert animated:YES completion:^{
        [alert.textFields.firstObject becomeFirstResponder];
    }];
}

/// 停止并释放整条管线（换地址 / 进设置时调用）—— 委托给协调器
- (void)stopPipeline {
    [self.coordinator stop];
}

- (void)application:(UIApplication *)application
performActionForShortcutItem:(UIApplicationShortcutItem *)shortcutItem
  completionHandler:(void (^)(BOOL))completionHandler {
    if ([shortcutItem.type isEqualToString:kShortcutSetURL]) {
        [self showChannelPicker];
        completionHandler(YES);
        return;
    }
    // 2.0.11：热启动长按【调试】/【关闭调试】切换取景调试模式
    if ([shortcutItem.type isEqualToString:kShortcutDebug]) {
        [self toggleDebugMode];
        completionHandler(YES);
        return;
    }
    // 1.7.0：热启动长按 4K/720p —— 设为默认通道 + 取该通道地址播放（没存过弹框）
    if ([shortcutItem.type isEqualToString:kShortcut4K] || [shortcutItem.type isEqualToString:kShortcut720]) {
        NSString *ch = [shortcutItem.type isEqualToString:kShortcut4K] ? kChannel4K : kChannel720;
        [self setLastChannel:ch];
        NSString *addr = [self savedURLForChannel:ch];
        if (addr.length) {
            RTSPLog(@"[热启动] 快捷启动 %@ 通道: %@", ch, RTSPMaskedURL(addr));
            [self startPipelineWithURL:addr];
        } else {
            [self showAddressEditorForChannel:ch draft:nil
                                      message:[NSString stringWithFormat:@"首次使用 %@，请输入 RTSP 地址", [ch uppercaseString]]];
        }
        completionHandler(YES);
        return;
    }
    completionHandler(NO);
}

#pragma mark - 2.0.11 取景/旋转调试模式

- (BOOL)debugModeOn {
    return [[NSUserDefaults standardUserDefaults] boolForKey:kDebugModeKey];
}

/// 动态刷新长按图标快捷项：调试模式开启时最后一项变为【关闭调试】，
/// 因此第二次长按点同一位置即可关闭调试模式（遵守 iOS 前台不能弹快捷菜单的限制）。
- (void)refreshShortcutItems {
    BOOL on = [self debugModeOn];
    UIApplicationShortcutItem *i4k = [[UIApplicationShortcutItem alloc] initWithType:kShortcut4K
        localizedTitle:@"4K" localizedSubtitle:@"主码流"
        icon:[UIApplicationShortcutIcon iconWithType:UIApplicationShortcutIconTypeCaptureVideo] userInfo:nil];
    UIApplicationShortcutItem *i720 = [[UIApplicationShortcutItem alloc] initWithType:kShortcut720
        localizedTitle:@"720p" localizedSubtitle:@"子码流"
        icon:[UIApplicationShortcutIcon iconWithType:UIApplicationShortcutIconTypeCaptureVideo] userInfo:nil];
    UIApplicationShortcutItem *iSet = [[UIApplicationShortcutItem alloc] initWithType:kShortcutSetURL
        localizedTitle:@"设置地址" localizedSubtitle:nil
        icon:[UIApplicationShortcutIcon iconWithType:UIApplicationShortcutIconTypeCompose] userInfo:nil];
    UIApplicationShortcutItem *iDbg = [[UIApplicationShortcutItem alloc] initWithType:kShortcutDebug
        localizedTitle:on ? @"关闭调试" : @"调试"
        localizedSubtitle:on ? @"退出取景调试" : @"自定义取景框与旋转"
        icon:[UIApplicationShortcutIcon iconWithType:UIApplicationShortcutIconTypeCapturePhoto] userInfo:nil];
    [UIApplication sharedApplication].shortcutItems = @[i4k, i720, iSet, iDbg];
}

- (void)toggleDebugMode {
    BOOL on = ![self debugModeOn];
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setBool:on forKey:kDebugModeKey];
    [ud synchronize];
    [self refreshShortcutItems];
    [self setDebugOverlayVisible:on];
    RTSPLog(@"[调试] 长按快捷项切换 → %@", on ? @"开启" : @"关闭");
}

- (void)setDebugOverlayVisible:(BOOL)visible {
    UIView *host = self.window.rootViewController.view;
    if (visible) {
        if (self.debugOverlay) return;
        PiPRenderer *renderer = [self.coordinator currentRenderer];
        if (!renderer) return;
        RoiConfig *cfg = [RoiConfig loadFromDefaults];
        [renderer setRoiConfig:cfg];
        DebugOverlayView *ov = [[DebugOverlayView alloc] initWithFrame:host.bounds
                                                                config:cfg
                                                               renderer:renderer];
        __weak typeof(self) ws = self;
        ov.onFinish = ^{ [ws setDebugOverlayVisible:NO]; };
        [host addSubview:ov];
        self.debugOverlay = ov;
        [renderer setZoomGesturesEnabled:NO];
    } else {
        [self.debugOverlay removeFromSuperview];
        self.debugOverlay = nil;
        [[self.coordinator currentRenderer] setZoomGesturesEnabled:YES];
        if ([self debugModeOn]) {
            NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
            [ud setBool:NO forKey:kDebugModeKey];
            [ud synchronize];
            [self refreshShortcutItems];
        }
    }
}

/// 无界面版的短提示：屏幕中央一行字，2 秒后自己消失（不用 UILabel，避免后台布局崩溃）
- (void)flashTip:(NSString *)text {
    UIView *host = self.window.rootViewController.view;
    CGFloat w = host.bounds.size.width - 64;
    CATextLayer *layer = [CATextLayer layer];
    layer.contentsScale = [UIScreen mainScreen].scale;
    layer.fontSize = 15;
    layer.alignmentMode = kCAAlignmentCenter;
    layer.foregroundColor = [UIColor colorWithWhite:0.95 alpha:1.0].CGColor;
    layer.string = text;
    layer.frame = CGRectMake(32, CGRectGetMidY(host.bounds) - 12, w, 24);
    [host.layer addSublayer:layer];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [layer removeFromSuperlayer];
    });
}

/// 正式版无界面，只在致命错误时闪现一条提示，1.6 秒后退出（避免用户以为闪退）
/// 用 CATextLayer 而不是 UILabel：视频送帧会让系统在后台队列提交 CA 事务并触发图层树 layout，
/// 树里一旦有 Auto Layout 的 UILabel，就会在后台线程求解约束导致闪退。
- (void)showTipAndExit:(NSString *)text {
    UIView *host = self.window.rootViewController.view;
    CGFloat w = host.bounds.size.width - 48;
    CATextLayer *layer = [CATextLayer layer];
    layer.contentsScale = [UIScreen mainScreen].scale;
    layer.fontSize = 15;
    layer.alignmentMode = kCAAlignmentCenter;
    layer.foregroundColor = [UIColor colorWithWhite:0.92 alpha:1.0].CGColor;
    layer.string = text;
    layer.frame = CGRectMake(24, (host.bounds.size.height - 22) / 2, w, 22);
    [host.layer addSublayer:layer];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        exit(0);
    });
}

- (void)startPipelineWithURL:(NSString *)url {
    // R2 重构：整条管线的装配/断流重连/恢复全部委托给 StreamCoordinator。
    // AppDelegate 只提供承载 view、启动时刻、静默标志，以及"关窗后怎么做"的策略。
    if (!self.coordinator) {
        self.coordinator = [[StreamCoordinator alloc] init];
        // 1.9.0 重构：AppDelegate 只提供"怎么退出"的动作，不再判断"该不该退出"。
        // 该不该退出由 PiPSession 裁决：用户手动关窗才回调这里；来电导致的停窗绝不回调。
        self.coordinator.onPiPStoppedByUser = ^{
            RTSPLog(@"[L] 状态机判定用户关窗 → 0.6s 后 exit(0)，下次点图标为全新进程冷启动");
            RTSPLogFlush();
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                exit(0);
            });
        };
    }
    [self.coordinator startWithURL:url
                          hostView:self.window.rootViewController.view
                        launchTime:self.launchTime
                       silentMode:self.silentLaunch];
}

- (void)applicationDidEnterBackground:(UIApplication *)application {
    [self.coordinator applicationDidEnterBackground];
}

- (void)applicationWillEnterForeground:(UIApplication *)application {
    // PiP 恢复统一放到 didBecomeActive（协调器内），避免与 didStop 双重触发
}

- (void)applicationDidBecomeActive:(UIApplication *)application {
    [self.coordinator applicationDidBecomeActive];
    // 2.0.11：热启动/回前台时按调试模式开关同步覆盖层
    if ([self debugModeOn]) {
        [self setDebugOverlayVisible:YES];
    } else if (self.debugOverlay) {
        [self setDebugOverlayVisible:NO];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end
