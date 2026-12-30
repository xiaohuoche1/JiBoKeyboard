ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = JiBoKeyboardPrefs
JiBoKeyboardPrefs_FILES = Prefs.m ../Shared/JBShared.m ../Shared/JBPet.m
JiBoKeyboardPrefs_INSTALL_PATH = /Library/PreferenceBundles
JiBoKeyboardPrefs_FRAMEWORKS = UIKit
JiBoKeyboardPrefs_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
# 私有 Preferences.framework 在 Xcode SDK 里只有 .tbd、没有头文件，直接 -framework 会链接失败；
# 头文件随包带在 Prefs/Preferences/，符号交给运行时解析。
JiBoKeyboardPrefs_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/bundle.mk
