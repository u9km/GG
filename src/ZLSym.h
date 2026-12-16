#pragma once

#ifdef __cplusplus
extern "C" {
#endif

/// يدوّر على سيمبول C داخل العملية:
/// 1) dlsym على RTLD_DEFAULT ثم على كل صورة محمّلة (RTLD_NOLOAD)
/// 2) إذا ما نفع، يقرأ LC_SYMTAB لكل صورة ويطابق الأسماء (يشتغل حتى
///    مع السيمبولات المخفية / local داخل binary اللعبة).
/// يرجع NULL إذا ما لقاه.
void *ZLFindSymbol(const char *name);

#ifdef __cplusplus
}
#endif
