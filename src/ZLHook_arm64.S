// ZLHook_arm64.S — stubs الخطاف (arm64 / arm64e)
//
// كل stub يُقفز إليه بـ b من أول تعليمة في الدالة الهدف.
// المطلوب منه: يحفظ المعاملات، ينادي zl_hook_fire(slot, x0)، ثم يرجّع
// التنفيذ للدالة الأصلية بنفس المعاملات (التعليمة الأصلية تكون رجعت مكانها).
//
// مهم: نستخدم br (مش bl) عشان x30 (عنوان الرجوع) يبقى مثل ما هو وقت
// دخولنا، وبالتالي دوال الدالة الأصلية ترجع مباشرة لمُناديها الأصلي.

#if defined(__arm64__) || defined(__aarch64__)

    .text
    .p2align 2

.macro ZL_STUB idx
    .p2align 2
    .globl _zl_stub_\idx
_zl_stub_\idx:
    sub  sp, sp, #0x70
    stp  x0, x1, [sp, #0x00]
    stp  x2, x3, [sp, #0x10]
    stp  x4, x5, [sp, #0x20]
    stp  x6, x7, [sp, #0x30]
    stp  x8, x9, [sp, #0x40]
    stp  x29, x30, [sp, #0x50]
    mov  x29, sp
    adrp x0, _zl_slots@PAGE
    add  x0, x0, _zl_slots@PAGEOFF
    add  x0, x0, #(\idx * 24)
    ldr  x1, [sp, #0x00]
    bl   _zl_hook_fire
    mov  x16, x0
    ldp  x0, x1, [sp, #0x00]
    ldp  x2, x3, [sp, #0x10]
    ldp  x4, x5, [sp, #0x20]
    ldp  x6, x7, [sp, #0x30]
    ldp  x8, x9, [sp, #0x40]
    ldp  x29, x30, [sp, #0x50]
    add  sp, sp, #0x70
    br   x16
.endm

    ZL_STUB 0
    ZL_STUB 1
    ZL_STUB 2
    ZL_STUB 3
    ZL_STUB 4
    ZL_STUB 5
    ZL_STUB 6
    ZL_STUB 7

#endif
