// ZLLua.mm - قلب الـ dylib: يلتقط lua_State تبع اللعبة وينفّذ بلوك المود جواه.

#include "ZLLua.h"
#include "ZLLog.h"
#include "ZLSym.h"
#include "ZLHook.h"

#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>

#include <zlib.h>
#include <stdint.h>
#include <string.h>
#include <pthread.h>
#include <vector>

extern "C" {
extern const unsigned char zl_mod_lua_gz[];
extern const unsigned int zl_mod_lua_gz_len;
}

namespace zllua {

#pragma mark - أنواع الدوال (Lua API)

typedef lua_State *(*fn_newstate0)(void);
typedef lua_State *(*fn_newstate2)(void *allocf, void *ud);
typedef int (*fn_loadbufferx)(lua_State *, const char *, size_t, const char *, const char *);
typedef int (*fn_loadbuffer)(lua_State *, const char *, size_t, const char *);
typedef int (*fn_pcall)(lua_State *, int, int, int);
typedef int (*fn_pcallk)(lua_State *, int, int, int, intptr_t, void *);
typedef const char *(*fn_tolstring)(lua_State *, int, size_t *);
typedef int (*fn_toboolean)(lua_State *, int);
typedef void (*fn_settop)(lua_State *, int);
typedef int (*fn_gettop)(lua_State *);
typedef int (*fn_type)(lua_State *, int);

struct Api {
  fn_newstate0 L_newstate = nullptr;
  fn_newstate2 newstate = nullptr;
  fn_loadbufferx L_loadbufferx = nullptr;
  fn_loadbuffer L_loadbuffer = nullptr;
  fn_pcall pcall = nullptr;
  fn_pcallk pcallk = nullptr;
  fn_tolstring tolstring = nullptr;
  fn_toboolean toboolean = nullptr;
  fn_settop settop = nullptr;
  fn_gettop gettop = nullptr;
  fn_type type = nullptr;
};

static Api api;
static std::vector<lua_State *> gStates;
static pthread_mutex_t gStateLock = PTHREAD_MUTEX_INITIALIZER;

static bool gResolvedLogged = false;
static bool gHooksInstalled = false;
static bool gInjected = false;
static int gAttempts = 0;
static bool gInjectScheduled = false;

// سقف المحاولات والفواصل (تقدر تغيّرها من config.plist)
static int gMaxAttempts = 900;       // 900 محاولة
static double gRetryInterval = 1.0;  // كل ثانية
static double gFirstDelay = 0.5;     // تأخير أول محاولة بعد ولادة الحالة

static const char *kProbeChunk =
    "local s = rawget(_G, 'slua')\n"
    "local i = rawget(_G, 'import')\n"
    "if s ~= nil and type(i) == 'function' then return true end\n"
    "return false\n";

#pragma mark - حل سيمبولات Lua

static inline bool ZLHasCoreSymbols(void) {
  return (api.pcall || api.pcallk) && (api.L_loadbufferx || api.L_loadbuffer);
}

bool Resolve(void) {
  if (!api.L_newstate) api.L_newstate = reinterpret_cast<fn_newstate0>(ZLFindSymbol("luaL_newstate"));
  if (!api.newstate) api.newstate = reinterpret_cast<fn_newstate2>(ZLFindSymbol("lua_newstate"));
  if (!api.L_loadbufferx)
    api.L_loadbufferx = reinterpret_cast<fn_loadbufferx>(ZLFindSymbol("luaL_loadbufferx"));
  if (!api.L_loadbuffer)
    api.L_loadbuffer = reinterpret_cast<fn_loadbuffer>(ZLFindSymbol("luaL_loadbuffer"));
  if (!api.pcall) api.pcall = reinterpret_cast<fn_pcall>(ZLFindSymbol("lua_pcall"));
  if (!api.pcallk) api.pcallk = reinterpret_cast<fn_pcallk>(ZLFindSymbol("lua_pcallk"));
  if (!api.tolstring) api.tolstring = reinterpret_cast<fn_tolstring>(ZLFindSymbol("lua_tolstring"));
  if (!api.toboolean) api.toboolean = reinterpret_cast<fn_toboolean>(ZLFindSymbol("lua_toboolean"));
  if (!api.settop) api.settop = reinterpret_cast<fn_settop>(ZLFindSymbol("lua_settop"));
  if (!api.gettop) api.gettop = reinterpret_cast<fn_gettop>(ZLFindSymbol("lua_gettop"));
  if (!api.type) api.type = reinterpret_cast<fn_type>(ZLFindSymbol("lua_type"));

  bool ok = ZLHasCoreSymbols();
  if (ok && !gResolvedLogged) {
    gResolvedLogged = true;
    ZLLog(@"تم العثور على سيمبولات Lua: pcall=%p pcallk=%p loadbufferx=%p loadbuffer=%p",
          (void *)api.pcall, (void *)api.pcallk, (void *)api.L_loadbufferx,
          (void *)api.L_loadbuffer);
  }
  return ok;
}

#pragma mark - إعدادات

static void ZLLoadConfig(void) {
  NSString *path = [ZLSupportDir() stringByAppendingPathComponent:@"config.plist"];
  NSDictionary *cfg = [NSDictionary dictionaryWithContentsOfFile:path];
  if (![cfg isKindOfClass:[NSDictionary class]]) return;

  id v = cfg[@"MaxAttempts"];
  if ([v respondsToSelector:@selector(intValue)]) gMaxAttempts = [v intValue];
  v = cfg[@"RetryInterval"];
  if ([v respondsToSelector:@selector(doubleValue)]) gRetryInterval = [v doubleValue];
  v = cfg[@"FirstDelay"];
  if ([v respondsToSelector:@selector(doubleValue)]) gFirstDelay = [v doubleValue];

  ZLLog(@"config: maxAttempts=%d retry=%.2fs firstDelay=%.2fs", gMaxAttempts,
        gRetryInterval, gFirstDelay);
}

#pragma mark - سورس المود

static NSData *ZLDecompressEmbedded(void) {
  if (zl_mod_lua_gz_len == 0) return nil;

  z_stream zs;
  memset(&zs, 0, sizeof(zs));
  if (inflateInit2(&zs, 16 + MAX_WBITS) != Z_OK) return nil;

  NSMutableData *out = [NSMutableData dataWithCapacity:(NSUInteger)zl_mod_lua_gz_len * 8];
  zs.next_in = (Bytef *)zl_mod_lua_gz;
  zs.avail_in = zl_mod_lua_gz_len;

  unsigned char buf[64 * 1024];
  int rc = Z_OK;
  for (;;) {
    zs.next_out = buf;
    zs.avail_out = sizeof(buf);
    rc = inflate(&zs, Z_NO_FLUSH);
    if (rc != Z_OK && rc != Z_STREAM_END) {
      inflateEnd(&zs);
      ZLLog(@"فشل فك الضغط (zlib rc=%d)", rc);
      return nil;
    }
    NSUInteger produced = sizeof(buf) - zs.avail_out;
    if (produced) [out appendBytes:buf length:produced];
    if (rc == Z_STREAM_END) break;
    if (zs.avail_in == 0 && produced == 0) break;
  }
  inflateEnd(&zs);
  return out.length ? out : nil;
}

static NSData *ZLModSource(void) {
  // 1) نسخة على الجهاز (تعدّلها من غير ما تبني من جديد)
  NSString *override = [ZLSupportDir() stringByAppendingPathComponent:@"mod.lua"];
  NSData *data = [NSData dataWithContentsOfFile:override];
  if (data.length > 1024) {
    ZLLog(@"سورس المود: %@ (%lu bytes)", override, (unsigned long)data.length);
    return data;
  }

  // 2) النسخة المدمجة داخل الـ dylib
  data = ZLDecompressEmbedded();
  if (data.length) {
    ZLLog(@"سورس المود: مدمج داخل الـ dylib (%lu bytes)", (unsigned long)data.length);
    return data;
  }

  ZLLog(@"ما لقيت سورس المود لا على الجهاز ولا مدمج");
  return nil;
}

#pragma mark - تنفيذ chunk

static int ZLLoadChunk(lua_State *L, const char *buf, size_t len, const char *name) {
  if (api.L_loadbufferx) {
    // Lua 5.3 / 5.4
    return api.L_loadbufferx(L, buf, len, name, "bt");
  }
  if (api.L_loadbuffer) {
    // Lua 5.1 / LuaJIT
    return api.L_loadbuffer(L, buf, len, name);
  }
  return -1;
}

static int ZLCallChunk(lua_State *L, int nresults) {
  if (api.pcall) return api.pcall(L, 0, nresults, 0);
  if (api.pcallk) return api.pcallk(L, 0, nresults, 0, 0, nullptr);
  return -1;
}

static NSString *ZLTopString(lua_State *L) {
  if (!api.tolstring) return @"(unknown error)";
  const char *s = api.tolstring(L, -1, nullptr);
  return s ? [NSString stringWithUTF8String:s] : @"(non-string error)";
}

/// ينفّذ chunk ويرجع true إذا نجح. رسالة الخطأ ترجع في err.
static bool ZLRunChunk(lua_State *L, const char *buf, size_t len, const char *name,
                       bool wantResult, bool *boolResult, NSString **err) {
  if (!api.pcall && !api.pcallk) return false;

  int base = api.gettop ? api.gettop(L) : 0;

  int rc = ZLLoadChunk(L, buf, len, name);
  if (rc != 0) {
    if (err) *err = ZLTopString(L);
    if (api.settop) api.settop(L, base);
    return false;
  }

  rc = ZLCallChunk(L, wantResult ? 1 : 0);
  if (rc != 0) {
    if (err) *err = ZLTopString(L);
    if (api.settop) api.settop(L, base);
    return false;
  }

  if (wantResult && boolResult) {
    bool v = false;
    if (api.toboolean) {
      v = (api.toboolean(L, -1) != 0);
    } else if (api.type && api.type(L, -1) == 1 /* LUA_TBOOLEAN */) {
      const char *s = api.tolstring ? api.tolstring(L, -1, nullptr) : nullptr;
      v = (s && strcmp(s, "true") == 0);
    }
    *boolResult = v;
  }

  if (api.settop) api.settop(L, base);
  return true;
}

#pragma mark - الحقن

static bool ZLProbeState(lua_State *L) {
  NSString *err = nil;
  bool ready = false;
  bool ok = ZLRunChunk(L, kProbeChunk, strlen(kProbeChunk), "@zl_probe.lua", true, &ready, &err);
  if (!ok) {
    ZLLog(@"probe فشل: %@", err ?: @"?");
    return false;
  }
  return ready;
}

// ينفّذ المود. force=true معناها نتجاوز حماية التنفيذ المزدوج داخل المود.
static bool ZLRunMod(lua_State *L, bool force) {
  @autoreleasepool {
    if (force) {
      const char *forceChunk = "_G.__ZAKA_LUA_FORCE = true\nreturn true\n";
      bool r = false;
      ZLRunChunk(L, forceChunk, strlen(forceChunk), "@zl_force.lua", true, &r, nullptr);
    }

    NSData *src = ZLModSource();
    if (!src) return false;

    NSString *err = nil;
    bool ok = ZLRunChunk(L, (const char *)src.bytes, (size_t)src.length, "@mod.lua", false,
                         nullptr, &err);
    if (ok) {
      ZLLog(@"تم تنفيذ المود بنجاح (%lu bytes)", (unsigned long)src.length);
      return true;
    }
    ZLLog(@"خطأ أثناء تنفيذ المود: %@", err ?: @"?");
    return false;
  }
}

bool InjectNow(void) {
  if (gInjected) return true;
  if (!ZLHasCoreSymbols()) {
    ZLLog(@"سيمبولات Lua مو جاهزة بعد");
    return false;
  }

  std::vector<lua_State *> snapshot;
  pthread_mutex_lock(&gStateLock);
  snapshot = gStates;
  pthread_mutex_unlock(&gStateLock);

  if (snapshot.empty()) {
    ZLLog(@"ما التقطت أي lua_State بعد");
    return false;
  }

  for (lua_State *L : snapshot) {
    if (!ZLProbeState(L)) continue;
    ZLLog(@"الحالة جاهزة (%p) — أبدأ الحقن", L);
    if (ZLRunMod(L, false)) {
      gInjected = true;
      return true;
    }
    ZLLog(@"الحقن فشل على الحالة %p، بجرب حالة ثانية لو موجودة", L);
  }
  return false;
}

static void ZLScheduleInject(void);

static void ZLInjectTick(void) {
  @autoreleasepool {
    if (gInjected) return;
    if (!ZLHasCoreSymbols()) Resolve();

    if (InjectNow()) return;

    if (++gAttempts >= gMaxAttempts) {
      ZLLog(@"توقفت بعد %d محاولة — اللعبة ما وصلت لمرحلة جاهزة", gAttempts);
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gRetryInterval * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                     ZLInjectTick();
                   });
  }
}

static void ZLScheduleInject(void) {
  if (gInjected || gInjectScheduled) return;
  gInjectScheduled = true;

  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(gFirstDelay * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   gInjectScheduled = false;
                   ZLInjectTick();
                 });
}

static void ZLNoteState(lua_State *L) {
  if (!L || gInjected) return;
  bool isNew = false;
  pthread_mutex_lock(&gStateLock);
  bool found = false;
  for (lua_State *s : gStates)
    if (s == L) found = true;
  if (!found && gStates.size() < 16) {
    gStates.push_back(L);
    isNew = true;
  }
  pthread_mutex_unlock(&gStateLock);

  if (isNew) {
    ZLLog(@"التقطت lua_State جديد: %p (المجموع %zu)", L, (size_t)gStates.size());
    ZLScheduleInject();
  }
}

#pragma mark - الخطافات (بدون substrate: خطاف ذاتي على أول تعليمة)

static void ZLCaptureX0(void *x0) {
  if (!x0 || gInjected) return;
  ZLNoteState((lua_State *)x0);
}

/// يسلّح الخطافات. كل خطاف يشتغل مرة واحدة ثم يرجّع التعليمة الأصلية،
/// فالمؤقّت يعيد تسليحه كل نص ثانية لحد ما ينجح الحقن.
static bool ZLArmHooks(void) {
  if (!Resolve()) return false;

  int armed = 0;
  if (api.pcall && ZLHookOnce((void *)api.pcall, ZLCaptureX0)) armed++;
  if (api.pcallk && ZLHookOnce((void *)api.pcallk, ZLCaptureX0)) armed++;
  if (api.L_loadbufferx && ZLHookOnce((void *)api.L_loadbufferx, ZLCaptureX0)) armed++;
  if (api.L_loadbuffer && ZLHookOnce((void *)api.L_loadbuffer, ZLCaptureX0)) armed++;

  if (armed > 0 && !gHooksInstalled) {
    gHooksInstalled = true;
    ZLLog(@"تم تسليح %d خطاف (pcall=%p pcallk=%p loadbufferx=%p)", armed,
          (void *)api.pcall, (void *)api.pcallk, (void *)api.L_loadbufferx);
  }
  return armed > 0;
}

void InstallHooks(void) { (void)ZLArmHooks(); }

#pragma mark - واتشر الريلويد

static void ZLStartReloadWatcher(void) {
  static bool started = false;
  if (started) return;
  started = true;

  NSString *flag = [ZLSupportDir() stringByAppendingPathComponent:@"reload"];

  [NSTimer scheduledTimerWithTimeInterval:2.0
                                  repeats:YES
                                    block:^(NSTimer *t) {
                                      NSFileManager *fm = [NSFileManager defaultManager];
                                      if (![fm fileExistsAtPath:flag]) return;
                                      [fm removeItemAtPath:flag error:nil];

                                      std::vector<lua_State *> snapshot;
                                      pthread_mutex_lock(&gStateLock);
                                      snapshot = gStates;
                                      pthread_mutex_unlock(&gStateLock);

                                      for (lua_State *L : snapshot) {
                                        if (!ZLProbeState(L)) continue;
                                        ZLLog(@"ريلويد يدوي على الحالة %p", L);
                                        ZLRunMod(L, true);
                                        break;
                                      }
                                    }];
}

static void ZLHooksRetry(void) {
  @autoreleasepool {
    if (gInjected) return;

    bool armed = ZLArmHooks();
    if (armed) ZLStartReloadWatcher();

    static int tries = 0;
    if (armed) {
      tries = 0;  // فيه سيمبولات، كمّل لحد ما نلتقط حالة
    } else if (++tries > 240) {  // دقيقتين بدون سيمبولات Lua
      ZLLog(@"توقفت: ما لقيت سيمبولات Lua في أي صورة محمّلة");
      return;
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
                     ZLHooksRetry();
                   });
  }
}

void Start(void) {
  @autoreleasepool {
    ZLLog(@"Zaka Lua Loader قاعد يقوم ... support=%@", ZLSupportDir());
    ZLLoadConfig();

    if ([NSThread isMainThread]) {
      ZLHooksRetry();
    } else {
      dispatch_async(dispatch_get_main_queue(), ^{
        ZLHooksRetry();
      });
    }
  }
}

}  // namespace zllua
