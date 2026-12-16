# ============================================================================
#  Makefile — ZakaLuaLoader.dylib  (iOS · بدون جلبريك · بدون Theos · بدون substrate)
#
#  يبني dylib لـ arm64 فقط، وبعدها يحقنه داخل IPA (اختياري).
#  يدعم البناء على Linux (GitHub Actions ubuntu-latest) و macOS.
# ============================================================================

APP        := ZakaLuaLoader
MIN_IOS    ?= 12.0
ARCHS      ?= arm64
BUILD      := build
DIST       := dist

UNAME_S    := $(shell uname -s)

ifeq ($(UNAME_S),Linux)
  SDK       ?=
  CXX       := clang++
  CC        := clang
  LIPO      := llvm-lipo
  CODESIGN  := ldid -S
  OTOOL     := llvm-objdump --macho --dylibs-used
  NM        := llvm-nm
  ARCH_FLAG  = --target=$(1)-apple-ios$(MIN_IOS) -fuse-ld=lld
else
  XCRUN     ?= xcrun
  SDK       ?= $(shell $(XCRUN) --sdk iphoneos --show-sdk-path 2>/dev/null)
  CXX       := $(XCRUN) --sdk iphoneos clang++
  CC        := $(XCRUN) --sdk iphoneos clang
  LIPO      := lipo
  CODESIGN  := codesign --force --sign - --timestamp=none
  OTOOL     := otool -L
  NM        := nm
  ARCH_FLAG  = -arch $(1) -miphoneos-version-min=$(MIN_IOS)
endif

SRC_MM     := src/main.mm src/ZLLua.mm src/ZLLog.mm src/ZLHook.mm src/ZLSym.mm \
              src/zl_mod_lua_data.mm
SRC_S      := src/ZLHook_arm64.S
MOD_SRC    := lua/mod.lua
EMBED_OUT  := src/zl_mod_lua_data.mm

CFLAGS     := -isysroot $(SDK) -O2 -fPIC -fobjc-arc \
              -DNDEBUG -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
              -Wno-nullability-completeness
LDFLAGS    := -dynamiclib -framework Foundation -lobjc -lz -Wl,-dead_strip \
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
$(error ما لقيت iOS SDK. مرّر SDK=/path/to/iPhoneOS.sdk أو شغّله على macOS)
endif

# --- دمج mod.lua داخل الـ dylib --------------------------------------------
$(EMBED_OUT): $(MOD_SRC) tools/embed.py
	@echo "==> دمج $(MOD_SRC) (gzip) داخل الـ dylib"
	@python3 tools/embed.py $(MOD_SRC) src

embed: $(EMBED_OUT)

# --- بناء المعمارية ---------------------------------------------------------
$(BUILD)/$(APP)-%.dylib: $(SRC_MM) $(SRC_S) $(EMBED_OUT)
	@mkdir -p $(BUILD)
	@echo "==> بناء $*"
	@$(CXX) $(CFLAGS) $(call ARCH_FLAG,$*) $(SRC_MM) $(SRC_S) $(LDFLAGS) -o $@

# --- تجهيز الـ dylib النهائي ------------------------------------------------
$(TARGET): $(SLICES)
	@mkdir -p $(DIST)
	@if [ "$(words $(SLICES))" -gt 1 ]; then \
		$(LIPO) -create $(SLICES) -output $@ ; \
	else \
		cp $(SLICES) $@ ; \
	fi
	@$(CODESIGN) $@ 2>/dev/null || true
	@echo "==> $(TARGET)"
	@$(LIPO) -info $@
	@ls -lh $@ | awk '{print "    الحجم: " $$5}'

# --- فحص الناتج -------------------------------------------------------------
verify: $(TARGET)
	@echo "==> المعماريات"; $(LIPO) -info $(TARGET)
	@echo "==> المكتبات المرتبطة"; $(OTOOL) $(TARGET)
	@if $(OTOOL) $(TARGET) | grep -qi 'substrate\|dobby\|ellekit'; then \
		echo "FAIL: فيه اعتماد على مكتبة جلبريك"; exit 1; \
	fi
	@echo "==> السيمبولات المصدّرة"; $(NM) -gU $(TARGET) | head -20 || true
	@echo "==> المود مدمج: $$($(NM) -a $(TARGET) 2>/dev/null | grep -c zl_mod_lua_gz) مرجع"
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
