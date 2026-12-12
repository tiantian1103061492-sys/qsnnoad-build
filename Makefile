TARGET := iphone:clang:16.5:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = com.soda.music

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QSNNoAd
QSNNoAd_FILES = Tweak.xm AntiDetect.xm
QSNNoAd_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable -Wno-deprecated-declarations
QSNNoAd_FRAMEWORKS = UIKit Foundation CoreFoundation
# QSNNoAd_LIBRARIES = substrate  # v1.6 空壳版不依赖 substrate

# Linux 交叉编译：用 lld 名称形式，clang 才会按 darwin 目标补 -arch/-platform_version
QSNNoAd_LDFLAGS = -fuse-ld=lld -mlinker-version=951

include $(THEOS_MAKE_PATH)/tweak.mk
