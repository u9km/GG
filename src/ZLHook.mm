// ZLHook.mm — تطبيق الخطاف بدون أي مكتبة خارجية (لا substrate، لا Dobby).
// يشتغل على arm64 / arm64e، على جهاز به جلبريك أو بدونه.
#include "ZLHook.h"
#include "ZLLog.h"

#include <mach/mach.h>
#include <mach/vm_map.h>
#include <mach/vm_prot.h>
#include <libkern/OSCacheControl.h>
#include <os/lock.h>

#include <stdint.h>
#include <string.h>

#if __has_include(<ptrauth.h>)
#include <ptrauth.h>
#endif

// iPhoneOS.sdk لا يحتوي على <mach/mach_vm.h> رغم وجود الدوال في libsystem_kernel
#if __has_include(<mach/mach_vm.h>)
#include <mach/mach_vm.h>
#else
extern "C" {
kern_return_t mach_vm_allocate(vm_map_t target, mach_vm_address_t *address,
                               mach_vm_size_t size, int flags);
kern_return_t mach_vm_deallocate(vm_map_t target, mach_vm_address_t address,
                                 mach_vm_size_t size);
kern_return_t mach_vm_protect(vm_map_t target, mach_vm_address_t address,
                              mach_vm_size_t size, boolean_t set_maximum,
                              vm_prot_t new_protection);
}
#endif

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

static void *g_islands[ZL_MAX_HOOKS];
static os_unfair_lock g_lock = OS_UNFAIR_LOCK_INIT;

#pragma mark - أدوات PAC والصفحات

static inline void *zl_strip_pac(void *ptr) {
#if __has_feature(ptrauth_calls)
  return ptr ? ptrauth_strip(ptr, ptrauth_key_function_pointer) : NULL;
#else
  return ptr;
#endif
}

static vm_size_t zl_page_size(void) {
  vm_size_t ps = 0;
  if (host_page_size(mach_host_self(), &ps) != KERN_SUCCESS || ps < 4096) ps = 16384;
  return ps;
}

/// تعديل 4 بايت في صفحة كود مع الحفاظ على صلاحية التنفيذ (R-X) بدون تعطيل بقية دوال الصفحة.
static int zl_patch_uint32(void *addr, uint32_t insn) {
  vm_size_t ps = zl_page_size();
  vm_address_t page = (vm_address_t)addr & ~((vm_address_t)ps - 1);
  vm_address_t offset = (vm_address_t)addr - page;

  // المسار 1: تعديل مباشر (ينجح مع الجلبريك أو الصفحات القابلة للتعديل) ثم إعادة RX
  kern_return_t kr = vm_protect(mach_task_self(), page, ps, false, VM_PROT_READ | VM_PROT_WRITE);
  if (kr == KERN_SUCCESS) {
    *(volatile uint32_t *)addr = insn;
    sys_icache_invalidate(addr, 4);
    vm_protect(mach_task_self(), page, ps, false, VM_PROT_READ | VM_PROT_EXECUTE);
    return 1;
  }

  // المسار 2 (بدون جلبريك): نسخ الصفحة لصفحة جديدة، تعديلها، جعلها RX، واستبدالها بـ vm_remap
  vm_address_t scratch = 0;
  if (vm_allocate(mach_task_self(), &scratch, ps, VM_FLAGS_ANYWHERE) == KERN_SUCCESS) {
    memcpy((void *)scratch, (void *)page, ps);
    *(uint32_t *)(scratch + offset) = insn;
    sys_icache_invalidate((void *)scratch, ps);

    if (vm_protect(mach_task_self(), scratch, ps, false,
                   VM_PROT_READ | VM_PROT_EXECUTE) == KERN_SUCCESS) {
      vm_prot_t cur_prot = VM_PROT_NONE;
      vm_prot_t max_prot = VM_PROT_NONE;
      vm_address_t dst = page;
      kr = vm_remap(mach_task_self(), &dst, ps, 0, VM_FLAGS_FIXED | VM_FLAGS_OVERWRITE,
                    mach_task_self(), scratch, false, &cur_prot, &max_prot, VM_INHERIT_NONE);
      if (kr == KERN_SUCCESS) {
        sys_icache_invalidate(addr, 4);
        vm_deallocate(mach_task_self(), scratch, ps);
        return 1;
      }
    }
    vm_deallocate(mach_task_self(), scratch, ps);
  }

  // المسار 3: خطة احتياطية بـ VM_PROT_COPY مع محاولة استعادة RX
  kr = vm_protect(mach_task_self(), page, ps, false,
                  VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
  if (kr == KERN_SUCCESS) {
    *(volatile uint32_t *)addr = insn;
    sys_icache_invalidate(addr, 4);
    if (vm_protect(mach_task_self(), page, ps, false,
                   VM_PROT_READ | VM_PROT_EXECUTE) != KERN_SUCCESS) {
      ZLLog(@"ZLHook: تحذير — تعذرت إعادة صلاحية التنفيذ للصفحة %p", (void *)page);
    }
    return 1;
  }

  ZLLog(@"ZLHook: فشل تعديل الصفحة %p (kr=%d)", (void *)page, (int)kr);
  return 0;
}

#pragma mark - قفزات

/// هل القفزة b من at إلى to داخل المدى المسموح (±128MB، مضاعفات 4 بايت)؟
static int zl_in_branch_range(const void *at, const void *to) {
  int64_t d = (int64_t)(uintptr_t)to - (int64_t)(uintptr_t)at;
  if (d & 3) return 0;
  int64_t off = d >> 2;
  return (off >= -(1LL << 25) && off < (1LL << 25));
}

static uint32_t zl_encode_b(const void *at, const void *to) {
  int64_t off = ((int64_t)(uintptr_t)to - (int64_t)(uintptr_t)at) >> 2;
  return 0x14000000u | ((uint32_t)off & 0x03FFFFFFu);
}

/// إذا الـ stub بعيد أكثر من 128MB، نخصص صفحة قريبة من الهدف فيها قفزة مطلقة.
static void *zl_make_island(void *target, void *dest) {
  vm_size_t ps = zl_page_size();
  uintptr_t base = (uintptr_t)target & ~(uintptr_t)(ps - 1);
  void *raw_dest = zl_strip_pac(dest);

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
      uint64_t abs = (uint64_t)(uintptr_t)raw_dest;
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

  // قراءة target أولاً قبل أي تصفير حتى لا نرجع NULL أبداً إذا تزامن خيطان
  void *target = __atomic_load_n(&slot->target, __ATOMIC_ACQUIRE);
  if (!target) return NULL;

  int32_t expected = 1;
  if (__atomic_compare_exchange_n(&slot->active, &expected, 0, false,
                                  __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) {
    uint32_t saved = slot->saved;
    void (*note)(void *) = slot->note;

    // 1) نرجّع التعليمة الأصلية ونحافظ على صلاحية التنفيذ (R-X)
    zl_patch_uint32(target, saved);

    // 2) نفرّغ الـ slot قبل استدعاء note حتى لا نمسح أي خطاف جديد يُضاف داخل note
    __atomic_store_n(&slot->note, (void (*)(void *))NULL, __ATOMIC_RELAXED);
    __atomic_store_n(&slot->target, (void *)NULL, __ATOMIC_RELEASE);

    if (note) note(x0);
  }

  return target;
}

#pragma mark - الواجهة

int ZLHookOnce(void *target, void (*note)(void *x0)) {
#if !defined(__arm64__) && !defined(__aarch64__)
  ZLLog(@"ZLHook: معمارية غير مدعومة");
  return 0;
#else
  target = zl_strip_pac(target);
  if (!target || !note) return 0;

  if (((uintptr_t)target & 3) != 0) {
    ZLLog(@"ZLHook: العنوان %p غير محاذي لـ 4 بايت", target);
    return 0;
  }

  os_unfair_lock_lock(&g_lock);

  // ما نكرّر الخطاف على نفس الدالة وهي مسلّحة
  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    if (__atomic_load_n(&zl_slots[i].target, __ATOMIC_ACQUIRE) == target &&
        __atomic_load_n(&zl_slots[i].active, __ATOMIC_ACQUIRE)) {
      os_unfair_lock_unlock(&g_lock);
      return 1;
    }
  }

  int slot = -1;
  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    if (__atomic_load_n(&zl_slots[i].target, __ATOMIC_ACQUIRE) == NULL) {
      slot = i;
      break;
    }
  }
  if (slot < 0) {
    os_unfair_lock_unlock(&g_lock);
    ZLLog(@"ZLHook: ما بقى مكان لخطاف جديد");
    return 0;
  }

  // تحرير أي جزيرة قديمة كانت مرتبطة بهذا الـ slot
  if (g_islands[slot]) {
    mach_vm_deallocate(mach_task_self(), (mach_vm_address_t)(uintptr_t)g_islands[slot],
                       (mach_vm_size_t)zl_page_size());
    g_islands[slot] = NULL;
  }

  void *stub = zl_strip_pac(kZLStubs[slot]);
  void *entry = stub;
  void *island = NULL;
  if (!zl_in_branch_range(target, stub)) {
    island = zl_make_island(target, stub);
    if (!island) {
      os_unfair_lock_unlock(&g_lock);
      ZLLog(@"ZLHook: الـ stub بعيد وما قدرت أخصص جزيرة قريبة (%p)", target);
      return 0;
    }
    entry = island;
  }

  if (!zl_in_branch_range(target, entry)) {
    if (island) {
      mach_vm_deallocate(mach_task_self(), (mach_vm_address_t)(uintptr_t)island,
                         (mach_vm_size_t)zl_page_size());
    }
    os_unfair_lock_unlock(&g_lock);
    return 0;
  }

  // نجهّز الـ slot بالكامل قبل كتابة القفزة
  g_islands[slot] = island;
  zl_slots[slot].note = note;
  zl_slots[slot].saved = *(volatile uint32_t *)target;
  __atomic_store_n(&zl_slots[slot].target, target, __ATOMIC_RELEASE);
  __atomic_store_n(&zl_slots[slot].active, 1, __ATOMIC_SEQ_CST);

  uint32_t jump_insn = zl_encode_b(target, entry);
  if (!zl_patch_uint32(target, jump_insn)) {
    __atomic_store_n(&zl_slots[slot].active, 0, __ATOMIC_RELAXED);
    __atomic_store_n(&zl_slots[slot].note, (void (*)(void *))NULL, __ATOMIC_RELAXED);
    __atomic_store_n(&zl_slots[slot].target, (void *)NULL, __ATOMIC_RELEASE);
    if (island) {
      mach_vm_deallocate(mach_task_self(), (mach_vm_address_t)(uintptr_t)island,
                         (mach_vm_size_t)zl_page_size());
      g_islands[slot] = NULL;
    }
    os_unfair_lock_unlock(&g_lock);
    return 0;
  }

  os_unfair_lock_unlock(&g_lock);
  return 1;
#endif
}

int ZLHookPending(void) {
  int n = 0;
  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    if (__atomic_load_n(&zl_slots[i].target, __ATOMIC_ACQUIRE) &&
        __atomic_load_n(&zl_slots[i].active, __ATOMIC_ACQUIRE)) {
      n++;
    }
  }
  return n;
}

void ZLHookRemoveAll(void) {
  os_unfair_lock_lock(&g_lock);
  vm_size_t ps = zl_page_size();

  for (int i = 0; i < ZL_MAX_HOOKS; i++) {
    void *target = __atomic_load_n(&zl_slots[i].target, __ATOMIC_ACQUIRE);
    if (target) {
      int32_t was_active = __atomic_exchange_n(&zl_slots[i].active, 0, __ATOMIC_ACQ_REL);
      if (!was_active || zl_patch_uint32(target, zl_slots[i].saved)) {
        __atomic_store_n(&zl_slots[i].note, (void (*)(void *))NULL, __ATOMIC_RELAXED);
        __atomic_store_n(&zl_slots[i].target, (void *)NULL, __ATOMIC_RELEASE);
      }
    }
    if (g_islands[i]) {
      mach_vm_deallocate(mach_task_self(), (mach_vm_address_t)(uintptr_t)g_islands[i],
                         (mach_vm_size_t)ps);
      g_islands[i] = NULL;
    }
  }

  os_unfair_lock_unlock(&g_lock);
}
