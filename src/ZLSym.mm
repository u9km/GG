#include "ZLSym.h"

#include <dlfcn.h>
#include <string.h>
#include <stdlib.h>
#include <stdio.h>
#include <mach-o/dyld.h>
#include <mach-o/loader.h>
#include <mach-o/nlist.h>

#ifndef LC_DYLD_EXPORTS_TRIE
#define LC_DYLD_EXPORTS_TRIE 0x80000033
#endif
#ifndef LC_DYLD_INFO_ONLY
#define LC_DYLD_INFO_ONLY 0x80000022
#endif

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

#pragma mark - شجرة التصدير (export trie)

// الملفات المشرّحة من App Store تفقد جدول LC_SYMTAB، لكن تبقى فيها شجرة
// التصدير (LC_DYLD_INFO / LC_DYLD_EXPORTS_TRIE). من غير هذي الشجرة
// dlsym يفشل على السيمبولات المخفية، فإحنا نقراها يدوياً.

static uint64_t ZLUleb(const uint8_t **pp, const uint8_t *end, int *ok) {
  const uint8_t *p = *pp;
  uint64_t v = 0;
  int shift = 0;
  while (p < end) {
    uint8_t b = *p++;
    if (shift < 64) v |= ((uint64_t)(b & 0x7f)) << shift;
    if (!(b & 0x80)) {
      *pp = p;
      *ok = 1;
      return v;
    }
    shift += 7;
    if (shift > 63) break;
  }
  *ok = 0;
  return 0;
}

static void *ZLTrieWalk(const uint8_t *trie, size_t size, uint32_t nodeOff,
                        const uint8_t *imgBase, const char *name, const char *prefix,
                        size_t prefixLen, int depth) {
  if (depth > 64 || nodeOff >= size || prefixLen > 480) return NULL;

  const uint8_t *end = trie + size;
  const uint8_t *p = trie + nodeOff;
  int ok = 0;

  uint64_t termSize = ZLUleb(&p, end, &ok);
  if (!ok) return NULL;

  if (termSize != 0) {
    const uint8_t *termEnd = p + (size_t)termSize;
    if (termEnd > end) return NULL;

    uint64_t flags = ZLUleb(&p, termEnd, &ok);
    if (!ok) return NULL;

    if ((flags & 0x08) == 0) {  // مش REEXPORT
      uint64_t addr = ZLUleb(&p, termEnd, &ok);
      if (ok && strcmp(prefix, name) == 0) {
        return (void *)(imgBase + (uintptr_t)addr);
      }
    }
    p = termEnd;
  }

  while (p < end && *p != 0) {
    const char *edge = (const char *)p;
    size_t edgeLen = strnlen(edge, (size_t)(end - p));
    if (edgeLen == 0 || p + edgeLen >= end) return NULL;
    p += edgeLen + 1;

    uint64_t childOff = ZLUleb(&p, end, &ok);
    if (!ok) return NULL;

    char childPrefix[512];
    size_t copy = prefixLen < sizeof(childPrefix) - 1 ? prefixLen : sizeof(childPrefix) - 1;
    memcpy(childPrefix, prefix, copy);
    size_t room = sizeof(childPrefix) - 1 - copy;
    if (edgeLen > room) edgeLen = room;
    memcpy(childPrefix + copy, edge, edgeLen);
    childPrefix[copy + edgeLen] = '\0';

    void *hit = ZLTrieWalk(trie, size, (uint32_t)childOff, imgBase, name, childPrefix,
                           copy + edgeLen, depth + 1);
    if (hit) return hit;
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
    else if (lc->cmd == LC_DYLD_INFO || lc->cmd == LC_DYLD_INFO_ONLY) {
      if (lc->cmdsize >= sizeof(struct dyld_info_command)) {
        const struct dyld_info_command *di = (const struct dyld_info_command *)lc;
        if (di->export_off && di->export_size && di->export_size < (32u << 20)) {
          const uint8_t *trie = (const uint8_t *)hdr + di->export_off;
          void *hit = ZLTrieWalk(trie, di->export_size, 0, (const uint8_t *)hdr, name, "", 0, 0);
          if (hit) return hit;
        }
      }
    }
    else if (lc->cmd == LC_DYLD_EXPORTS_TRIE) {
      if (lc->cmdsize >= sizeof(struct linkedit_data_command)) {
        const struct linkedit_data_command *ld = (const struct linkedit_data_command *)lc;
        if (ld->dataoff && ld->datasize && ld->datasize < (32u << 20)) {
          const uint8_t *trie = (const uint8_t *)hdr + ld->dataoff;
          void *hit = ZLTrieWalk(trie, ld->datasize, 0, (const uint8_t *)hdr, name, "", 0, 0);
          if (hit) return hit;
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
