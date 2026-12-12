TARGET := iphone:clang:16.5:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = com.soda.music

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QSNNoAd
QSNNoAd_FILES = Tweak.xm AntiDetect.xm
QSNNoAd_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable
QSNNoAd_FRAMEWORKS = UIKit Foundation CoreFoundation
QSNNoAd_LIBRARIES = substrate

# Linux 交叉编译：显式指定 ld64.lld，否则 clang 会落到 GNU ld
QSNNoAd_LDFLAGS = -fuse-ld=$(shell command -v ld64.lld) -Wl,-undefined,dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk
