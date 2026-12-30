# IPCamsPiP —— RTSP 摄像头悬浮窗 App

**形态**：独立 iOS App（IPA），TrollStore（巨魔）安装，非越狱也能用，无 substrate 依赖。

## 功能（2.0.11）

启动后自动读剪贴板 `rtsp://` 地址 → 拉 4K main / sub 720p H.265 流 → VideoToolbox 硬解 → 系统原生画中画悬浮窗。剪贴板有 `rtsp://` 开头则用新地址并覆盖保存；没有则用上次保存的地址；从未保存过则提示「请先复制 rtsp 地址」后退出。也支持 URL Scheme `rtsppip://` 与静默启动（`silent=1`）。

**2.0.x 全屏与双画面模式**

- **90° 旋转全屏**：正常打开 App 后视频旋转 90° 全屏铺满竖屏，等比显示（不裁剪、不拉伸、留黑边）；取消打开自动悬浮窗，上滑回桌面起横屏 PiP。
- **双画面（2.0.9 起）**：App 全屏直通原始源视频（4K/720p 纯全景，无放大框、无时间条）；画中画显示斜框区域转正放大 + 时间条的独立画面。两路各自送帧、PiP 与 App 画面不同；PiP 按源档固定分辨率输出（4K→1920×1080 约 2.0×，720p→1280×720 约 4.0×，均 16:9 等比）。
- **缩放与拖动**：App 内双指张开放大 / 聚合缩小（1~5 倍，松手保留）、单指或双指拖动；双击逐档循环缩放（1→2→3→4→5→1，捏合无级中间值进到下一整数档、≥5x 回 1x），以双击位置为锚点、全程贴边 clamp 不露黑边，回 1x 归零居中；缩放/拖动仅作用于 App 全屏层，PiP 不受影响。
- **自定义取景框与旋转角（2.0.11）**：全屏可像截图软件一样拖框中心 / 拉四角改大小 / 旋转手柄改斜框角度，并可用 0~360° 滑块调全屏旋转角；默认即原定稿几何与 90° 旋转，配置持久化并可一键恢复默认。贴边 clamp 与几何同步泛化到任意旋转角，PiP 放大矩阵实时联动。
- **调试开关（2.0.11）**：长按图标新增【调试】开关（再次长按显示【关闭调试】）；正式版默认关闭诊断日志。
- **稳定性**：PiPSession 状态机（来电不掉窗、划掉 × 退出）、有界帧队列 + 断流重连、4K/720p 双通道、放大窗合成、硬解接管；软解→硬解尺寸切换一次性 flush 防渲染异常；回前台自动关闭 PiP 仅保留全屏单画面，避免双重画面。

## 技术来源

播放器与 PiP 送帧架构反编译自 IPCams 2026.10（详见《IPCams播放器与PiP复刻蓝图.md》）：
- PiP 内容源 = `AVSampleBufferDisplayLayer`（不是 AVPlayer），任意解码帧可喂入
- 送帧：`isReadyForMoreMediaData` → `status==failed` 则 flush → `enqueueSampleBuffer`

## 模块

| 文件 | 作用 |
|---|---|
| `main.m`、`AppDelegate.m` | App 入口、生命周期、剪贴板读地址与本地保存/回退、URL Scheme |
| `RTSPPuller.m` | 裁剪 avformat 纯解封装，hvcC 解析 VPS/SPS/PPS，长度前缀→Annex-B |
| `H265Decoder.m` | VTDecompressionSession 硬解 H.265 → CVPixelBuffer |
| `FrameComposer.m`、`RoiConfig.m` | 斜框区域合成、取景框几何与旋转角持久化 |
| `PiPRenderer.m` | AVSampleBufferDisplayLayer 送帧 + 系统 PiP 生命周期 |
| `PiPSession.m`、`StreamCoordinator.m`、`PipelineState.m` | PiP 状态机、双画面流协调与管线状态 |
| `BoundedFrameQueue.m`、`AudioPlayer.m`、`RTSPLog.m`、`DebugOverlayView.m` | 有界帧队列、音频保活、诊断日志与调试浮层 |
| `vendor/` | 裁剪 FFmpeg 静态库（avformat/avcodec/avutil/swscale，只解封装无软解，--disable-asm） |

## 编译

```bash
export THEOS=/opt/linux-ios-arm64e-toolchain/theos
export PATH=/opt/linux-ios-arm64e-toolchain/toolchain/linux/iphone/bin:$PATH
make           # ARCHS = arm64e，TARGET_OS_DEPLOYMENT_VERSION = 15.0
make package   # 生成 .ipa 到 packages/
```

`Makefile` 中 `PACKAGE_FORMAT = ipa`、`ARCHS = arm64e`、`THEOS_PACKAGE_SCHEME = roothide`（不注入 `-lroot_oldabi`），链接 `-Wl,-fixup_chains`，`after-stage` 用 `sign.sh` 做 ldid 伪签名。

编译产物包名 `com.rtsp.pippip`，当前版本 `2.0.11`，Release 附件为 `IPCamsPiP_2.0.11.ipa`。

## 验收标准

1. 架构含 arm64e（PAC00）
2. `LC_DYLD_CHAINED_FIXUPS` 存在
3. ldid 伪签名完成（巨魔要求）
4. IPA 可拖进 TrollStore 安装

## 注意

- 摄像头 sub 流是 H.265/HEVC（8-bit Main 为主），main 流为 4K；双画面模式下 App 直通 main/sub 源流、PiP 输出斜框转正放大画面。
- 从 iOS 16 起 App 读剪贴板会弹系统提示「已从剪贴板粘贴」，无法绕过，但不阻塞播放。
- PiP 退后台保活依赖 `UIBackgroundModes=audio`。

---

## 仓库发布信息

- 版本：`2.0.11`
- Release 附件：`IPCamsPiP_2.0.11.ipa`
