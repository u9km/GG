#pragma once
#include <stddef.h>

struct lua_State;

namespace zllua {

/// يحل كل سيمبولات Lua اللي نحتاجها. يرجع false إذا ما لقى الأساسيات.
bool Resolve(void);

/// يركّب خطافات على luaL_newstate / lua_newstate / lua_pcall حتى يلتقط lua_State.
void InstallHooks(void);

/// نقطة البداية: resolve + hooks + مراقبة ملف reload.
void Start(void);

/// حقن مباشر (تُستدعى تلقائياً بعد التقاط الحالة). ترجع true إذا نجح.
bool InjectNow(void);

}  // namespace zllua
