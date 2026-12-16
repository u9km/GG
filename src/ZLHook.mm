// ZLHook.mm — تطبيق الخطاف بدون أي مكتبة خارجية (لا substrate، لا Dobby).
// يشتغل على arm64 / arm64e، على جهاز به جلبريك أو بدونه.
#include "ZLHook.h"
#include "ZLLog.h"

#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <mach/vm_map.h>
#include <mach/vm_prot.h>
#include <libkern/OSCacheControl.h>

#include <stdint.h>
#include <string.h>

#define ZL_MAX_HOOKS 8

// لازم حجم هذا التركيب يطابق اللي في ZLHook_arm64.S (24 بايت:
// 8 target + 8 note + 4 saved + 4 active)
typedef struct {
  void *target;
  void (*note)(void *);
  uint32_t saved;
  int32_t active;
} ZLSlot;

static_assert(sizeof(ZLSlot) == 24, "ZLSlot must stay 24 bytes (matches ZLHook_arm64.S)");

extern "C" {
__attribute__((used)) ZLSlot zl_slots[ZL_MAX_HOOKS];

void zl_stub_0(void);
void zl_stub_1(void);
void zl_stub_2(void);
void zl_stub_3(void);
void zl_stub_4(void);
void zl_stub_5(void);
void zl_stub_6(void);
void zl_stub_7(void);

/// يُستدعى من الـ stub: يرجّع التعليمة الأصلية، ينادي note، ويرجّع عنوان الدالة الأصلية.
void *zl_hook_fire(ZLSlot *slot, void *x0);
}

static void *const kZLStubs[ZL_MAX_HOOKS] = {
    (void *)&zl_stub_0, (void *)&zl_stub_1, (void *)&zl_stub_2, (void *)&zl_stub_3,
    (void *)&zl_stub_4, (void *)&zl_stub_5, (void *)&zl_stub_6, (void *)&zl_stub_7,
};

#pragma mark - أدوات الصفحات

static vm_size_t zl_page_size(void) {
  vm_size_t ps = 0;
  if (host_page_size(mach_host_self(), &ps) != KERN_SUCCESS || ps < 4096) ps = 16384;
  return ps;
}

static int zl_make_writable(void *addr) {
  vm_size_t ps = zl_page_size();
  vm_address_t page = (vm_address_t)addr & ~((vm_address_t)ps - 1);

  kern_return_t kr = vm_protect(mach_task_self(), page, (vm_size_t)ps, false,
                                VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
  if (kr == KERN_SUCCESS) return 1;

  // خطة بديلة: بعض الأجهزة/الإصدارات ما تقبل VM_PROT_COPY على صفحات الكود
  kr = vm_protect(mach_task_self(), page, (vm_size_t)ps, false, VM_PROT_READ | VM_PROT_WRITE);
  if (kr == KERN_SUCCESS) return 1;

  ZLLog(@"ZLHook: ما قدرت أخلّي الصفحة %p قابلة للكتابة (kr=%d)", (void *)page, (int)kr);
  return 0;
}

#pragma mark - قفزات

/// هل القفزة b من at إلى to داخل المدى المسموح (±128MB، مضاعفات 4 بايت)؟
static int zl_in_branch_range(const void *at, const void *to) {
  int64_t d = (int64_t)((const uint8_t *)to - (const uint8_t *)at);
  if (d & 3) return 0;
  int64_t off = d >> 2;
  return (off >= -(1LL << 25) && off < (1LL << 25));
}

static int zl_write_b(void *at, const void *to) {
  if (!zl_in_branch_range(at, to)) return 0;
  int64_t off = ((int64_t)((const uint8_t *)to - (const uint8_t *)at)) >> 2;
  uint32_t insn = 0x14000000u | ((uint32_t)off & 0x03FFFFFFu);
  *(volatile uint32_t *)at = insn;
  sys_icache_invalidate(at, 4);
  return 1;
}

/// إذا الـ stub بعيد أكثر من 128MB، نخصص صفحة قريبة من الهدف فيها قفزة مطلقة.
static void *zl_make_island(void *target, void *dest) {
  vm_size_t ps = zl_page_size();
  uintptr_t base = (uintptr_t)target & ~(uintptr_t)(ps - 1);

  for (int32_t i = 1; i <= 512; i++) {
    for (int s = -1; s <= 1; s += 2) {
      int64_t candidate = (int64_t)base + (int64_t)s * (int64_t)i * (int64_t)ps;
      if (candidate < 0x100000000LL) continue;

      mach_vm_address_t addr = (mach_vm_address_t)candidate;
      kern_return_t kr = mach_vm_allocate(mach_task_self(), &addr, (mach_vm_size_t)ps,
                                          VM_FLAGS_FIXED);
      if (kr != KERN_SUCCESS) continue;

      void *island = (void *)(uintptr_t)addr;
      if (!zl_in_branch_range(target, island)) {
        mach_vm_deallocate(mach_task_self(), addr, (mach_vm_size_t)ps);
        continue;
      }

      uint32_t *p = (uint32_t *)island;
      p[0] = 0x58000050u;  // ldr x16, #8
      p[1] = 0xD61F0200u;  // br  x16
      uint64_t abs = (uint64_t)(uintptr_t)dest;
      memcpy(&p[2], &abs, sizeof(abs));
      sys_icache_invalidate(island, 16);

      if (mach_vm_protect(mach_task_self(), addr, (mach_vm_size_t)ps, false,
                          VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
        mach_vm_deallocate(mach_task_self(), addr, (mach_vm_size_t)ps);
        continue;
      }
      return island;
    }
  }
  return NULL;
}

#pragma mark - نقطة الاستدعاء من الـ stub

extern "C" void *zl_hook_fire(ZLSlot *slot, void *x0) {
  if (!slot) return NULL;
  void *target = slot->target;
  if (!slot->active) return target;

  slot->active = 0;

  // الأهم: نرجّع التعليمة الأصلية أولاً حتى تصير الدالة طبيعية 100%
  if (target) {
    *(volatile uint32_t *)target = slot->saved;
    sys_icache_invalidate(target, 4);
  }

  if (slot->note) slot->note(x0);

  // نفضّي المكان حتى نقدر نعيد تسليح نفس الدالة بعدين (الخطاف "مرة واحدة"
  // في كل مرة، والتعليمة الأصلية رجعت مكانها أصلاً فوق).
  slot->target = NULL;
  slot->note = NULL;
  slot->active = 0;
  return target;
}

#pragma mark - الواجهة

int ZLHookOnce(void *target, void (*note)(void *x0)) {
#if !defined(__arm64__) && !defined(__aarch64__)
  ZLLog(@"ZLHook: معمارية غير مدعومة");
  return 0;
#else
  if (!target || !note) return 0;

  // ما نكرّر الخطاف على نفس الدالة وهي مسلّحة
  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    if (zl_slots[i].target == target && zl_slots[i].active) return 1;
  }

  int slot = -1;
  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    if (zl_slots[i].target == NULL) {
      slot = i;
      break;
    }
  }
  if (slot < 0) {
    ZLLog(@"ZLHook: ما بقى مكان لخطاف جديد");
    return 0;
  }

  if (((uintptr_t)target & 3) != 0) {
    ZLLog(@"ZLHook: العنوان %p غير محاذي لـ 4 بايت", target);
    return 0;
  }
  if (!zl_make_writable(target)) return 0;

  void *stub = kZLStubs[slot];
  void *entry = stub;
  if (!zl_in_branch_range(target, stub)) {
    entry = zl_make_island(target, stub);
    if (!entry) {
      ZLLog(@"ZLHook: الـ stub بعيد وما قدرت أخصص جزيرة قريبة (%p)", target);
      return 0;
    }
  }

  // الترتيب مهم: نجهّز الـ slot بالكامل قبل ما نكتب القفزة.
  // لو كتبنا القفزة أول، أي استدعاء للدالة في نفس اللحظة يلقى slot فاضي
  // ويرجع NULL => قفز لعنوان صفر. فالتجهيز أول، وبعده حاجز ذاكرة، وبعده القفزة.
  zl_slots[slot].note = note;
  zl_slots[slot].saved = *(volatile uint32_t *)target;
  zl_slots[slot].target = target;
  zl_slots[slot].active = 1;

  __atomic_thread_fence(__ATOMIC_SEQ_CST);

  if (!zl_write_b(target, entry)) {
    zl_slots[slot].target = NULL;
    zl_slots[slot].note = NULL;
    zl_slots[slot].active = 0;
    return 0;
  }
  return 1;
#endif
}

int ZLHookPending(void) {
  int n = 0;
  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    if (zl_slots[i].target && zl_slots[i].active) n++;
  }
  return n;
}

void ZLHookRemoveAll(void) {
  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    if (!zl_slots[i].target) continue;
    void *target = zl_slots[i].target;
    if (zl_slots[i].active && zl_make_writable(target)) {
      *(volatile uint32_t *)target = zl_slots[i].saved;
      sys_icache_invalidate(target, 4);
    }
    zl_slots[i].target = NULL;
    zl_slots[i].note = NULL;
    zl_slots[i].active = 0;
  }
}
