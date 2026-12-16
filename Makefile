TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = ZakaLuaLoader

ZakaLuaLoader_FILES = src/main.mm \
                      src/ZLLua.mm \
                      src/ZLSym.mm \
                      src/ZLLog.mm \
                      src/zl_mod_lua_data.mm

ZakaLuaLoader_CFLAGS = -fobjc-arc -std=c++17 -O2 -Wno-unused-function
ZakaLuaLoader_LIBRARIES = substrate z
ZakaLuaLoader_FRAMEWORKS = Foundation

include $(THEOS_MAKE_PATH)/tweak.mk
