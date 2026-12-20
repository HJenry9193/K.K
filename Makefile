TARGET := iphone:clang:latest:15.0
INSTALL_TARGET_PROCESSES = KakaoTalk
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = KK

# Pure ObjC Runtime + built-in fishhook: zero CydiaSubstrate runtime dependency!
# Works out-of-the-box on both Rootless Jailbreak (ElleKit/Dopamine) and Sideload/TrollStore.
KK_USE_SUBSTRATE = 0

KK_FILES = \
	src/Tweak.m \
	src/Core/fishhook.c \
	src/Core/KKPreferences.m \
	src/Core/KKRuntimeHelper.m \
	src/Core/KKMediaCache.m \
	src/UI/KKSettingsViewController.m \
	src/UI/KKTabSelectViewController.m \
	src/Hooks/AntiDelete.m \
	src/Hooks/StealthRead.m \
	src/Hooks/AdBlock.m \
	src/Hooks/TabCleaner.m \
	src/Hooks/PartialCopy.m \
	src/Hooks/SettingsInjection.m \
	src/Hooks/BackgroundKeepAlive.m

KK_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-parameter -Wno-unused-variable -Isrc -Isrc/Core -Isrc/UI -Isrc/Hooks
KK_LDFLAGS = -Wl,-dead_strip_dylibs
KK_FRAMEWORKS = UIKit Foundation CoreGraphics QuartzCore UserNotifications AVFoundation CoreData

ifeq ($(SIDELOAD),1)
	KK_CFLAGS += -DKK_SIDELOAD=1
	KK_LDFLAGS += -Wl,-rpath,@executable_path/Frameworks -Wl,-rpath,@loader_path/Frameworks
endif

include $(THEOS_MAKE_PATH)/tweak.mk
