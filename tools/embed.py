#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
يدمج lua/mod.lua داخل الـ dylib بشكل gzip (عشان الملف يبقى واحد متكامل)
وينتج:
    src/zl_mod_lua_data.h
    src/zl_mod_lua_data.c

Usage: python3 tools/embed.py lua/mod.lua src
"""
import sys, os, gzip, io


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 1
    src, outdir = sys.argv[1], sys.argv[2]
    raw = open(src, "rb").read()

    buf = io.BytesIO()
    # mtime=0 حتى يبقى الخرج ثابت (reproducible)
    with gzip.GzipFile(fileobj=buf, mode="wb", compresslevel=9, mtime=0) as gz:
        gz.write(raw)
    packed = buf.getvalue()

    lines = []
    lines.append("// مولّد تلقائياً بواسطة tools/embed.py - لا تعدّله باليد")
    lines.append("// المصدر: %s (%d bytes -> %d bytes gzip)" % (os.path.basename(src), len(raw), len(packed)))
    lines.append('extern "C" {')
    lines.append("extern const unsigned char zl_mod_lua_gz[] = {")
    chunk = []
    for i, b in enumerate(packed):
        chunk.append("0x%02x," % b)
        if len(chunk) == 16:
            lines.append("  " + "".join(chunk))
            chunk = []
    if chunk:
        lines.append("  " + "".join(chunk))
    lines.append("};")
    lines.append("extern const unsigned int zl_mod_lua_gz_len = %d;" % len(packed))
    lines.append("}  // extern \"C\"")
    lines.append("")

    d = os.path.dirname(os.path.abspath(src))
    header = """// مولّد تلقائياً بواسطة tools/embed.py
#pragma once
#ifdef __cplusplus
extern "C" {
#endif
extern const unsigned char zl_mod_lua_gz[];
extern const unsigned int zl_mod_lua_gz_len;
#ifdef __cplusplus
}
#endif
"""
    os.makedirs(outdir, exist_ok=True)
    open(os.path.join(outdir, "zl_mod_lua_data.h"), "w").write(header)
    open(os.path.join(outdir, "zl_mod_lua_data.mm"), "w").write("\n".join(lines))
    print("OK: %s (%d bytes raw, %d bytes gzip)" % (outdir, len(raw), len(packed)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
