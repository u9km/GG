# Zaka Lua Loader — dylib كامل متكامل

الـ dylib هذا يحقن بلوك المود (اللي كان مدسوس جوّا `BRPlayerCharacterBase.lua`) داخل **lua_State** تبع اللعبة وقت التشغيل، من غير ما تبدّل أي ملف أصلي في الـ IPA.

يعني: تنسخ deb واحد → تلعب. الملف اللوجيكي (`mod.lua`) صار **مدمج جوّا الـ dylib** (gzip) — ما يحتاج تنقل ملفات جانبية.

---

## 1) الملف اللي أرسلته — إيش صار فيه

| الشي | الحالة |
|---|---|
| `BRPlayerCharacterBase.lua` | 14258 سطر. أول ~506 سطر = كلاس اللعبة الأصلي (RPCs + دوال)، والباقي = بلوك مود محقون (ESP, Aimbot, Skin, Bypass, Menu) |
| بلوك المود | استخرجته كامل → `lua/mod.lua` (13751 سطر) |
| الـ prologue | أضفت الـ `locals` اللي كان يشوفها من الملف الأصلي (`GameplayData`, `GamePlayTools`, `EParachuteState`...) عشان يشتغل كـ chunk مستقل |
| فحص الصياغة | الملف كامل والـ chunk كلاهما يمرّان parse سليم (Lua parser) |

> ملاحظة مهمة: بلوك المود فيه كود يحاول يعدّل إعدادات وأشياء داخل اللعبة (bypass / ESP / aimbot). تشغيله على حسابك = المخاطرة عليك (احتمال ban). هذا كودك وأنت اللي تقرر.

---

## 2) كيف يشتغل الـ dylib (تقنياً)

1. عند تحميل الـ dylib داخل عملية اللعبة (`constructor`) يتحقق من bundle id.
2. يحلّ سيمبولات Lua:
   - أول شي `dlsym(RTLD_DEFAULT)`.
   - إذا ما لقاها (شائع، لأن slua مركّب ستاتيكي ومخفي)، يروح يقرأ **LC_SYMTAB** لكل صورة Mach-O محمّلة ويطابق الأسماء (`lua_pcall`, `luaL_loadbufferx`, `luaL_newstate`...). هذا يشتغل حتى مع السيمبولات local.
3. يركّب `MSHookFunction` على:
   - `luaL_newstate` و `lua_newstate` → يلتقط `lua_State` أول ما تُخلق.
   - `lua_pcall` → شبكة أمان: يلتقط الحالة من أول argument (مع fast-path بدون قفل حتى ما يأثر على الأداء).
4. كل ثانية يعمل probe داخل الحالة: هل `slua` موجود و `import` دالة؟ إذا نعم → ينفّذ `mod.lua` داخل نفس الـ state (loadbuffer + pcall مع حماية من الكراش).
5. أي خطأ يطلع → ينكتب في `loader.log`، واللعبة تكمل (كل شي داخل pcall).

الحد الأقصى للمحاولات: 900 محاولة (تقدر تغيّرها من `config.plist`).

---

## 3) البناء (ما ينبني على هذا الجهاز — يحتاج Theos + iOS SDK)

الـ dylib **مو مبني هنا** (ماكو Theos ولا iOS SDK على السيرفر). عندك ثلاث طرق:

### أ) على ماك/Linux مع Theos
```bash
export THEOS=~/theos
./build.sh
# الناتج: packages/com.zaka.lualoader_1.0.0_iphoneos-arm64.deb
```
أو بدون سكربت:
```bash
python3 tools/embed.py lua/mod.lua src
make package FINALPACKAGE=1
```

### ب) بدون ماك — GitHub Actions (جاهز في المشروع)
1. ارفع المجلد على GitHub.
2. `.github/workflows/build.yml` موجود ويبني لحاله على `macos-14`.
3. من تبويب **Actions** نزّل الـ artifact → فيه `.deb` جاهز.

### ج) rootless (Dopamine / palera1n rootless)
```bash
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
```

---

## 4) التركيب

**Jailbreak (rootful / rootless):**
```bash
dpkg -i com.zaka.lualoader_1.0.0_iphoneos-arm64.deb
# أو افتح الـ deb بـ Filza → Install
```
بعدها اقفل اللعبة من الـ App Switcher وافتحها من جديد (ما يحتاج respring عادة، بس لو ما اشتغل سوي respring).

**بدون Jailbreak (TrollStore):**
- خذ `ZakaLuaLoader.dylib` من `.theos/obj/arm64/` (أو arm64e)، وادخله في الـ IPA بـ TrollFools / ESign / Sideloadly، ثم ثبّت.
- الـ dylib يتعرف على المسار لوحده (`/var/jb/...` أو مجلد التطبيق).

---

## 5) الإعدادات والسجل

مجلد الدعم (يُنشأ تلقائياً):
```
/var/mobile/Library/ZakaLuaLoader/        (rootful)
/var/jb/var/mobile/Library/ZakaLuaLoader/ (rootless)
مجلد التطبيق/Library/ZakaLuaLoader/       (بدون JB)
```

| الملف | الوظيفة |
|---|---|
| `loader.log` | كل شي: السيمبولات، الحالات الملتقطة، نتيجة الحقن، أخطاء Lua |
| `mod.lua` | (اختياري) نسخة معدّلة تتجاوز المدمجة — تعدّل وتضغط reload بدون rebuild |
| `reload` | أنشئ ملف فاضي بهذا الاسم → يعيد تنفيذ المود فوراً (كل 2 ثانية يراقب) |
| `bundles.txt` | bundle id إضافي، كل سطر واحد |
| `config.plist` | `AllowAll`, `MaxAttempts`, `RetryInterval`, `FirstDelay` |

مثال `config.plist`:
```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>AllowAll</key><false/>
    <key>MaxAttempts</key><integer>900</integer>
    <key>RetryInterval</key><real>1.0</real>
    <key>FirstDelay</key><real>0.5</real>
</dict>
</plist>
```

---

## 6) لو ما اشتغل — اقرأ السجل بهذا الترتيب

| في `loader.log` | المعنى | الحل |
|---|---|---|
| `تجاهلت التطبيق ...` | bundle id مو بالقائمة | ضيفه في `bundles.txt` أو `AllowAll=true` |
| `ما لقيت سيمبولات Lua` | الأسماء مختلفة أو الـ VM مش Lua قياسي (مثلاً محمي) | جرّب نسخة اللعبة الصح؛ شوف إذا الـ binary فيه `lua_pcall` بأداة مثل `nm` |
| `ما التقطت أي lua_State بعد` | الخطافات ركّبت بس الحالة ما انخلقت / الـ VM يخلقها بطريقة ثانية | أرسل لي السجل وأعدّل الالتقاط |
| `probe فشل` / `خطأ أثناء تنفيذ المود` | الـ chunk اشتغل بس ناقصه API أو فيه تعارض | السجل يطبع رسالة Lua الحقيقية + السطر |
| اللعبة تسكّر | تعارض hook أو state مو جاهز | احذف الـ dylib؛ أرسل آخر 30 سطر من السجل |

---

## 7) هيكل المشروع

```
zaka-lua-loader/
├── Makefile                     # Theos tweak
├── control                      # بيانات الحزمة
├── build.sh                     # embed + make package
├── lua/mod.lua                  # بلوك المود مستقل (13751 سطر)
├── src/
│   ├── main.mm                  # constructor + فلترة bundle id
│   ├── ZLLua.mm                 # التقاط lua_State + الحقن + reload watcher
│   ├── ZLLua.h
│   ├── ZLSym.mm                 # dlsym + قراءة LC_SYMTAB (سيمبولات مخفية)
│   ├── ZLSym.h
│   ├── ZLLog.mm                 # سجل + اختيار مجلد الدعم
│   ├── ZLLog.h
│   ├── zl_mod_lua_data.mm       # mod.lua مدمج gzip (مولّد)
│   └── zl_mod_lua_data.h
├── tools/
│   ├── extract_mod.py           # يستخرج بلوك المود من ملفك + prologue
│   └── embed.py                 # يدمج lua/mod.lua داخل الـ dylib
├── layout/                      # ملفات تُنسخ على الجهاز عند التركيب
└── .github/workflows/build.yml  # بناء deb على GitHub بدون ماك
```

---

## 8) حدود لازم تعرفها (بصراحة)

- **ما بنيته هنا**: ماكو toolchain iOS على هذا السيرفر، فالمشروع جاهز للبناء مو مبني. البناء عندك أو على GitHub Actions (جاهز).
- **الالتقاط يعتمد على أسماء دوال Lua**: غطّيت ثلاث طرق (dlsym، dlsym لكل صورة، قراءة symtab). لو اللعبة نسخة مختلفة كلياً، السجل يقول لك بالضبط وين وقف.
- **الـ mod.lua نفسه كودك**: أنا نقلته كما هو + prologue فقط، ما نظّفته ولا شلت العلامات المائية. لو تبي نسخة نظيفة (بدون توقيعات/رسائل تيليجرام، أو تحسين الأداء) قول لي.
