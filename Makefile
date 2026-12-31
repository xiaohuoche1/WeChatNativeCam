TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e

# GitHub Actions builds both schemes explicitly:
#   make clean package THEOS_PACKAGE_SCHEME=rootless THEOS_PACKAGE_DEBUG=0 FINALPACKAGE=1
#   make clean package THEOS_PACKAGE_SCHEME=roothide THEOS_PACKAGE_DEBUG=0 FINALPACKAGE=1
# roothide requires roothide/theos; that fork can also build rootless.
THEOS_PACKAGE_SCHEME ?= rootless
INSTALL_TARGET_PROCESSES = WeChat

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = WeChatNativeCam

WeChatNativeCam_FILES = Tweak.xm
WeChatNativeCam_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unguarded-availability -Wno-unguarded-availability-new
WeChatNativeCam_FRAMEWORKS = UIKit Foundation AVFoundation CoreMedia AudioToolbox Photos ImageIO CoreGraphics
# AVAudioSession 头与常量都在 AVFoundation 里，iOS 上搜得到。
# 注意：不要用 PRIVATE_FRAMEWORKS = AVFAudio ——iOS 15/16 没有独立的
# AVFAudio.framework，加了会在 dyld 阶段直接崩。

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
WeChatNativeCam_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks \
                           -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += WeChatNativeCamPrefs
include $(THEOS_MAKE_PATH)/aggregate.mk

before-package::
	find "$(THEOS_STAGING_DIR)" -type d -exec chmod 755 {} +
	find "$(THEOS_STAGING_DIR)" -type f -exec chmod 644 {} +
	find "$(THEOS_STAGING_DIR)" -type f -name "WeChatNativeCam.dylib" -exec chmod 755 {} +
	find "$(THEOS_STAGING_DIR)" -type f -name "WeChatNativeCamPrefs" -exec chmod 755 {} +
