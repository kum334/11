ARCHS = arm64
TARGET = iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = OctopusIM

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = LogHUD
LogHUD_FILES = LogHUD.m
LogHUD_CFLAGS = -fobjc-arc -Wno-everything
LogHUD_FRAMEWORKS = UIKit Foundation

include $(THEOS)/makefiles/library.mk
