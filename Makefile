# IPCamsPiP —— RTSP 悬浮窗 App（巨魔/越狱通用，无 substrate 依赖）
# 目标：剪贴板读 rtsp:// → 拉 sub H.265 → VideoToolbox 硬解 → 系统 PiP
# 打包格式：IPA（必须在 include common.mk 之前设，Theos 据此加载 ipa.mk）
PACKAGE_FORMAT = ipa
include $(THEOS)/makefiles/common.mk

# 目标：iOS 15.0+ / arm64e（arm64e 最低部署目标 14.0）
TARGET_OS_DEPLOYMENT_VERSION = 15.0
export TARGET_OS_DEPLOYMENT_VERSION
# 独立 App 不需要 roothide root 库；设 roothide scheme 让 Theos 不注入 -lroot_oldabi
THEOS_PACKAGE_SCHEME = roothide
export THEOS_PACKAGE_SCHEME
# 设备 iPhone 14 Pro Max 是 arm64e；裁剪 FFmpeg 库也是 arm64e，只编 arm64e 避免 arm64 切片链接失败
ARCHS = arm64e
export ARCHS

APPLICATION_NAME = IPCamsPiP

IPCamsPiP_FILES = main.m AppDelegate.m RTSPPuller.m H265Decoder.m PiPRenderer.m FrameComposer.m RoiConfig.m DebugOverlayView.m RTSPLog.m AudioPlayer.m PipelineState.m BoundedFrameQueue.m StreamCoordinator.m PiPSession.m
# Info.plist 放在 Resources/，由 bundle.mk 复制进 .app 根
IPCamsPiP_RESOURCE_DIRS = Resources
IPCamsPiP_FRAMEWORKS = UIKit Foundation AVFoundation AVKit CoreMedia CoreFoundation VideoToolbox QuartzCore AudioToolbox Accelerate
# 注意：avformat 解封装内部引用 avcodec 的工具符号（avpriv_*/ff_*），虽不软解也须链接
# 链接顺序：avformat → avcodec → avutil → swscale（静态库依赖从右到左解析）
IPCamsPiP_LIBRARIES = avformat avcodec avutil swscale
IPCamsPiP_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-value -Wno-deprecated-declarations -Wno-nullability-completeness -Wno-incomplete-umbrella -I$(THEOS_PROJECT_DIR)/vendor/include
IPCamsPiP_LDFLAGS = -Wl,-fixup_chains -L$(THEOS_PROJECT_DIR)/vendor/lib

# 内嵌裁剪 FFmpeg 静态库（只解封装，无 libavcodec 软解）
IPCamsPiP_LIBDIRS = $(THEOS_PROJECT_DIR)/vendor/lib
IPCamsPiP_PRIVATE_FRAMEWORKS =

include $(THEOS_MAKE_PATH)/application.mk

# ldid 伪签名（巨魔需要）
after-stage::
	@echo "==> ldid 伪签名 App 二进制"
	@$(THEOS_PROJECT_DIR)/sign.sh "$(THEOS_STAGING_DIR)/Applications/IPCamsPiP.app/IPCamsPiP"
