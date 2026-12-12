TARGET := iphone:clang:16.5:14.0
ARCHS = arm64
INSTALL_TARGET_PROCESSES = com.soda.music

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QSNNoAd
QSNNoAd_FILES = Tweak.xm AntiDetect.xm
QSNNoAd_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-variable
QSNNoAd_FRAMEWORKS = UIKit Foundation CoreFoundation
QSNNoAd_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
