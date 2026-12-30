#pragma once
#import <Foundation/Foundation.h>

// ===== 日志开关 =====
// 0 = 完全静默：RTSPLog 被替换为空宏，编译期消除，不产生任何字符串拼接与 I/O 开销
// 1 = 全量诊断：NSLog + 追加写 Documents/ipcams-log.txt（可长按图标「导出日志」取出）
// 正式版发版前改回 0 重新编译即可。
#ifndef RTSPLogEnabled
#define RTSPLogEnabled 0   // 正式版：全量日志编译期消除（R2 重构 1.8.0 起恢复静默）
#endif

#if RTSPLogEnabled
void RTSPLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
/// 把内存缓冲强制刷到磁盘（导出 / 进后台 / 退出前调用）
void RTSPLogFlush(void);
#else
// 消费参数但不求值副作用：if(0) 分支让编译器认为日志参数"已被使用"，
// 避免为日志而生的临时变量触发 -Wunused-variable/-Werror；运行时零开销。
#define RTSPLog(...) do { if (0) { (void)(__VA_ARGS__); } } while (0)
#define RTSPLogFlush() do {} while (0)
#endif

/// 日志文件路径（始终可用，即使日志关闭也可用于展示）
NSString *RTSPLogFilePath(void);
/// 清空日志文件（开始新一轮测试时用）
void RTSPLogClear(void);

/// RTSP URL 密码脱敏：rtsp://user:***@host:port/path
NSString *RTSPMaskedURL(NSString *url);
