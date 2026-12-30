#import "ClipboardRTSP.h"
#import <UIKit/UIPasteboard.h>

static NSString * const kSavedRTSPKey = @"com.rtsp.pippip.saved_url";

@implementation ClipboardRTSP

+ (nullable NSString *)resolveRTSPURL {
    // 1) 剪贴板优先：rtsp:// 开头（大小写不敏感）→ 用新地址并覆盖保存
    NSString *clip = [UIPasteboard generalPasteboard].string;
    if (clip) {
        NSString *trimmed = [clip stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([trimmed.lowercaseString hasPrefix:@"rtsp://"]) {
            [self saveURL:trimmed];
            return trimmed;
        }
    }
    // 2) 剪贴板无 rtsp → 读已保存地址
    NSString *saved = [self savedURL];
    if (saved) return saved;
    // 3) 从未保存过 → nil（调用方提示并退出）
    return nil;
}

+ (nullable NSString *)savedURL {
    return [[NSUserDefaults standardUserDefaults] stringForKey:kSavedRTSPKey];
}

+ (void)saveURL:(NSString *)url {
    [[NSUserDefaults standardUserDefaults] setObject:url forKey:kSavedRTSPKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
}

@end
