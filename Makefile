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

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += Prefs
include $(THEOS_MAKE_PATH)/aggregate.mk
