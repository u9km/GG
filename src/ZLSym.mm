#include "ZLSym.h"

#include <dlfcn.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>

#pragma mark - الشكل 32 بت (نادراً ما يُستعمل، بس نغطيه)

static void *ZLScanImage32(const struct mach_header *hdr, intptr_t slide, const char *name) {
  if (!hdr || hdr->magic != MH_MAGIC) return NULL;

  const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
  for (uint32_t i = 0; i < hdr->ncmds; i++) {
    const struct load_command *lc = (const struct load_command *)cmdPtr;
    if (lc->cmdsize == 0) break;

    if (lc->cmd == LC_SYMTAB) {
      const struct symtab_command *st = (const struct symtab_command *)lc;
      const struct nlist *syms = (const struct nlist *)((const uint8_t *)hdr + st->symoff);
      const char *strs = (const char *)hdr + st->stroff;

      for (uint32_t k = 0; k < st->nsyms; k++) {
        const struct nlist *nl = &syms[k];
        if (nl->n_un.n_strx == 0 || (nl->n_type & N_STAB)) continue;
        if ((nl->n_type & N_TYPE) == N_UNDF) continue;
        const char *sym = strs + nl->n_un.n_strx;
        if (strcmp(sym, name) == 0 || (sym[0] == '_' && strcmp(sym + 1, name) == 0)) {
          return (void *)(nl->n_value + slide);
        }
      }
    }
    cmdPtr += lc->cmdsize;
  }
  return NULL;
}

#pragma mark - الشكل 64 بت

static void *ZLScanImage64(const struct mach_header_64 *hdr, intptr_t slide, const char *name) {
  if (!hdr || hdr->magic != MH_MAGIC_64) return NULL;

  const uint8_t *cmdPtr = (const uint8_t *)(hdr + 1);
  for (uint32_t i = 0; i < hdr->ncmds; i++) {
    const struct load_command *lc = (const struct load_command *)cmdPtr;
    if (lc->cmdsize < sizeof(struct load_command)) break;

    if (lc->cmd == LC_SYMTAB && lc->cmdsize >= sizeof(struct symtab_command)) {
      const struct symtab_command *st = (const struct symtab_command *)lc;
      if (st->symoff == 0 || st->stroff == 0 || st->nsyms == 0 || st->nsyms > 4000000) {
        cmdPtr += lc->cmdsize;
        continue;
      }
      const struct nlist_64 *syms = (const struct nlist_64 *)((const uint8_t *)hdr + st->symoff);
      const char *strs = (const char *)hdr + st->stroff;

      for (uint32_t k = 0; k < st->nsyms; k++) {
        const struct nlist_64 *nl = &syms[k];
        if (nl->n_un.n_strx == 0 || (nl->n_type & N_STAB)) continue;
        if ((nl->n_type & N_TYPE) == N_UNDF) continue;
        const char *sym = strs + nl->n_un.n_strx;
        if (strcmp(sym, name) == 0 || (sym[0] == '_' && strcmp(sym + 1, name) == 0)) {
          return (void *)(nl->n_value + slide);
        }
      }
    }
    cmdPtr += lc->cmdsize;
  }
  return NULL;
}

#pragma mark - البحث العام

void *ZLFindSymbol(const char *name) {
  if (!name || !name[0]) return NULL;

  // 1) dlsym العادي (يشتغل مع السيمبولات المُصدّرة)
  void *p = dlsym(RTLD_DEFAULT, name);
  if (p) return p;

  // 2) dlsym على كل صورة محمّلة (بعض الحالات RTLD_DEFAULT ما يشوفها)
  uint32_t count = _dyld_image_count();
  for (uint32_t i = 0; i < count; i++) {
    const char *imgName = _dyld_get_image_name(i);
    if (!imgName) continue;
    void *handle = dlopen(imgName, RTLD_NOLOAD | RTLD_LAZY);
    if (!handle) continue;
    p = dlsym(handle, name);
    dlclose(handle);
    if (p) return p;
  }

  // 3) قراءة جدول السيمبولات مباشرة (يغطي السيمبولات المخفية داخل اللعبة)
  for (uint32_t i = 0; i < count; i++) {
    const struct mach_header *hdr = _dyld_get_image_header(i);
    if (!hdr) continue;
    intptr_t slide = _dyld_get_image_vmaddr_slide(i);

    if (hdr->magic == MH_MAGIC_64) {
      p = ZLScanImage64((const struct mach_header_64 *)hdr, slide, name);
    } else if (hdr->magic == MH_MAGIC) {
      p = ZLScanImage32(hdr, slide, name);
    } else {
      p = NULL;
    }
    if (p) return p;
  }

  return NULL;
}
