#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
inject.py — يحقن ZakaLuaLoader.dylib داخل ملف IPA بدون جلبريك.

الطريقة (نفس مبدأ insert_dylib، مكتوبة من الصفر):
  1) يفك الـ IPA، يلقى Payload/*.app والـ executable الرئيسي من Info.plist
  2) ينسخ الـ dylib إلى App.app/Frameworks/
  3) يضيف load command نوع LC_LOAD_DYLIB داخل الـ Mach-O الرئيسي
     (المسار @executable_path/Frameworks/ZakaLuaLoader.dylib)
  4) يظبّط UIFileSharingEnabled + LSSupportsOpeningDocumentsInPlace
     حتى تشوف loader.log من تطبيق Files / Filza
  5) يعيد يبني IPA جديد (غير موقّع — ESign / Sideloadly / TrollStore يوقّعونه وقت التركيب)

الاستخدام:
  python3 tools/inject.py --ipa input.ipa --dylib dist/ZakaLuaLoader.dylib --out dist/game-injected.ipa
  python3 tools/inject.py --selftest          # اختبار داخلي على Mach-O اصطناعي

ملاحظة صريحة: الأداة تحتاج مساحة فاضية داخل منطقة الـ load commands
(header padding). معظم تطبيقات iOS فيها مساحة كافية. لو ما فيهاش،
الأداة تطلع رسالة واضحة وتقترح البديل (TrollFools يحقن وقت التركيب).
"""
import argparse
import os
import plistlib
import shutil
import struct
import sys
import tempfile
import zipfile

MH_MAGIC_64 = 0xFEEDFACF
MH_CIGAM_64 = 0xCFFAEDFE
MH_MAGIC = 0xFEEDFACE
MH_CIGAM = 0xCEFAEDFE
FAT_MAGIC = 0xCAFEBABE
FAT_MAGIC_64 = 0xCAFEBABF

LC_SEGMENT_64 = 0x19
LC_LOAD_DYLIB = 0x0C
LC_CODE_SIGNATURE = 0x1D
MH_EXECUTE = 0x2

HEADER64_SIZE = 32
HEADER32_SIZE = 28
SEGMENT64_SIZE = 72
SECTION64_SIZE = 80
DYLIB_CMD_SIZE = 24


class InjectError(Exception):
    pass


# ----------------------------------------------------------------------------
# أدوات قراءة
# ----------------------------------------------------------------------------

def align8(n):
    return (n + 7) & ~7


def read_u32(buf, off, endian):
    return struct.unpack_from(endian + "I", buf, off)[0]


def iter_load_commands(buf, hdr_size, ncmds, sizeofcmds, endian):
    off = hdr_size
    end = hdr_size + sizeofcmds
    if end > len(buf):
        raise InjectError("sizeofcmds أكبر من حجم الملف (ملف تالف؟)")
    for _ in range(ncmds):
        if off + 8 > end:
            raise InjectError("load command مقصوص")
        cmd, cmdsize = struct.unpack_from(endian + "II", buf, off)
        if cmdsize < 8 or off + cmdsize > end:
            raise InjectError("cmdsize غير صالح عند %#x" % off)
        yield off, cmd, cmdsize
        off += cmdsize


def first_data_offset(buf, hdr_size, ncmds, sizeofcmds, endian):
    """أصغر fileoff لمقطع/سكشن — أي مكان قبله يعتبر مساحة فاضية للـ load commands."""
    limit = len(buf)
    for off, cmd, cmdsize in iter_load_commands(buf, hdr_size, ncmds, sizeofcmds, endian):
        if cmd == LC_SEGMENT_64 and cmdsize >= SEGMENT64_SIZE:
            fileoff = struct.unpack_from(endian + "Q", buf, off + 40)[0]
            nsects = struct.unpack_from(endian + "I", buf, off + 64)[0]
            if fileoff > 0:
                limit = min(limit, fileoff)
            sec_off = off + SEGMENT64_SIZE
            for _ in range(nsects):
                if sec_off + SECTION64_SIZE > off + cmdsize:
                    break
                s_off = struct.unpack_from(endian + "I", buf, sec_off + 48)[0]
                if s_off > 0:
                    limit = min(limit, s_off)
                sec_off += SECTION64_SIZE
    return limit


def has_dylib(buf, hdr_size, ncmds, sizeofcmds, endian, name):
    for off, cmd, cmdsize in iter_load_commands(buf, hdr_size, ncmds, sizeofcmds, endian):
        if cmd == LC_LOAD_DYLIB:
            str_off = struct.unpack_from(endian + "I", buf, off + 8)[0]
            raw = buf[off + str_off:off + cmdsize].split(b"\x00", 1)[0]
            if raw.decode("utf-8", "replace") == name:
                return True
    return False


# ----------------------------------------------------------------------------
# الحقن في Mach-O واحد (thin)
# ----------------------------------------------------------------------------

def inject_thin(data, dylib_path, dry_run=False):
    if len(data) < HEADER64_SIZE:
        raise InjectError("الملف أصغر من Mach-O header")

    magic_be = struct.unpack_from(">I", data, 0)[0]
    if magic_be == MH_MAGIC_64 or magic_be == MH_MAGIC:
        endian = ">"
        magic = magic_be
    else:
        magic_le = struct.unpack_from("<I", data, 0)[0]
        if magic_le == MH_MAGIC_64 or magic_le == MH_MAGIC:
            endian = "<"
            magic = magic_le
        else:
            raise InjectError("مش Mach-O معروف (magic=%#x)" % magic_le)

    if magic == MH_MAGIC_64:
        hdr_size = HEADER64_SIZE
    else:
        raise InjectError("هذا الملف 32-bit — ما ندعمه (تطبيقات iOS الحديثة كلها 64-bit)")

    cputype, cpusubtype, filetype, ncmds, sizeofcmds, flags = struct.unpack_from(
        endian + "IIIIII", data, 4)

    if has_dylib(data, hdr_size, ncmds, sizeofcmds, endian, dylib_path):
        return data, "already"

    name_bytes = dylib_path.encode("utf-8") + b"\x00"
    cmd_size = align8(DYLIB_CMD_SIZE + len(name_bytes))

    lc_end = hdr_size + sizeofcmds
    limit = first_data_offset(data, hdr_size, ncmds, sizeofcmds, endian)

    if lc_end + cmd_size > limit:
        raise InjectError(
            "ما فيه مساحة فاضية كافية للـ load command الجديد "
            "(محتاج %d بايت، المتاح %d). استعمل TrollFools/ESign للحقن وقت التركيب."
            % (cmd_size, max(0, limit - lc_end)))

    # نتأكد إن المساحة اللي بنكتب فيها أصفار فعلاً (ما نكتب فوق بيانات)
    padding = data[lc_end:lc_end + cmd_size]
    if padding.strip(b"\x00"):
        raise InjectError("المساحة بعد load commands مو فاضية — وقفت قبل ما أخرّب الملف")

    buf = bytearray(data)

    # dylib_command: cmd, cmdsize, name_offset, timestamp, current_version, compat_version
    struct.pack_into(endian + "IIIIII", buf, lc_end,
                     LC_LOAD_DYLIB, cmd_size, DYLIB_CMD_SIZE, 2, 0x10000, 0x10000)
    buf[lc_end + DYLIB_CMD_SIZE:lc_end + DYLIB_CMD_SIZE + len(name_bytes)] = name_bytes

    struct.pack_into(endian + "I", buf, 16, ncmds + 1)              # ncmds
    struct.pack_into(endian + "I", buf, 20, sizeofcmds + cmd_size)  # sizeofcmds

    return bytes(buf), "injected"


def inject_fat(data, dylib_path):
    """يعالج fat binary: يحقن في كل شريحة arm64/arm64e."""
    magic = struct.unpack_from(">I", data, 0)[0]
    if magic not in (FAT_MAGIC, FAT_MAGIC_64):
        raise InjectError("fat magic غير معروف")

    is64 = magic == FAT_MAGIC_64
    nfat = struct.unpack_from(">I", data, 4)[0]
    if nfat > 16:
        raise InjectError("عدد الشرائح غير معقول")

    entry_size = 32 if is64 else 20
    archs = []
    for i in range(nfat):
        base = 8 + i * entry_size
        if is64:
            cputype, cpusubtype, offset, size, align_, _res = struct.unpack_from(
                ">IIQQII", data, base)
        else:
            cputype, cpusubtype, offset, size, align_ = struct.unpack_from(">IIIII", data, base)
        archs.append([cputype, cpusubtype, offset, size, align_])

    out = bytearray(data)
    changed = False
    # من الآخر للأول عشان الإزاحات ما تتأثرش لو احتجنا نكبّر شريحة
    for arch in sorted(archs, key=lambda a: a[2], reverse=True):
        cputype, cpusubtype, offset, size, align_ = arch
        slice_data = bytes(out[offset:offset + size])
        try:
            new_slice, status = inject_thin(slice_data, dylib_path)
        except InjectError as e:
            raise InjectError("شريحة %#x: %s" % (cputype, e))
        if status == "already":
            continue
        if len(new_slice) != len(slice_data):
            raise InjectError("تغيّر حجم الشريحة — غير مدعوم")
        out[offset:offset + size] = new_slice
        changed = True

    if not changed:
        return bytes(out), "already"

    # تحديث حجم الشريحة لو تغيّر (ما نتغيّرش هنا، بس نحدّثه للأمان)
    return bytes(out), "injected"


def is_fat(data):
    magic = struct.unpack_from(">I", data, 0)[0]
    return magic in (FAT_MAGIC, FAT_MAGIC_64)


# ----------------------------------------------------------------------------
# IPA
# ----------------------------------------------------------------------------

def find_app(tmp):
    payload = os.path.join(tmp, "Payload")
    if not os.path.isdir(payload):
        raise InjectError("ما لقيت مجلد Payload داخل الـ IPA")
    apps = [d for d in os.listdir(payload) if d.endswith(".app")]
    if not apps:
        raise InjectError("ما لقيت أي *.app داخل Payload")
    return os.path.join(payload, apps[0])


def patch_info_plist(app_dir):
    path = os.path.join(app_dir, "Info.plist")
    with open(path, "rb") as f:
        pl = plistlib.load(f)
    pl["UIFileSharingEnabled"] = True
    pl["LSSupportsOpeningDocumentsInPlace"] = True
    with open(path, "wb") as f:
        plistlib.dump(pl, f, fmt=plistlib.FMT_BINARY)
    return pl


def zip_dir(src_dir, out_path):
    if os.path.exists(out_path):
        os.remove(out_path)
    with zipfile.ZipFile(out_path, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for root, _dirs, files in os.walk(src_dir):
            for name in files:
                full = os.path.join(root, name)
                rel = os.path.relpath(full, src_dir)
                info = zipfile.ZipInfo(rel)
                info.compress_type = zipfile.ZIP_DEFLATED
                mode = 0o755 if os.access(full, os.X_OK) else 0o644
                info.external_attr = (mode & 0xFFFF) << 16
                info.date_time = (2026, 1, 1, 0, 0, 0)
                with open(full, "rb") as f:
                    z.writestr(info, f.read())


def inject_ipa(ipa_path, dylib, out_path, load_path=None):
    if not os.path.isfile(ipa_path):
        raise InjectError("ما لقيت الـ IPA: %s" % ipa_path)
    if not os.path.isfile(dylib):
        raise InjectError("ما لقيت الـ dylib: %s" % dylib)

    load_path = load_path or "@executable_path/Frameworks/%s" % os.path.basename(dylib)

    tmp = tempfile.mkdtemp(prefix="zl-inject-")
    try:
        with zipfile.ZipFile(ipa_path) as z:
            z.extractall(tmp)

        app_dir = find_app(tmp)
        pl = patch_info_plist(app_dir)
        exe_name = pl.get("CFBundleExecutable")
        if not exe_name:
            raise InjectError("Info.plist ما فيه CFBundleExecutable")
        exe = os.path.join(app_dir, exe_name)
        if not os.path.isfile(exe):
            raise InjectError("ما لقيت الـ executable: %s" % exe_name)

        frameworks = os.path.join(app_dir, "Frameworks")
        os.makedirs(frameworks, exist_ok=True)
        shutil.copy2(dylib, os.path.join(frameworks, os.path.basename(dylib)))

        with open(exe, "rb") as f:
            data = f.read()

        if is_fat(data):
            new_data, status = inject_fat(data, load_path)
        else:
            new_data, status = inject_thin(data, load_path)

        with open(exe, "wb") as f:
            f.write(new_data)
        os.chmod(exe, 0o755)

        zip_dir(tmp, out_path)
        return status, app_dir
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


# ----------------------------------------------------------------------------
# اختبار داخلي: نبني Mach-O اصطناعي ونتأكد إن الحقن يشتغل
# ----------------------------------------------------------------------------

def build_fake_macho(padding=0x800):
    endian = "<"
    ncmds = 1
    sizeofcmds = SEGMENT64_SIZE + SECTION64_SIZE
    hdr = struct.pack(endian + "IIIIIIII", MH_MAGIC_64, 0x0100000C, 0, MH_EXECUTE,
                      ncmds, sizeofcmds, 0, 0)

    first_data = HEADER64_SIZE + sizeofcmds + padding
    seg = struct.pack(endian + "II16sQQQQIIII",
                      LC_SEGMENT_64, SEGMENT64_SIZE + SECTION64_SIZE,
                      b"__TEXT\x00" + b"\x00" * 9,
                      0x100000000, 0x4000, 0, first_data, 5, 5, 1, 0)
    sec = struct.pack(endian + "16s16sQQIIIIIIII",
                      b"__text\x00" + b"\x00" * 9, b"__TEXT\x00" + b"\x00" * 9,
                      0x100000000 + first_data, 0x10, first_data, 2, 0, 0,
                      0x80000400, 0, 0, 0)
    blob = bytearray(hdr + seg + sec)
    blob.extend(b"\x00" * (first_data - len(blob)))
    blob.extend(b"\x1f\x20\x03\xd5" * 4)   # nop
    return bytes(blob)


def selftest():
    ok = True
    target = "@executable_path/Frameworks/ZakaLuaLoader.dylib"

    # 1) فيه مساحة -> لازم ينجح
    macho = build_fake_macho(padding=0x800)
    out, status = inject_thin(macho, target)
    magic, cputype, cpusub, ftype, ncmds, sizeofcmds, _f, _r = struct.unpack_from(
        "<IIIIIIII", out, 0)
    found = has_dylib(out, HEADER64_SIZE, ncmds, sizeofcmds, "<", target)
    if status == "injected" and ncmds == 2 and found:
        print("PASS: الحقن نجح (ncmds=%d, sizeofcmds=%d)" % (ncmds, sizeofcmds))
    else:
        print("FAIL: الحقن ما نجح (%s, ncmds=%d, found=%s)" % (status, ncmds, found))
        ok = False

    # 2) تشغيل ثاني -> already
    out2, status2 = inject_thin(out, target)
    if status2 == "already" and out2 == out:
        print("PASS: ما يكرّر الحقن (already)")
    else:
        print("FAIL: كرّر الحقن (%s)" % status2)
        ok = False

    # 3) ما فيه مساحة -> لازم يرفض برسالة واضحة
    tight = build_fake_macho(padding=0)
    try:
        inject_thin(tight, target)
        print("FAIL: قبل الحقن بدون مساحة")
        ok = False
    except InjectError as e:
        print("PASS: رفض بدون مساحة — %s" % str(e)[:60])

    # 4) ملف مش Mach-O -> رفض
    try:
        inject_thin(b"not a macho at all........", target)
        print("FAIL: قبل ملف غير Mach-O")
        ok = False
    except InjectError:
        print("PASS: رفض ملف غير Mach-O")

    print("RESULT:", "OK" if ok else "FAILED")
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser(add_help=True)
    ap.add_argument("--ipa")
    ap.add_argument("--dylib")
    ap.add_argument("--out")
    ap.add_argument("--load-path", default=None,
                    help="مسار التحميل داخل الـ app (افتراضي @executable_path/Frameworks/<name>)")
    ap.add_argument("--selftest", action="store_true")
    args = ap.parse_args()

    if args.selftest:
        return selftest()

    if not (args.ipa and args.dylib and args.out):
        ap.print_help()
        return 2

    try:
        status, app_dir = inject_ipa(args.ipa, args.dylib, args.out, args.load_path)
    except InjectError as e:
        print("ERROR: %s" % e, file=sys.stderr)
        return 1

    print("OK (%s)" % status)
    print("app: %s" % os.path.basename(app_dir))
    print("out: %s (%.1f MB)" % (args.out, os.path.getsize(args.out) / 1048576.0))
    print("ملاحظة: الـ IPA غير موقّع — وقّعه بـ ESign / Sideloadly / TrollStore وقت التركيب.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
