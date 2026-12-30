#import <Foundation/Foundation.h>

@interface ClipboardRTSP : NSObject
/// 解析最终要播放的 RTSP 地址：剪贴板优先（rtsp:// 前缀→覆盖保存），否则读已存，从未存过返回 nil
+ (nullable NSString *)resolveRTSPURL;
/// 读取已保存的地址（内部用）
+ (nullable NSString *)savedURL;
/// 保存地址（内部用）
+ (void)saveURL:(NSString * _Nonnull)url;
@end
