TARGET := iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = com.soda.music

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = QSNNoAd
QSNNoAd_FILES = Tweak.xm AntiDetect.xm
QSNNoAd_CFLAGS = -fobjc-arc -Wno-unused-parameter -Wno-unused-declaration
QSNNoAd_FRAMEWORKS = UIKit Foundation CoreFoundation
QSNNoAd_LIBRARIES = substrate

include $(THEOS_MAKE_PATH)/tweak.mk
