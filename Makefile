ARCHS = arm64 arm64e
TARGET = iphone:clang:latest:15.0
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = JiBoKeyboard JiBoKeyboardHelper

JiBoKeyboard_FILES = Keyboard/Tweak.x Keyboard/Panels.m Keyboard/Skin.m Keyboard/JBDoodleView.m Shared/JBShared.m Shared/JBPet.m
JiBoKeyboard_CFLAGS = -fobjc-arc -Wno-deprecated-declarations
JiBoKeyboard_FRAMEWORKS = UIKit Vision QuartzCore

JiBoKeyboardHelper_FILES = Helper/Helper.x Shared/JBShared.m
JiBoKeyboardHelper_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-arc-performSelector-leaks
JiBoKeyboardHelper_FRAMEWORKS = UIKit

# ★ 0.3.22：dylib 直接装进 ElleKit 扫描的目录 /usr/lib/TweakInject。
#   之前装在 /Library/MobileSubstrate/DynamicLibraries，而该目录在 roothide 上
#   本身就是 /usr/lib/TweakInject 的软链 —— postinst 再 cp/rm/ln 就把唯一的
#   真文件删成了 47 字节死链，dyld 不加载、任何 App 都没有工具栏。
JiBoKeyboard_INSTALL_PATH = /usr/lib/TweakInject
JiBoKeyboardHelper_INSTALL_PATH = /usr/lib/TweakInject

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += Prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
