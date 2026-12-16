# ============================================================================
#  Makefile — ZakaLuaLoader.dylib  (iOS · بدون جلبريك · بدون Theos · بدون substrate)
#
#  يبني dylib واحد لـ arm64 + arm64e، وبعدها يحقنه داخل IPA (اختياري).
#  ما فيه أي اعتماد على Cydia / mobilesubstrate / Dobby — الخطاف مكتوب
#  بالكامل داخل المشروع (src/ZLHook.mm + src/ZLHook_arm64.S).
#
#  المتطلبات: macOS + Xcode (أو Command Line Tools) — عشان iOS SDK.
#  على GitHub Actions: runs-on: macos-13 (فيه Xcode و iOS SDK جاهزين).
#
#  الاستخدام:
#     make                       # يطلع dist/ZakaLuaLoader.dylib
#     make verify                # يتحقق من المعماريات وما فيه substrate
#     make ipa IPA=game.ipa      # يحقن الـ dylib داخل IPA -> dist/game-injected.ipa
#     make selftest              # اختبار أداة الحقن
#     make clean
# ============================================================================

APP        := ZakaLuaLoader
MIN_IOS    ?= 12.0
ARCHS      ?= arm64 arm64e
BUILD      := build
DIST       := dist

XCRUN      ?= xcrun
SDK        := $(shell $(XCRUN) --sdk iphoneos --show-sdk-path 2>/dev/null)

CXX        := $(XCRUN) --sdk iphoneos clang++
CC         := $(XCRUN) --sdk iphoneos clang

SRC_MM     := src/main.mm src/ZLLua.mm src/ZLLog.mm src/ZLHook.mm src/ZLSym.mm \
              src/zl_mod_lua_data.mm
SRC_S      := src/ZLHook_arm64.S
MOD_SRC    := lua/mod.lua
EMBED_OUT  := src/zl_mod_lua_data.mm

CFLAGS     := -isysroot $(SDK) -miphoneos-version-min=$(MIN_IOS) -O2 -fPIC -fobjc-arc \
              -DNDEBUG -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
              -Wno-nullability-completeness
LDFLAGS    := -dynamiclib -framework Foundation -lz -Wl,-dead_strip \
              -install_name @executable_path/Frameworks/$(APP).dylib

TARGET     := $(DIST)/$(APP).dylib
SLICES     := $(foreach a,$(ARCHS),$(BUILD)/$(APP)-$(a).dylib)

.PHONY: all dylib verify ipa selftest embed clean help

all: dylib

dylib: $(TARGET)

help:
	@echo "make            -> $(TARGET)"
	@echo "make verify     -> فحص المعماريات + التأكد إن ما فيه substrate"
	@echo "make ipa IPA=x  -> IPA محقون (بدون جلبريك)"
	@echo "make clean"

# --- فحص البيئة -------------------------------------------------------------
ifeq ($(strip $(SDK)),)
$(error ما لقيت iOS SDK. شغّل هذا على macOS فيه Xcode، أو من GitHub Actions (macos-13))
endif

# --- دمج mod.lua داخل الـ dylib --------------------------------------------
$(EMBED_OUT): $(MOD_SRC) tools/embed.py
	@echo "==> دمج $(MOD_SRC) (gzip) داخل الـ dylib"
	@python3 tools/embed.py $(MOD_SRC) src

embed: $(EMBED_OUT)

# --- بناء كل معمارية --------------------------------------------------------
$(BUILD)/$(APP)-%.dylib: $(SRC_MM) $(SRC_S) $(EMBED_OUT)
	@mkdir -p $(BUILD)
	@echo "==> بناء $*"
	@$(CXX) $(CFLAGS) -arch $* $(SRC_MM) $(SRC_S) $(LDFLAGS) -o $@

# --- تجميع الشرائح في dylib واحد -------------------------------------------
$(TARGET): $(SLICES)
	@mkdir -p $(DIST)
	@if [ "$(words $(SLICES))" -gt 1 ]; then \
		lipo -create $(SLICES) -output $@ ; \
	else \
		cp $(SLICES) $@ ; \
	fi
	@# توقيع ad-hoc حتى يقبله نظام التركيب (ESign/Sideloadly يعيدون التوقيع)
	@codesign --force --sign - --timestamp=none $@ 2>/dev/null || true
	@echo "==> $(TARGET)"
	@lipo -info $@
	@ls -lh $@ | awk '{print "    الحجم: " $$5}'

# --- فحص الناتج -------------------------------------------------------------
verify: $(TARGET)
	@echo "==> المعماريات"; lipo -info $(TARGET)
	@echo "==> المكتبات المرتبطة"; otool -L $(TARGET)
	@if otool -L $(TARGET) | grep -qi 'substrate\|dobby\|ellekit'; then \
		echo "FAIL: فيه اعتماد على مكتبة جلبريك"; exit 1; \
	fi
	@echo "==> السيمبولات المصدّرة"; nm -gU $(TARGET) | head -20 || true
	@echo "==> المود مدمج: $$(nm -a $(TARGET) 2>/dev/null | grep -c zl_mod_lua_gz) مرجع"
	@echo "OK: dylib نظيف — ما فيه substrate ولا deb"

# --- حقن داخل IPA -----------------------------------------------------------
ipa: $(TARGET)
	@if [ -z "$(IPA)" ]; then echo "استعمل: make ipa IPA=path/to/game.ipa"; exit 1; fi
	@mkdir -p $(DIST)
	python3 tools/inject.py --ipa "$(IPA)" --dylib $(TARGET) \
		--out "$(DIST)/$(basename $(notdir $(IPA)))-injected.ipa"

selftest:
	python3 tools/inject.py --selftest

clean:
	rm -rf $(BUILD) $(DIST) $(EMBED_OUT)
