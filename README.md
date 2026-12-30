# IPCamsPiP —— RTSP 摄像头悬浮窗 App

**形态**：独立 iOS App（IPA），巨魔(TrollStore)安装，非越狱也能用。

## 功能

点图标启动 → 自动读剪贴板 `rtsp://` 地址 → 拉 sub 720p H.265 流 → VideoToolbox 硬解 → 系统原生画中画悬浮窗。

- 剪贴板有 `rtsp://` 开头 → 用新地址并覆盖保存
- 剪贴板没有 → 用上次保存的地址
- 从没保存过 → 提示"请先复制 rtsp 地址"后退出

## 技术来源

播放器与 PiP 送帧架构反编译自 IPCams 2026.10（详见《IPCams播放器与PiP复刻蓝图.md》）：
- PiP 内容源 = `AVSampleBufferDisplayLayer`（不是 AVPlayer），任意解码帧可喂入
- 送帧：`isReadyForMoreMediaData` → `status==failed` 则 flush → `enqueueSampleBuffer`

## 模块

| 文件 | 作用 |
|---|---|
| `ClipboardRTSP.m` | 剪贴板读地址 + 本地保存/回退 |
| `RTSPPuller.m` | 裁剪 avformat 纯解封装，hvcC 解析 VPS/SPS/PPS，长度前缀→Annex-B |
| `H265Decoder.m` | VTDecompressionSession 硬解 H.265 → CVPixelBuffer |
| `PiPRenderer.m` | AVSampleBufferDisplayLayer 送帧 + 系统 PiP 生命周期 |
| `vendor/` | 裁剪 FFmpeg 静态库（avformat/avcodec/avutil/swscale，--disable-asm） |

## 编译

```bash
export THEOS=/opt/linux-ios-arm64e-toolchain/theos
export PATH=/opt/linux-ios-arm64e-toolchain/toolchain/linux/iphone/bin:$PATH
cd /workspace/IPCamsPiP
make           # 编 arm64 + arm64e 双架构
make package   # 生成 .ipa 到 packages/
```

编译产物：`packages/com.rtsp.pippip_1.0.0.ipa`

## 验收标准

1. 架构含 arm64e（PAC00）
2. `LC_DYLD_CHAINED_FIXUPS` 存在
3. ldid 伪签名完成（巨魔要求）
4. IPA 可拖进 TrollStore 安装

## 注意

- 摄像头 sub 流是 H.265/HEVC（8-bit Main 为主）；4K main 流留给将来全屏看，悬浮窗只用 sub 720p
- 从 iOS 16 起 App 读剪贴板会弹系统提示「已从剪贴板粘贴」，无法绕过，但不阻塞播放
- PiP 退后台保活依赖 `UIBackgroundModes=audio`

---

## 仓库发布信息

- 版本：`2.0.11`
- Release 附件：`IPCamsPiP_正式版_2.0.11.ipa`
