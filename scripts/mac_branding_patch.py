#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""M9-MAC-BRAND-01: macOS 安装包品牌化补丁（VSDJ Pro）。

只改 macOS 侧显示名/身份，不动 C++ 源码、不动 Windows/NSIS 打包路径、
不动 CMAKE_OSX_DEPLOYMENT_TARGET（最低系统版本保持 11.0）。

用法:
  python mac_branding_patch.py --dry-run
  python mac_branding_patch.py                # 应用
  python mac_branding_patch.py --reverse      # 逐字节还原
  python mac_branding_patch.py --root <SRC>   # CI 里对 ephemeral 源码树打补丁

行尾保真：按原文件 EOL 写回；幂等；reverse 与 apply 可逐字节往返。
"""
import argparse
import hashlib
import io
import json
import os
import shutil
import sys

WORKSPACE = r"D:\Users\Mr.AJ\Desktop\VSDJ Pro"
DEFAULT_SRC = os.path.join(WORKSPACE, "01-VSDJ-PRO", "MIXXX", "vsdj-2.7-port")
BACKUP = os.path.join(WORKSPACE, "backups", "mac_branding_pre")

# (label, old, new) —— 全部按 LF 归一化后匹配，写回时还原原 EOL
PATCHES = {
    "CMakeLists.txt": [
        (
            "bundle_name",
            "    MACOS_BUNDLE_NAME\n    Mixxx\n",
            "    MACOS_BUNDLE_NAME\n    VSDJPro\n",
        ),
        (
            "bundle_id",
            "    MACOS_BUNDLE_IDENTIFIER\n    org.mixxx.mixxx\n",
            "    MACOS_BUNDLE_IDENTIFIER\n    pro.vsdj.VSDJPro\n",
        ),
    ],
    "packaging/macos/Info.plist.in": [
        (
            "cfbundle_name",
            "    <key>CFBundleName</key>\n    <string>@MACOS_BUNDLE_NAME@</string>",
            "    <key>CFBundleName</key>\n    <string>VSDJ Pro</string>",
        ),
        (
            "cfbundle_display_name",
            "    <key>CFBundleDisplayName</key>\n    <string>@MACOS_BUNDLE_NAME@</string>",
            "    <key>CFBundleDisplayName</key>\n    <string>VSDJ Pro</string>",
        ),
        (
            "microphone_prompt",
            "<string>Mixxx requires microphone access for microphone and vinyl input.</string>",
            "<string>VSDJ Pro requires microphone access for microphone and vinyl input.</string>",
        ),
    ],
    "packaging/CPackConfig.cmake": [
        (
            "dmg_volume_name",
            '  set(CPACK_PACKAGE_ICON "mixxx-512.png")\nendif()\n',
            '  set(CPACK_PACKAGE_ICON "mixxx-512.png")\nendif()\n'
            "\n"
            "# M9-MAC-BRAND-01: DragNDrop(DMG) only. No effect on NSIS/DEB/AppImage.\n"
            'if(CPACK_GENERATOR STREQUAL "DragNDrop")\n'
            '  set(CPACK_DMG_VOLUME_NAME "VSDJ Pro")\n'
            "endif()\n",
        ),
    ],
}


def rb(path):
    with open(path, "rb") as f:
        return f.read()


def norm(raw):
    return raw.decode("utf-8").replace("\r\n", "\n")


def eol_of(raw):
    return "CRLF" if b"\r\n" in raw else "LF"


def denorm(text, eol):
    return text.replace("\n", "\r\n").encode("utf-8") if eol == "CRLF" else text.encode("utf-8")


def sha(path):
    return hashlib.sha256(rb(path)).hexdigest()


def backup(src):
    # CI(macOS) 上没有 Windows 工作区路径；ephemeral 源码树不需要回滚点
    if not os.path.isdir(WORKSPACE):
        return {}
    os.makedirs(BACKUP, exist_ok=True)
    index = {}
    for rel in PATCHES:
        p = os.path.join(src, *rel.split("/"))
        q = os.path.join(BACKUP, *rel.split("/"))
        os.makedirs(os.path.dirname(q), exist_ok=True)
        if not os.path.isfile(q):
            shutil.copy2(p, q)
        index[rel] = sha(p)
    with io.open(os.path.join(BACKUP, "baseline_sha256.json"), "w", encoding="utf-8") as f:
        json.dump(index, f, indent=2)
    return index


def run(src, reverse=False, dry=False, do_backup=True):
    if do_backup and not dry and not reverse:
        backup(src)
    pending = []
    for rel, edits in PATCHES.items():
        p = os.path.join(src, *rel.split("/"))
        if not os.path.isfile(p):
            raise SystemExit("missing file: " + p)
        raw = rb(p)
        text = norm(raw)
        eol = eol_of(raw)
        for label, old, new in edits:
            src_txt, dst_txt = (new, old) if reverse else (old, new)
            # 插入型补丁的 old 是 new 的前缀，打完后 old 仍出现一次，
            # 必须靠「整体目标态」判断幂等，不能只看 old 计数。
            if reverse:
                at_target = text.count(old) == 1 and text.count(new) == 0
            else:
                expect_old = 1 if new.startswith(old) else 0
                at_target = text.count(new) == 1 and text.count(old) == expect_old
            if at_target:
                print("  SKIP (already at target) %s :: %s" % (rel, label))
                continue
            cnt = text.count(src_txt)
            if cnt != 1:
                raise SystemExit(
                    "anchor not unique: %s :: %s (count=%d)" % (rel, label, cnt)
                )
            text = text.replace(src_txt, dst_txt, 1)
            print("  %s %s :: %s" % ("REVERSE" if reverse else "PATCH", rel, label))
        pending.append((rel, text, eol))
    if dry:
        print("DRY-RUN: %d files would be written" % len(pending))
        return 0
    for rel, text, eol in pending:
        p = os.path.join(src, *rel.split("/"))
        with open(p, "wb") as f:
            f.write(denorm(text, eol))
        print("  WRITE %s (%s)" % (rel, eol))
    return 0


def verify(src):
    print("VERIFY " + src)
    ok = True
    for rel, edits in PATCHES.items():
        text = norm(rb(os.path.join(src, *rel.split("/"))))
        for label, old, new in edits:
            # 插入型补丁（new 以 old 开头）时，old 仍作为 new 的前缀出现一次
            expect_old = 1 if new.startswith(old) else 0
            if text.count(new) != 1 or text.count(old) != expect_old:
                print("  FAIL %s :: %s (new=%d old=%d expect_old=%d)" % (
                    rel, label, text.count(new), text.count(old), expect_old))
                ok = False
    # 红线：最低系统版本、可执行名、GPL 署名保持原样
    plist = norm(rb(os.path.join(src, "packaging", "macos", "Info.plist.in")))
    cm = norm(rb(os.path.join(src, "CMakeLists.txt")))
    checks = [
        ("LSMinimumSystemVersion 仍取 deployment target", "<string>@CMAKE_OSX_DEPLOYMENT_TARGET@</string>" in plist),
        ("deployment target 仍 11.0（未降 10）", cm.count("        11.0\n") >= 2),
        ("CFBundleExecutable 仍随 MACOS_BUNDLE_NAME", "<string>@MACOS_BUNDLE_NAME@</string>" in plist),
        ("GPL 署名保留", "Mixxx Development Team" in plist),
        ("CPACK_PACKAGE_NAME 仍 VSDJ Pro", 'set(CPACK_PACKAGE_NAME "VSDJ Pro")' in cm),
        ("DMG 卷名块只作用于 DragNDrop", 'if(CPACK_GENERATOR STREQUAL "DragNDrop")' in norm(rb(os.path.join(src, "packaging", "CPackConfig.cmake")))),
    ]
    for name, passed in checks:
        print("  %s %s" % ("PASS" if passed else "FAIL", name))
        ok &= passed
    print("RESULT " + ("PASS" if ok else "FAIL"))
    return 0 if ok else 1


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=DEFAULT_SRC)
    ap.add_argument("--dry-run", action="store_true")
    ap.add_argument("--reverse", action="store_true")
    ap.add_argument("--verify", action="store_true")
    a = ap.parse_args()
    src = os.path.abspath(a.root)
    if a.verify:
        return verify(src)
    return run(src, reverse=a.reverse, dry=a.dry_run)


if __name__ == "__main__":
    sys.exit(main())
