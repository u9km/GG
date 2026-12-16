// ZLLua.mm - قلب الـ dylib: يلتقط lua_State تبع اللعبة وينفّذ بلوك المود جواه.

#include "ZLLua.h"
#include "ZLLog.h"
#include "ZLSym.h"

#import <Foundation/Foundation.h>
#import <substrate.h>
#import <dispatch/dispatch.h>

#include <zlib.h>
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
typedef const char *(*fn_tolstring)(lua_State *, int, size_t *);
typedef void (*fn_settop)(lua_State *, int);
typedef int (*fn_gettop)(lua_State *);
typedef int (*fn_type)(lua_State *, int);

struct Api {
  fn_newstate0 L_newstate = nullptr;
  fn_newstate2 newstate = nullptr;
  fn_loadbufferx L_loadbufferx = nullptr;
  fn_loadbuffer L_loadbuffer = nullptr;
  fn_pcall pcall = nullptr;
  fn_tolstring tolstring = nullptr;
  fn_settop settop = nullptr;
  fn_gettop gettop = nullptr;
  fn_type type = nullptr;
};

static Api api;
static std::vector<lua_State *> gStates;
static pthread_mutex_t gStateLock = PTHREAD_MUTEX_INITIALIZER;

static bool gHooksInstalled = false;
static bool gInjected = false;
static int gAttempts = 0;
static bool gInjectScheduled = false;

// سقف المحاولات والفواصل (تقدر تغيّرها من config.plist)
static int gMaxAttempts = 900;      // 900 محاولة
static double gRetryInterval = 1.0; // كل ثانية
static double gFirstDelay = 0.5;    // تأخير أول محاولة بعد ولادة الحالة

static const char *kProbeChunk =
    "local s = rawget(_G, 'slua')\n"
    "local i = rawget(_G, 'import')\n"
    "if s ~= nil and type(i) == 'function' then return true end\n"
    "return false\n";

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

static NSString *ZLTopString(lua_State *L) {
  if (!api.tolstring) return @"(unknown error)";
  const char *s = api.tolstring(L, -1, nullptr);
  return s ? [NSString stringWithUTF8String:s] : @"(non-string error)";
}

/// ينفّذ chunk ويرجع true إذا نجح. رسالة الخطأ ترجع في err.
static bool ZLRunChunk(lua_State *L, const char *buf, size_t len, const char *name,
                       bool wantResult, bool *boolResult, NSString **err) {
  if (!api.pcall) return false;

  int base = api.gettop ? api.gettop(L) : 0;

  int rc = ZLLoadChunk(L, buf, len, name);
  if (rc != 0) {
    if (err) *err = ZLTopString(L);
    if (api.settop) api.settop(L, base);
    return false;
  }

  rc = api.pcall(L, 0, wantResult ? 1 : 0, 0);
  if (rc != 0) {
    if (err) *err = ZLTopString(L);
    if (api.settop) api.settop(L, base);
    return false;
  }

  if (wantResult && boolResult) {
    bool v = false;
    if (api.type && api.type(L, -1) == 1 /* LUA_TBOOLEAN */) {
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
  bool ok = false;
  bool ready = false;
  ok = ZLRunChunk(L, kProbeChunk, strlen(kProbeChunk), "@zl_probe.lua", true, &ready, &err);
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
  if (!api.pcall || (!api.L_loadbufferx && !api.L_loadbuffer)) {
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
    if (!api.pcall || (!api.L_loadbufferx && !api.L_loadbuffer)) Resolve();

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

#pragma mark - الخطافات

static fn_newstate0 orig_L_newstate = nullptr;
static fn_newstate2 orig_newstate = nullptr;
static fn_pcall orig_pcall = nullptr;

static lua_State *hook_L_newstate(void) {
  lua_State *L = orig_L_newstate ? orig_L_newstate() : nullptr;
  ZLNoteState(L);
  return L;
}

static lua_State *hook_newstate(void *allocf, void *ud) {
  lua_State *L = orig_newstate ? orig_newstate(allocf, ud) : nullptr;
  ZLNoteState(L);
  return L;
}

static int hook_pcall(lua_State *L, int nargs, int nresults, int errfunc) {
  // مسار سريع: lua_pcall تُستدعى آلاف المرات، فما ناخذ قفل كل مرة
  static thread_local lua_State *tlsLastState = nullptr;
  if (L && L != tlsLastState && !gInjected) {
    tlsLastState = L;
    ZLNoteState(L);
  }
  if (!orig_pcall) return -1;
  return orig_pcall(L, nargs, nresults, errfunc);
}

bool Resolve(void) {
  if (api.pcall && (api.L_loadbufferx || api.L_loadbuffer)) return true;

  api.L_newstate = (fn_newstate0)ZLFindSymbol("luaL_newstate");
  api.newstate = (fn_newstate2)ZLFindSymbol("lua_newstate");
  api.L_loadbufferx = (fn_loadbufferx)ZLFindSymbol("luaL_loadbufferx");
  api.L_loadbuffer = (fn_loadbuffer)ZLFindSymbol("luaL_loadbuffer");
  api.pcall = (fn_pcall)ZLFindSymbol("lua_pcall");
  api.tolstring = (fn_tolstring)ZLFindSymbol("lua_tolstring");
  api.settop = (fn_settop)ZLFindSymbol("lua_settop");
  api.gettop = (fn_gettop)ZLFindSymbol("lua_gettop");
  api.type = (fn_type)ZLFindSymbol("lua_type");

  ZLLog(@"سيمبولات: newstate=%p luaL_newstate=%p loadbufferx=%p loadbuffer=%p pcall=%p",
        api.newstate, api.L_newstate, api.L_loadbufferx, api.L_loadbuffer, api.pcall);

  return api.pcall && (api.L_loadbufferx || api.L_loadbuffer) && api.tolstring && api.settop;
}

void InstallHooks(void) {
  if (gHooksInstalled) return;
  if (!Resolve()) {
    ZLLog(@"ما لقيت سيمبولات Lua — بجرب بعد شوي");
    return;
  }
  gHooksInstalled = true;

  if (api.L_newstate) {
    MSHookFunction((void *)api.L_newstate, (void *)hook_L_newstate, (void **)&orig_L_newstate);
  }
  if (api.newstate) {
    MSHookFunction((void *)api.newstate, (void *)hook_newstate, (void **)&orig_newstate);
  }
  if (api.pcall) {
    MSHookFunction((void *)api.pcall, (void *)hook_pcall, (void **)&orig_pcall);
  }
  ZLLog(@"انركّبت الخطافات (newstate=%d lua_pcall=%d)", orig_L_newstate != nullptr,
        orig_pcall != nullptr);
}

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
    if (gHooksInstalled) {
      ZLStartReloadWatcher();
      return;
    }

    InstallHooks();
    if (gHooksInstalled) {
      // الخطافات ركّبت — الالتقاط نفسه يتكفّل بالباقي
      ZLStartReloadWatcher();
      return;
    }

    static int tries = 0;
    if (++tries > 180) {  // 3 دقائق
      ZLLog(@"توقفت عن محاولة تركيب الخطافات — ما لقيت سيمبولات Lua");
      return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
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
