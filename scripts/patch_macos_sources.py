#!/usr/bin/env python3
"""M9-MAC-LOCAL-01 - standalone version of the macOS platform overlay.

The CI workflow (build-macos.yml, step "Patch platform-specific sources for
macOS") carries the macOS implementations of machinecode.cpp / rsaverify.cpp
as inline base64. That is fine for a runner but impossible to reuse on a local
Mac. This script makes the exact same overlay available as plain files:

    python3 patch_macos_sources.py --root /path/to/vsdj-2.7-port
    python3 patch_macos_sources.py --root ... --verify
    python3 patch_macos_sources.py --root ... --reverse

Byte-for-byte equivalence with the workflow is checked by
verify_local_mac_kit.py (it decodes the workflow base64 and compares it to
the files in macos_overlay/).

SAFETY
  * Never point --root at the Windows source tree (01-VSDJ-PRO/...); the
    script refuses paths containing "01-VSDJ-PRO" outright.
  * Only three files are touched. Originals are backed up before the first
    apply, and --reverse restores them byte-for-byte.
  * No signing, no upload, no network access, no release action.
"""
from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
OVERLAY = HERE / "macos_overlay"
MARKER = b"# VSDJ Pro macOS CI compat: Apple frameworks used by RsaVerify."

FILES = (
    "src/vsdj/machinecode.cpp",
    "src/vsdj/rsaverify.cpp",
)
CMAKE = "CMakeLists.txt"
BACKUP_DIRNAME = ".vsdj_macos_orig"


def rb(p: Path) -> bytes:
    return p.read_bytes()


def sha(b: bytes) -> str:
    return hashlib.sha256(b).hexdigest()


def die(msg: str) -> int:
    print("ERROR: " + msg, file=sys.stderr)
    return 1


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", required=True, help="path to the macOS source COPY")
    ap.add_argument("--verify", action="store_true")
    ap.add_argument("--reverse", action="store_true")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    root = Path(args.root).resolve()
    if not root.is_dir():
        return die("source tree not found: %s" % root)
    if "01-VSDJ-PRO" in str(root):
        return die("refusing to patch the Windows source tree; use a COPY on the Mac")
    if not (root / CMAKE).is_file():
        return die("CMakeLists.txt missing under --root")

    need = [OVERLAY / "machinecode.cpp", OVERLAY / "rsaverify.cpp",
            OVERLAY / "CMakeLists.append.txt"]
    for p in need:
        if not p.is_file():
            return die("overlay file missing: %s" % p)

    backup = root / BACKUP_DIRNAME
    mc, rv, append = (rb(need[0]), rb(need[1]), rb(need[2]))
    if MARKER not in append:
        return die("overlay CMake append block is missing the expected marker")

    # ---------- verify ----------
    if args.verify:
        ok = True
        for rel, want in zip(FILES, (mc, rv)):
            got = rb(root / rel)
            good = got == want
            print("  %s %s (sha %s)" % ("OK  " if good else "FAIL", rel, sha(got)[:16]))
            ok &= good
            if b"windows.h" in got:
                print("  FAIL %s still contains windows.h" % rel)
                ok = False
        cmake = rb(root / CMAKE)
        cnt = cmake.count(MARKER)
        print("  %s CMakeLists marker count = %d (expect 1)" %
              ("OK  " if cnt == 1 else "FAIL", cnt))
        ok &= cnt == 1
        print("  %s Apple framework link line" %
              ("OK  " if b"framework Security" in cmake else "FAIL"))
        ok &= b"framework Security" in cmake
        print("RESULT %s" % ("PASS" if ok else "FAIL"))
        return 0 if ok else 1

    # ---------- reverse ----------
    if args.reverse:
        if not backup.is_dir():
            return die("no backup at %s - nothing to restore" % backup)
        targets = FILES + (CMAKE,)
        for rel in targets:
            src = backup / rel
            if not src.is_file():
                return die("backup file missing: %s" % rel)
        print("would restore:" if args.dry_run else "restoring:")
        for rel in targets:
            print("  " + rel)
        if args.dry_run:
            return 0
        for rel in targets:
            dst = root / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(backup / rel, dst)
        print("RESULT REVERSED (backup kept at %s)" % backup)
        return 0

    # ---------- apply ----------
    cmake_now = rb(root / CMAKE)
    if cmake_now.count(MARKER) > 1:
        return die("CMakeLists.txt has the compat marker more than once")
    already = (rb(root / FILES[0]) == mc and rb(root / FILES[1]) == rv
               and cmake_now.count(MARKER) == 1)
    if already:
        print("SKIP - already at target state (idempotent)")
        return 0

    print("would patch:" if args.dry_run else "patching:")
    for rel in FILES:
        print("  overlay -> %s" % rel)
    if MARKER not in cmake_now:
        print("  append -> %s" % CMAKE)
    else:
        print("  skip append -> %s (marker already present)" % CMAKE)
    if args.dry_run:
        return 0

    for rel in FILES:
        b = backup / rel
        b.parent.mkdir(parents=True, exist_ok=True)
        if not b.is_file():
            shutil.copy2(root / rel, b)
    bc = backup / CMAKE
    bc.parent.mkdir(parents=True, exist_ok=True)
    if not bc.is_file():
        shutil.copy2(root / CMAKE, bc)

    for rel, data in zip(FILES, (mc, rv)):
        (root / rel).write_bytes(data)
    if MARKER not in cmake_now:
        with (root / CMAKE).open("ab") as f:
            f.write(append)

    # post-conditions, same as the CI step
    for rel in FILES:
        if b"windows.h" in rb(root / rel):
            return die("Windows header still present after patch: %s" % rel)
    if b"framework Security" not in rb(root / CMAKE):
        return die("framework link line missing after patch")
    print("RESULT PASS - overlay applied. Backup: %s" % backup)
    return 0


if __name__ == "__main__":
    sys.exit(main())
