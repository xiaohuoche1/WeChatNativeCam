TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME ?= rootless

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = WeChatNativeCamPrefs

WeChatNativeCamPrefs_FILES = WeChatNativeCamPrefsController.m
WeChatNativeCamPrefs_INSTALL_PATH = /Library/PreferenceBundles
WeChatNativeCamPrefs_FRAMEWORKS = UIKit Foundation
WeChatNativeCamPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
WeChatNativeCamPrefs_LDFLAGS += -Wl,-undefined,dynamic_lookup

ifeq ($(THEOS_PACKAGE_SCHEME),roothide)
WeChatNativeCamPrefs_LDFLAGS += -Wl,-rpath,@loader_path/.jbroot/Library/Frameworks \
                                -Wl,-rpath,@loader_path/.jbroot/usr/lib
endif

include $(THEOS_MAKE_PATH)/bundle.mk
