#!/usr/bin/env bash
# بناء الحزمة (deb) - يحتاج Theos + iOS SDK على جهاز macOS/Linux
set -euo pipefail
cd "$(dirname "$0")"

echo "[1/3] دمج lua/mod.lua داخل الـ dylib"
python3 tools/embed.py lua/mod.lua src

echo "[2/3] تجهيز Theos"
if [ -z "${THEOS:-}" ]; then
  export THEOS="$HOME/theos"
fi
if [ ! -d "$THEOS" ]; then
  echo "!! ما لقيت Theos في $THEOS — نصّبه من https://theos.dev/docs/installation"
  exit 1
fi

echo "[3/3] make package"
make clean package FINALPACKAGE=1

echo
echo "الملفات الجاهزة:"
ls -1 packages/*.deb 2>/dev/null || true
