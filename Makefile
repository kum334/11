ARCHS = arm64
TARGET = iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = OctopusIM

include $(THEOS)/makefiles/common.mk

LIBRARY_NAME = Bot2
Bot2_FILES = Bot2.m
Bot2_CFLAGS = -fobjc-arc -fblocks -Wno-everything
Bot2_FRAMEWORKS = Foundation UIKit
Bot2_LIBRARIES = sqlite3

include $(THEOS)/makefiles/library.mk
