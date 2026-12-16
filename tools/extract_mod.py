#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
يستخرج بلوك المود من ملف BRPlayerCharacterBase.lua ويضيف له prologue
(الـ locals اللي كان يشوفها في الملف الأصلي) حتى يصير chunk مستقل يقدر
الـ dylib ينفذه داخل lua_State تبع اللعبة.

Usage:
    python3 tools/extract_mod.py <input.lua> lua/mod.lua
"""
import sys, os, io

START_MARK = "BẮT ĐẦU FULL LOGIC MOD"
END_MARK = "KẾT THÚC LOGIC LOBBY SUPER CAR"

PROLOGUE = """--[[ =========================================================================
  Zaka Lua Loader - mod chunk (auto-extracted, do not edit the prologue by hand)
  المصدر: BRPlayerCharacterBase.lua  ->  بلوك المود فقط، صار chunk مستقل.
  ========================================================================= ]]--

-- حماية من التنفيذ المزدوج داخل نفس الجلسة (الريلويد اليدوي يتجاوزها)
if _G.__ZAKA_LUA_LOADED and not _G.__ZAKA_LUA_FORCE then
  return
end
_G.__ZAKA_LUA_LOADED = true
_G.__ZAKA_LUA_FORCE = nil

-- prologue: نفس الـ file-scope locals اللي كان الملف الأصلي يعرّفها فوق
local function _zl_req(n)
  local ok, m = pcall(require, n)
  if ok then return m end
  return nil
end
local function _zl_imp(n)
  local ok, m = pcall(import, n)
  if ok then return m end
  return nil
end

local ENetRole = _zl_imp("ENetRole")
local EPawnState = _zl_imp("EPawnState")
local ESpecialMovementType = _zl_imp("ESpecialMovementType")
local ESpiderSwingMoveState = _zl_imp("ESpiderSwingMoveState")
local ESurviveWeaponPropSlot = _zl_imp("ESurviveWeaponPropSlot")
local EParachuteState = _zl_imp("EParachuteState")
local EMovementMode = _zl_imp("EMovementMode")
local EStateType = _zl_imp("EStateType")
local ESTEPoseState = _zl_imp("ESTEPoseState")
local EGameModeType = _zl_imp("EGameModeType")
local STExtraGameStateBase = _zl_imp("STExtraGameStateBase")
local UKismetSystemLibrary = _zl_imp("KismetSystemLibrary")
local USTExtraBlueprintFunctionLibrary = _zl_imp("STExtraBlueprintFunctionLibrary")
local GameplayData = _zl_req("GameLua.GameCore.Data.GameplayData")
local GamePlayTools = _zl_req("GameLua.Mod.BaseMod.Common.GamePlayTools")
local MatchModeIds = _zl_req("GameLua.Mod.BaseMod.GamePlay.Config.MatchModeIdsConfig")

-- ===================== بداية بلوك المود الأصلي =====================
"""


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 1
    src_path, dst_path = sys.argv[1], sys.argv[2]
    with io.open(src_path, encoding="utf-8") as f:
        lines = f.read().split("\n")

    start = end = None
    for i, ln in enumerate(lines):
        if START_MARK in ln and start is None:
            start = i
        if END_MARK in ln:
            end = i
            break

    if start is None or end is None or end <= start:
        print("لم أجد علامات بداية/نهاية بلوك المود في الملف")
        return 2

    body = lines[start + 1:end + 1]
    out = PROLOGUE + "\n".join(body) + "\n"
    os.makedirs(os.path.dirname(os.path.abspath(dst_path)), exist_ok=True)
    with io.open(dst_path, "w", encoding="utf-8", newline="\n") as f:
        f.write(out)
    print("OK: %s  (%d lines, %d bytes)" % (dst_path, out.count("\n") + 1, len(out.encode("utf-8"))))
    return 0


if __name__ == "__main__":
    sys.exit(main())
