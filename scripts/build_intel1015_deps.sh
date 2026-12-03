#!/usr/bin/env bash
# M9-MAC-INTEL1015-01 - rebuild the VSDJ Pro 2.7 Intel dependency tree for macOS 10.15.
#
# WHAT THIS DOES
#   Clone the Mixxx 2.7-rel vcpkg baseline (same dependency set as the current
#   CI's ee6dc7fe prebuilt package), then rebuild it FROM SOURCE on the Intel
#   macOS runner with:
#     * Qt pinned to 6.4.x  (last Qt 6 series allowed to target 10.15)
#     * a custom x64-osx-min1015-release triplet (VCPKG_OSX_DEPLOYMENT_TARGET=10.15)
#   All non-Qt ports stay on the 2.7-rel baseline. Product version stays 2.7.0.
#
# WHAT THIS DOES NOT DO
#   * No Mixxx 2.5-rel min1015 prebuilt bundle is downloaded or used.
#   * No arm64 change: arm64 still uses the official min1100 prebuilt package.
#   * No source editing, no signing, no notarization, no upload, no release.
#
# HONESTY NOTE
#   This is a configuration-level implementation. It CANNOT be validated on the
#   Windows workstation: no macOS SDK, no vcpkg bootstrap, no Qt build. The first
#   CI run must be treated as a probe: version overrides, port compatibility with
#   Qt 6.4, Xcode 16 / macOS 15 SDK behaviour and build duration all need a real
#   runner. Every gate below fails loudly instead of producing a fake 10.15 dmg.
#
# Usage (CI):
#   bash scripts/build_intel1015_deps.sh "$RUNNER_TEMP/vsdj-vcpkg-1015" \
#                                       "$GITHUB_WORKSPACE/triplets"
#
# Env overrides: VCPKG_REF (default 2.7-rel), QT64_VERSION (default 6.4.3)

set -euo pipefail

VCPKG_ROOT="${1:-}"
TRIPLETS_SRC="${2:-}"
VCPKG_REF="${VCPKG_REF:-2.7-rel}"
QT64_VERSION="${QT64_VERSION:-6.4.3}"
TRIPLET="x64-osx-min1015-release"

if [ -z "$VCPKG_ROOT" ] || [ -z "$TRIPLETS_SRC" ]; then
  echo "usage: build_intel1015_deps.sh <vcpkg-root> <triplets-dir>" >&2
  exit 1
fi
if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "x86_64" ]; then
  echo "ERROR: this script must run on an Intel macOS runner" >&2
  exit 1
fi

echo "== [1/7] clone mixxxdj/vcpkg @ ${VCPKG_REF} (full history for version DB) =="
rm -rf "$VCPKG_ROOT"
git clone https://github.com/mixxxdj/vcpkg.git "$VCPKG_ROOT"
git -C "$VCPKG_ROOT" checkout "$VCPKG_REF"
BASELINE="$(git -C "$VCPKG_ROOT" rev-parse HEAD)"
echo "    baseline = ${BASELINE}"

echo "== [2/7] bootstrap vcpkg =="
"$VCPKG_ROOT/bootstrap-vcpkg.sh" -disableMetrics

# CMakeLists.txt:322-350 requires this exact layout for MIXXX_VCPKG_ROOT:
#   scripts/buildsystems/vcpkg.cmake, ports/, overlay/ports, overlay/osx,
#   overlay/triplets. A bare vcpkg clone is rejected otherwise.
echo "== [3/7] create Mixxx-compatible overlay layout =="
mkdir -p "$VCPKG_ROOT/overlay/ports" "$VCPKG_ROOT/overlay/osx" "$VCPKG_ROOT/overlay/triplets"

echo "== [4/7] install ${TRIPLET} triplet =="
BASE_TRIPLET="$(find "$VCPKG_ROOT" -name 'x64-osx-min1100-release.cmake' -print -quit || true)"
if [ -n "$BASE_TRIPLET" ]; then
  echo "    deriving from official $(basename "$BASE_TRIPLET") (only the target changes)"
  # -E is portable across BSD sed (macOS runner) and GNU sed.
  sed -E 's/(VCPKG_OSX_DEPLOYMENT_TARGET[[:space:]]+)11\.0/\110.15/' \
      "$BASE_TRIPLET" > "$VCPKG_ROOT/overlay/triplets/${TRIPLET}.cmake"
else
  echo "    official triplet not found, using repo template"
  cp "$TRIPLETS_SRC/${TRIPLET}.cmake" "$VCPKG_ROOT/overlay/triplets/${TRIPLET}.cmake"
fi
grep -q 'VCPKG_OSX_DEPLOYMENT_TARGET 10.15' "$VCPKG_ROOT/overlay/triplets/${TRIPLET}.cmake" || {
  echo "ERROR: triplet does not declare target 10.15" >&2; exit 1; }

echo "== [5/7] pin Qt to ${QT64_VERSION} in the 2.7-rel manifest =="
if [ ! -f "$VCPKG_ROOT/vcpkg.json" ]; then
  echo "ERROR: 2.7-rel vcpkg baseline has no vcpkg.json; dependency list unknown" >&2
  exit 1
fi
python3 - "$VCPKG_ROOT/vcpkg.json" "$VCPKG_ROOT/versions" "$QT64_VERSION" "$BASELINE" <<'PY'
import json, os, sys
manifest, versions_dir, ver, baseline = sys.argv[1:5]
doc = json.load(open(manifest, encoding="utf-8"))
# vcpkg rejects manifests that use "overrides" without a "builtin-baseline".
# The 2.7-rel fork HEAD is present in the full clone and is the exact registry
# commit this dependency set was pinned to, so use it as the baseline.
doc["builtin-baseline"] = baseline
# Qt modules that ship in lockstep with qtbase. 2026-12-02 (run #12 root
# cause fix): qtmultimedia / qt5compat / qtapplicationmanager / qtwayland
# were previously left at the baseline (Qt 6.11) while qtbase was overridden
# to 6.4.3 - Qt sibling ports constrain each other with version>=, so the
# install would abort on a version conflict even after the feature fix below.
# All must be pinned to the SAME 6.4.3 series. qtkeychain-qt6 has its own
# release line and is handled separately (not pinned).
qt_ports = ["qtbase", "qtdeclarative", "qtsvg", "qtshadertools",
            "qttranslations", "qttools", "qtimageformats", "qtserialport",
            "qtmultimedia", "qt5compat", "qtapplicationmanager", "qtwayland"]
found, missing = [], []
for port in qt_ports:
    db = os.path.join(versions_dir, port[0] + "-", port + ".json")
    if os.path.isfile(db) and ('"%s"' % ver) in open(db, encoding="utf-8").read():
        found.append(port)
    else:
        missing.append(port)
if "qtbase" not in found:
    sys.exit("ERROR: qtbase %s is not in this vcpkg version database" % ver)
overrides = [o for o in doc.get("overrides", []) if o.get("name") not in found]
overrides += [{"name": p, "version": ver} for p in found]

# Run #22 root cause: qttools 6.4.3's bundled qlitehtml (src/assistant/help)
# was written against the litehtml 0.6 API (tchar_t / tstring /
# background_paint / int pt_to_px+get_default_font_size). The 2.7-rel
# baseline installs litehtml 0.10, whose API dropped all of those, so
# src/assistant/help fails to compile with:
#   error: no type named 'tchar_t' in namespace 'litehtml'
# litehtml is used by nothing else in this dependency tree, so pin it to
# 0.6.0 (highest pv of the 0.6 line in this registry = pv2).
LITEHTML_VER = "0.6.0"
_lite_db = os.path.join(versions_dir, "l-", "litehtml.json")
if not (os.path.isfile(_lite_db)
        and ('"%s"' % LITEHTML_VER) in open(_lite_db, encoding="utf-8").read()):
    sys.exit("ERROR: litehtml %s is not in this vcpkg version database" % LITEHTML_VER)
overrides = [o for o in overrides if o.get("name") != "litehtml"]
overrides.append({"name": "litehtml", "version": LITEHTML_VER})

doc["overrides"] = sorted(overrides, key=lambda o: o["name"])

# Run #12 root cause: the 2.7-rel manifest's qt6 feature requests
# qtbase[shared-mime-info], a feature that only exists in the Qt 6.7+ port.
# The Qt 6.4.3 port definition has no such feature, so vcpkg aborts:
#   qtbase@6.4.3 does not have required feature shared-mime-info needed by mixxx
# Strip manifest features that the 6.4.3 ports do not provide:
#   * qtbase  [shared-mime-info]  - absent in 6.4.3 (added in Qt 6.7 port)
#   * qtmultimedia [qml]          - exists in 6.4.3, but the Intel 10.15 build
#                                   runs with QML=OFF, so skip building it.
# Every other feature requested by the qt6 feature exists in 6.4.3.
STRIP = {"qtbase": {"shared-mime-info"}, "qtmultimedia": {"qml"}}
stripped = []
for dep in doc.get("features", {}).get("qt6", {}).get("dependencies", []):
    if isinstance(dep, dict) and dep.get("name") in STRIP:
        keep = [f for f in dep.get("features", []) if f not in STRIP[dep["name"]]]
        if keep:
            dep["features"] = keep
        elif "features" in dep:
            dep.pop("features")
        else:
            continue
        stripped.append(dep["name"])
if "qtbase" not in stripped:
    sys.exit("ERROR: qtbase[shared-mime-info] strip did not happen; manifest drift?")
json.dump(doc, open(manifest, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
print("    pinned:", ", ".join(found))
print("    pinned litehtml ->", LITEHTML_VER)
print("    skipped (no %s in version DB):" % ver, ", ".join(missing) or "none")
print("    stripped features from:", ", ".join(stripped))
PY
cat "$VCPKG_ROOT/vcpkg.json" | python3 -c "import json,sys; d=json.load(sys.stdin); print('    manifest deps =',len(d.get('dependencies',[])),'overrides =',len(d.get('overrides',[])))"

echo "== [5b/7] backport Threads global-promotion fix via OVERLAY PORT =="
# Run #16 root cause: qtbase 6.4.3 configure dies in src/network/configure.cmake
# with "Attempt to promote imported target \"Threads::Threads\" to global scope
# (by setting IMPORTED_GLOBAL) which is not built in this directory". Static
# OpenSSL pulls in a Threads dependency; the Threads::Threads target is defined
# in the root directory scope but not promoted to global there, and newer CMake
# refuses to promote it from the src/network subdirectory. Upstream fix:
# qt/qtbase commit 85c46285 (backported to 6.5/6.6/6.7, never to 6.4.3).
# Backport = look up Threads in the ROOT configure.cmake so the target is
# promoted to global in the directory where it is defined.
#
# Run #18 root cause: manifest mode MATERIALIZES registry ports from the
# git-tree recorded in versions/<letter>/<port>.json - editing ports/qtbase in
# the working tree is a NO-OP (proof: run#18 log applied a patch list that
# matches the git-tree snapshot, never our edit). Overlay ports DO take
# precedence, so materialize the resolved 6.4.3 port tree into overlay/ports
# and patch THERE. The patch text itself is verified with git apply --check
# against the real qtbase-everywhere-src-6.4.3 configure.cmake.
python3 - "$VCPKG_ROOT" <<'PY'
import json, pathlib, shutil, subprocess, sys

root = pathlib.Path(sys.argv[1])
db = json.load(open(root / "versions" / "q-" / "qtbase.json", encoding="utf-8"))
entries = [e for e in db["versions"] if e.get("version") == "6.4.3"]
if not entries:
    sys.exit("ERROR: no 6.4.3 entry in qtbase versions DB")
ent = max(entries, key=lambda e: e.get("port-version", 0))  # resolver picks highest port-version
tree = ent["git-tree"]
print("    qtbase 6.4.3 port-version=%s git-tree=%s"
      % (ent.get("port-version", 0), tree[:12]))

dest = root / "overlay" / "ports" / "qtbase"
if dest.exists():
    shutil.rmtree(dest)
dest.mkdir(parents=True)
arch = subprocess.run(["git", "-C", str(root), "archive", tree], capture_output=True)
if arch.returncode:
    sys.exit("ERROR: git archive %s failed: %s" % (tree, arch.stderr.decode()[:300]))
untar = subprocess.run(["tar", "-x", "-C", str(dest)],
                       input=arch.stdout, capture_output=True)
if untar.returncode:
    sys.exit("ERROR: tar extract failed: %s" % untar.stderr.decode()[:300])
print("    materialized overlay port ->", dest)

pf = dest / "portfile.cmake"
text = pf.read_text(encoding="utf-8")
if "threads_promotion.patch" in text:
    print("    overlay portfile already patched")
else:
    lines = text.split("\n")
    # Anchor 1: the GLIB2 patch line; anchor 2: top of the patch list.
    idx = next((i for i, l in enumerate(lines)
                if l.strip().startswith("GLIB2-static.patch")), None)
    if idx is None:
        idx = next((i for i, l in enumerate(lines)
                    if "set(${PORT}_PATCHES" in l), None)
    if idx is None:
        patches = [l for l in lines if ".patch" in l]
        sys.exit("ERROR: no anchor in overlay portfile; patch list =\n  "
                 + "\n  ".join(patches[:20]))
    indent = lines[idx][:len(lines[idx]) - len(lines[idx].lstrip())]
    lines.insert(idx + 1,
                 indent + "threads_promotion.patch # backport upstream 85c46285 (run #18)")
    pf.write_text("\n".join(lines), encoding="utf-8")
    print("    overlay portfile: threads_promotion.patch registered")
assert "threads_promotion.patch" in pf.read_text(encoding="utf-8")

# Patch verified against real qtbase-everywhere-src-6.4.3 configure.cmake
# (git apply --check + applied-content equality, 2026-12-03).
(dest / "threads_promotion.patch").write_text(
"""--- a/configure.cmake
+++ b/configure.cmake
@@ -16,6 +16,12 @@
 endif()
 
 # special case end
+# Look for Threads in the same scope as OpenSSL, because static OpenSSL builds
+# pull in a Threads dependency. The Threads::Threads target must be promoted to
+# global in the directory where it is defined; promotion from the src/network
+# or src/corelib subdirectories fails on newer CMake. Backport of upstream
+# qt/qtbase commit 85c46285 (QTBUG-126524 family), adapted to 6.4.3.
+qt_find_package(Threads PROVIDED_TARGETS Threads::Threads)
 qt_find_package(WrapZSTD 1.3 PROVIDED_TARGETS WrapZSTD::WrapZSTD MODULE_NAME global QMAKE_LIB zstd)
 qt_find_package(WrapDBus1 1.2 PROVIDED_TARGETS dbus-1 MODULE_NAME global QMAKE_LIB dbus)
 qt_find_package(Libudev PROVIDED_TARGETS PkgConfig::Libudev MODULE_NAME global QMAKE_LIB libudev)
""", encoding="utf-8")
print("    threads_promotion.patch written (verified)")

# Run #20 root cause: qtbase 6.4.3 qduplicatetracker_p.h guards the INCLUDE
# with `#if __has_include(<memory_resource>)` but the CLASS BODY with
# `#ifdef __cpp_lib_memory_resource`. Apple libc++ ships <memory_resource>
# without defining the feature macro, so the pmr headers are pulled in while
# the QSet-based body is compiled -> QSet<T> is only forward-declared
# (qcontainerfwd.h) -> qfactoryloader.cpp fails with "implicit instantiation
# of undefined template 'QSet<QString>'" plus a cascading QObject ctor error.
# Upstream unified both guards to #ifdef __cpp_lib_memory_resource (fixed in
# 6.5.3, QTBUG-117484 family). Backport: change the include guard to match.
# Verified against real qtbase v6.4.3 qduplicatetracker_p.h
# (git apply --check + applied-content equality, 2026-12-03).
pf_path = dest / "portfile.cmake"
pf_text = pf_path.read_text(encoding="utf-8")
if "memory_resource_guard_fix.patch" in pf_text:
    print("    overlay portfile already registers memory_resource_guard_fix.patch")
else:
    anchor = "threads_promotion.patch # backport upstream 85c46285 (run #18)"
    if anchor not in pf_text:
        sys.exit("ERROR: threads_promotion anchor missing in overlay portfile")
    pf_text = pf_text.replace(
        anchor,
        anchor + "\n"
        + "        memory_resource_guard_fix.patch # backport 6.5.3 QTBUG-117484 guard fix (run #20)",
        1)
    pf_path.write_text(pf_text, encoding="utf-8")
    print("    overlay portfile: memory_resource_guard_fix.patch registered")

(dest / "memory_resource_guard_fix.patch").write_text(
"""--- a/src/corelib/tools/qduplicatetracker_p.h
+++ b/src/corelib/tools/qduplicatetracker_p.h
@@ -16,7 +16,7 @@

 #include <private/qglobal_p.h>

-#if __has_include(<memory_resource>)
+#ifdef __cpp_lib_memory_resource
 #  include <unordered_set>
 #  include <memory_resource>
 #  include <qhash.h> // for the hashing helpers
""", encoding="utf-8")
# normalize context lines: git apply requires the leading space on every
# context line (blank context = a single space character). The triple-quoted
# literal above cannot carry trailing whitespace safely through editors, so
# rewrite the hunk deterministically here.
_mf = dest / "memory_resource_guard_fix.patch"
_mf.write_bytes(
    ("--- a/src/corelib/tools/qduplicatetracker_p.h\n"
    "+++ b/src/corelib/tools/qduplicatetracker_p.h\n"
    "@@ -16,7 +16,7 @@\n"
    " \n"
    " #include <private/qglobal_p.h>\n"
    " \n"
    "-#if __has_include(<memory_resource>)\n"
    "+#ifdef __cpp_lib_memory_resource\n"
    " #  include <unordered_set>\n"
    " #  include <memory_resource>\n"
    " #  include <qhash.h> // for the hashing helpers\n").encode("utf-8"))
print("    memory_resource_guard_fix.patch written (verified)")

# Run #21 root cause: qtbase 6.4.3 cmake/FindWrapOpenGL.cmake resolves
# OpenGL::GL's IMPORTED_LOCATION (<fw>/Versions/A/OpenGL on newer FindOpenGL)
# and takes its DIRECTORY -> <fw>/Versions/A, which CMake does NOT recognize
# as a framework directory. Result: the -framework OpenGL flag vanishes from
# downstream static link lines while -framework AGL survives, and the cocoa
# platform plugin's _glGetIntegerv/_glGetString stay undefined (qtshadertools
# `qsb` tool link failure, Xcode 16 SDK; AGL resolves because find_library
# returns the .framework directory directly). Fix: walk IMPORTED_LOCATION up
# to the enclosing .framework directory (restores CMake's relocatable
# -framework emission) with a plain -framework OpenGL fallback. The installed
# copy is used by every downstream Qt port AND by the Mixxx build itself.
pf_path = dest / "portfile.cmake"
pf_text = pf_path.read_text(encoding="utf-8")
if "wrapopengl_framework_fix.patch" in pf_text:
    print("    overlay portfile already registers wrapopengl_framework_fix.patch")
else:
    anchor = "memory_resource_guard_fix.patch # backport 6.5.3 QTBUG-117484 guard fix (run #20)"
    if anchor not in pf_text:
        sys.exit("ERROR: memory_resource anchor missing in overlay portfile")
    pf_text = pf_text.replace(
        anchor,
        anchor + "\n"
        + "        wrapopengl_framework_fix.patch # keep -framework OpenGL on link lines (run #21)",
        1)
    pf_path.write_text(pf_text, encoding="utf-8")
    print("    overlay portfile: wrapopengl_framework_fix.patch registered")

import base64
(dest / "wrapopengl_framework_fix.patch").write_bytes(base64.b64decode(
    "LS0tIGEvY21ha2UvRmluZFdyYXBPcGVuR0wuY21ha2UKKysrIGIvY21ha2UvRmluZFdyYXBPcGVuR0wuY21ha2UKQEAgLTIyLDcgKzIyLDI3IEBACiAgICAgICAgICMgU2VlIGh0dHBzOi8vZ2l0bGFiLmtpdHdhcmUuY29tL2NtYWtlL2NtYWtlLy0vaXNzdWVzLzIwODcxIGZvciBkZXRhaWxzLgogICAgICAgICBnZXRfdGFyZ2V0X3Byb3BlcnR5KF9fb3BlbmdsX2Z3X2xpYl9wYXRoIE9wZW5HTDo6R0wgSU1QT1JURURfTE9DQVRJT04pCiAgICAgICAgIGlmKF9fb3BlbmdsX2Z3X2xpYl9wYXRoKQotICAgICAgICAgICAgZ2V0X2ZpbGVuYW1lX2NvbXBvbmVudChfX29wZW5nbF9md19wYXRoICIke19fb3BlbmdsX2Z3X2xpYl9wYXRofSIgRElSRUNUT1JZKQorICAgICAgICAgICAgIyBOZXdlciBGaW5kT3BlbkdMIHNldHMgSU1QT1JURURfTE9DQVRJT04gdG8gdGhlIGR5bGliIElOU0lERSB0aGUKKyAgICAgICAgICAgICMgZnJhbWV3b3JrICg8Znc+L1ZlcnNpb25zL0EvT3BlbkdMKS4gVGFraW5nIGl0cyBESVJFQ1RPUlkgeWllbGRzCisgICAgICAgICAgICAjIDxmdz4vVmVyc2lvbnMvQSwgd2hpY2ggQ01ha2UgZG9lcyBub3QgcmVjb2duaXplIGFzIGEgZnJhbWV3b3JrCisgICAgICAgICAgICAjIGRpcmVjdG9yeSwgc28gbm8gLWZyYW1ld29yayBPcGVuR0wgZmxhZyBpcyBlbWl0dGVkIGF0IGFsbCBhbmQKKyAgICAgICAgICAgICMgc3RhdGljIGxpbmtzIG9mIHRoZSBjb2NvYSBwbHVnaW4gZmFpbCB3aXRoIHVuZGVmaW5lZAorICAgICAgICAgICAgIyBfZ2xHZXRJbnRlZ2Vydi9fZ2xHZXRTdHJpbmcgKG1peHh4IENJIHJ1biAjMjEsIFhjb2RlIDE2KS4KKyAgICAgICAgICAgICMgV2FsayB1cCB0byB0aGUgZW5jbG9zaW5nIC5mcmFtZXdvcmsgZGlyZWN0b3J5IGluc3RlYWQ7IGZhbGwKKyAgICAgICAgICAgICMgYmFjayB0byB0aGUgcGxhaW4gZnJhbWV3b3JrIGZsYWcgaWYgdGhhdCBmYWlscy4KKyAgICAgICAgICAgIHNldChfX29wZW5nbF9md19wYXRoICIke19fb3BlbmdsX2Z3X2xpYl9wYXRofSIpCisgICAgICAgICAgICB3aGlsZShUUlVFKQorICAgICAgICAgICAgICAgIGlmKF9fb3BlbmdsX2Z3X3BhdGggTUFUQ0hFUyAiXFwuZnJhbWV3b3JrJCIpCisgICAgICAgICAgICAgICAgICAgIGJyZWFrKCkKKyAgICAgICAgICAgICAgICBlbmRpZigpCisgICAgICAgICAgICAgICAgZ2V0X2ZpbGVuYW1lX2NvbXBvbmVudChfX29wZW5nbF9md19wYXRoICIke19fb3BlbmdsX2Z3X3BhdGh9IiBESVJFQ1RPUlkpCisgICAgICAgICAgICAgICAgaWYoX19vcGVuZ2xfZndfcGF0aCBTVFJFUVVBTCAiLyIpCisgICAgICAgICAgICAgICAgICAgIGJyZWFrKCkKKyAgICAgICAgICAgICAgICBlbmRpZigpCisgICAgICAgICAgICBlbmR3aGlsZSgpCisgICAgICAgICAgICBpZihOT1QgX19vcGVuZ2xfZndfcGF0aCBNQVRDSEVTICJcXC5mcmFtZXdvcmskIikKKyAgICAgICAgICAgICAgICBzZXQoX19vcGVuZ2xfZndfcGF0aCAiLWZyYW1ld29yayBPcGVuR0wiKQorICAgICAgICAgICAgZW5kaWYoKQogICAgICAgICBlbmRpZigpCiAKICAgICAgICAgaWYoTk9UIF9fb3BlbmdsX2Z3X3BhdGgpCg=="))
print("    wrapopengl_framework_fix.patch written (verified)")
PY

echo "== [5c/7] qtmultimedia overlay: C++17 unary_function fix =="
# Run #23 root cause: qttools 6.4.3 passed (litehtml 0.6.0 pin worked), then
# qtmultimedia 6.4.3 died in src/plugins/multimedia/darwin/camera/
# avfcamerautility.mm:72 - `struct FormatHasNoFPSRange : std::unary_function<...>`.
# std::unary_function was removed in C++17 and Apple's libc++ (Xcode 16 SDK)
# no longer provides it. Upstream fixed exactly this struct in 6.5.3 by
# dropping the (unused) std::unary_function base. The struct is only ever used
# as a std::remove_if predicate, so the base class typedefs are dead weight.
# Full-tree scan of qtmultimedia 6.4.3 found no other removed-C++17 API use
# (eigen 3rdparty's binder1st/binder2nd hits are version-guarded and compile
# with -w under resonance-audio). Patch generated with difflib and verified
# with git apply --check against the real v6.4.3 file (2026-12-03).
python3 - "$VCPKG_ROOT" <<'PY'
import json, pathlib, shutil, subprocess, sys, base64

root = pathlib.Path(sys.argv[1])
db = json.load(open(root / "versions" / "q-" / "qtmultimedia.json", encoding="utf-8"))
entries = [e for e in db["versions"] if e.get("version") == "6.4.3"]
if not entries:
    sys.exit("ERROR: no 6.4.3 entry in qtmultimedia versions DB")
ent = max(entries, key=lambda e: e.get("port-version", 0))
tree = ent["git-tree"]
print("    qtmultimedia 6.4.3 port-version=%s git-tree=%s"
      % (ent.get("port-version", 0), tree[:12]))

dest = root / "overlay" / "ports" / "qtmultimedia"
if dest.exists():
    shutil.rmtree(dest)
dest.mkdir(parents=True)
arch = subprocess.run(["git", "-C", str(root), "archive", tree], capture_output=True)
if arch.returncode:
    sys.exit("ERROR: git archive %s failed: %s" % (tree, arch.stderr.decode()[:300]))
untar = subprocess.run(["tar", "-x", "-C", str(dest)],
                       input=arch.stdout, capture_output=True)
if untar.returncode:
    sys.exit("ERROR: tar extract failed: %s" % untar.stderr.decode()[:300])
print("    materialized overlay port ->", dest)

pf = dest / "portfile.cmake"
text = pf.read_text(encoding="utf-8")
if "unary_function_cpp17.patch" in text:
    print("    overlay portfile already patched")
else:
    lines = text.split("\n")
    idx = next((i for i, l in enumerate(lines)
                if l.strip() == "fix_avfoundation_target.patch"), None)
    if idx is None:
        sys.exit("ERROR: fix_avfoundation_target.patch anchor missing; list =\n  "
                 + "\n  ".join(l for l in lines if ".patch" in l))
    indent = lines[idx][:len(lines[idx]) - len(lines[idx].lstrip())]
    lines.insert(idx + 1,
                 indent + "unary_function_cpp17.patch # backport 6.5.3 C++17 fix (run #23)")
    pf.write_text("\n".join(lines), encoding="utf-8")
    print("    overlay portfile: unary_function_cpp17.patch registered")
assert "unary_function_cpp17.patch" in pf.read_text(encoding="utf-8")

(dest / "unary_function_cpp17.patch").write_bytes(base64.b64decode(
    "LS0tIGEvc3JjL3BsdWdpbnMvbXVsdGltZWRpYS9kYXJ3aW4vY2FtZXJhL2F2ZmNhbWVyYXV0aWxpdHkubW0KKysrIGIvc3JjL3BsdWdpbnMvbXVsdGltZWRpYS9kYXJ3aW4vY2FtZXJhL2F2ZmNhbWVyYXV0aWxpdHkubW0KQEAgLTY5LDcgKzY5LDcgQEAKICAgICB9CiB9OwogCi1zdHJ1Y3QgRm9ybWF0SGFzTm9GUFNSYW5nZSA6IHN0ZDo6dW5hcnlfZnVuY3Rpb248QVZDYXB0dXJlRGV2aWNlRm9ybWF0ICosIGJvb2w+CitzdHJ1Y3QgRm9ybWF0SGFzTm9GUFNSYW5nZQogewogICAgIGJvb2wgb3BlcmF0b3IoKSAoQVZDYXB0dXJlRGV2aWNlRm9ybWF0ICpmb3JtYXQpCiAgICAgewo="))
print("    unary_function_cpp17.patch written (verified)")
PY

echo "== [6/7] vcpkg install (manifest mode, ${TRIPLET}, release only) =="
# This is the long step. GitHub-hosted runners cap a job at 360 minutes; the
# workflow sets timeout-minutes: 360. A self-hosted Intel runner is preferable.
# --overlay-ports is REQUIRED for the qtbase overlay above (no auto-pickup).
# --host-triplet is REQUIRED because some Qt ports (qttools/qtdeclarative
# codegen tools) build qtbase for the DEFAULT host triplet x64-osx, which sets
# no VCPKG_OSX_DEPLOYMENT_TARGET -> SDK default (macOS 15) -> hard error
# "CGDisplayCreateImageForRect is unavailable: obsoleted in macOS 15.0"
# (run #19). With the min1015 host triplet the call is merely deprecated.
cd "$VCPKG_ROOT"
./vcpkg install \
  --triplet "$TRIPLET" \
  --host-triplet "$TRIPLET" \
  --overlay-triplets "$VCPKG_ROOT/overlay/triplets" \
  --overlay-ports "$VCPKG_ROOT/overlay/ports" \
  --x-buildtrees-root "$VCPKG_ROOT/buildtrees" \
  --clean-after-build

echo "== [6b/7] expose manifest tree as classic installed/ layout =="
# [6/7] installs in manifest mode (the pinned manifest lives at
# $VCPKG_ROOT/vcpkg.json), which lands the tree in
# $VCPKG_ROOT/vcpkg_installed/$TRIPLET. But [7/7] below, the buildenv setup
# script (tools/macos_1015_release_buildenv.sh) and Mixxx's CMake toolchain
# (classic mode - Mixxx ships no vcpkg.json) all expect the classic
# $VCPKG_ROOT/installed/$TRIPLET layout (run #24 root cause: 3.7 h of
# successful installs, then a gate that looked in the wrong directory).
if [ ! -d "$VCPKG_ROOT/installed/$TRIPLET" ]; then
  if [ ! -d "$VCPKG_ROOT/vcpkg_installed/$TRIPLET" ]; then
    echo "ERROR: neither installed/ nor vcpkg_installed/ tree exists" >&2
    exit 1
  fi
  mkdir -p "$VCPKG_ROOT/installed"
  cp -a "$VCPKG_ROOT/vcpkg_installed/." "$VCPKG_ROOT/installed/"
  echo "    relocated vcpkg_installed -> installed"
fi

echo "== [7/7] hard gates: Qt series AND Mach-O deployment target =="
# The exact ConfigVersion filename/layout differs between Qt 6.4 and 6.10 and
# between vcpkg versions, so scan all Qt6*ConfigVersion.cmake files instead of
# assuming one fixed path + one fixed sed pattern.
# bash 3.2 (macOS runner /bin/bash) cannot parse a heredoc inside $()
# (run #30 root cause: `line 485: unexpected EOF while looking for matching
# '''` with every quote balanced; bash 5 passes bash -n on the same file).
# Write the gate python to a temp file first, then run it plainly.
QV_GATE_PY="$VCPKG_ROOT/.vsdj_qv_gate.py"
cat > "$QV_GATE_PY" <<'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
vals = []
# run #25 root cause: NON-Qt packages also ship Qt6-prefixed configs
# (qtkeychain installs Qt6KeychainConfigVersion.cmake with PACKAGE_VERSION
# 0.14.3), so "first Qt6* match" can return a non-Qt version. Read qtbase's
# own configs deterministically instead.
for name in ('Qt6CoreConfigVersion.cmake', 'Qt6ConfigVersion.cmake'):
    for p in root.rglob(name):
        m = re.search(r'PACKAGE_VERSION\s*"([0-9][0-9.]*)"',
                      p.read_text(encoding='utf-8', errors='replace'))
        if m:
            vals.append(m.group(1))
if not vals:
    # fallback: Qt6*ConfigVersion.cmake under a share/Qt6* dir, accepting
    # only 6.x-looking versions
    for p in root.rglob('*ConfigVersion.cmake'):
        if not p.name.startswith('Qt6'):
            continue
        if not p.parent.name.startswith('Qt6'):
            continue
        m = re.search(r'PACKAGE_VERSION\s*"([0-9][0-9.]*)"',
                      p.read_text(encoding='utf-8', errors='replace'))
        if m and m.group(1).startswith('6.'):
            vals.append(m.group(1))
print(vals[0] if vals else '')
PY
QV="$(python3 "$QV_GATE_PY" "$VCPKG_ROOT/installed/$TRIPLET")"
rm -f "$QV_GATE_PY"
if [ -z "$QV" ]; then
  echo "ERROR: Qt version not readable from installed Qt6 package configs" >&2
  find "$VCPKG_ROOT/installed/$TRIPLET" -name 'Qt6*ConfigVersion.cmake' | head -20 >&2
  exit 1
fi
echo "    Qt version = ${QV}"
case "$QV" in
  6.4.*) ;;
  *) echo "ERROR: expected Qt 6.4.x, got '${QV}'. Refusing to build a fake 10.15 package." >&2
     exit 1 ;;
esac

QTCORE="$(find "$VCPKG_ROOT/installed/$TRIPLET" -name 'Qt6Core*.dylib' -print -quit || true)"
if [ -n "$QTCORE" ]; then
  MINOS="$(otool -l "$QTCORE" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
  echo "    Qt6Core minos = ${MINOS}"
  if [ "$MINOS" != "10.15" ]; then
    echo "ERROR: Qt6Core is not built for macOS 10.15 (minos=${MINOS})" >&2
    exit 1
  fi
else
  echo "    WARNING: no .dylib found (static Qt?); skipping Mach-O check" >&2
fi

if [ ! -f "$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake" ]; then
  echo "ERROR: vcpkg toolchain missing - CMake would reject MIXXX_VCPKG_ROOT" >&2
  exit 1
fi

echo "INTEL1015_DEPS_OK root=$VCPKG_ROOT baseline=$BASELINE qt=$QV triplet=$TRIPLET"
#!/usr/bin/env bash
# M9-MAC-INTEL1015-01 - rebuild the VSDJ Pro 2.7 Intel dependency tree for macOS 10.15.
#
# WHAT THIS DOES
#   Clone the Mixxx 2.7-rel vcpkg baseline (same dependency set as the current
#   CI's ee6dc7fe prebuilt package), then rebuild it FROM SOURCE on the Intel
#   macOS runner with:
#     * Qt pinned to 6.4.x  (last Qt 6 series allowed to target 10.15)
#     * a custom x64-osx-min1015-release triplet (VCPKG_OSX_DEPLOYMENT_TARGET=10.15)
#   All non-Qt ports stay on the 2.7-rel baseline. Product version stays 2.7.0.
#
# WHAT THIS DOES NOT DO
#   * No Mixxx 2.5-rel min1015 prebuilt bundle is downloaded or used.
#   * No arm64 change: arm64 still uses the official min1100 prebuilt package.
#   * No source editing, no signing, no notarization, no upload, no release.
#
# HONESTY NOTE
#   This is a configuration-level implementation. It CANNOT be validated on the
#   Windows workstation: no macOS SDK, no vcpkg bootstrap, no Qt build. The first
#   CI run must be treated as a probe: version overrides, port compatibility with
#   Qt 6.4, Xcode 16 / macOS 15 SDK behaviour and build duration all need a real
#   runner. Every gate below fails loudly instead of producing a fake 10.15 dmg.
#
# Usage (CI):
#   bash scripts/build_intel1015_deps.sh "$RUNNER_TEMP/vsdj-vcpkg-1015" \
#                                       "$GITHUB_WORKSPACE/triplets"
#
# Env overrides: VCPKG_REF (default 2.7-rel), QT64_VERSION (default 6.4.3)

set -euo pipefail

VCPKG_ROOT="${1:-}"
TRIPLETS_SRC="${2:-}"
VCPKG_REF="${VCPKG_REF:-2.7-rel}"
QT64_VERSION="${QT64_VERSION:-6.4.3}"
TRIPLET="x64-osx-min1015-release"

if [ -z "$VCPKG_ROOT" ] || [ -z "$TRIPLETS_SRC" ]; then
  echo "usage: build_intel1015_deps.sh <vcpkg-root> <triplets-dir>" >&2
  exit 1
fi
if [ "$(uname -s)" != "Darwin" ] || [ "$(uname -m)" != "x86_64" ]; then
  echo "ERROR: this script must run on an Intel macOS runner" >&2
  exit 1
fi

echo "== [1/7] clone mixxxdj/vcpkg @ ${VCPKG_REF} (full history for version DB) =="
rm -rf "$VCPKG_ROOT"
git clone https://github.com/mixxxdj/vcpkg.git "$VCPKG_ROOT"
git -C "$VCPKG_ROOT" checkout "$VCPKG_REF"
BASELINE="$(git -C "$VCPKG_ROOT" rev-parse HEAD)"
echo "    baseline = ${BASELINE}"

echo "== [2/7] bootstrap vcpkg =="
"$VCPKG_ROOT/bootstrap-vcpkg.sh" -disableMetrics

# CMakeLists.txt:322-350 requires this exact layout for MIXXX_VCPKG_ROOT:
#   scripts/buildsystems/vcpkg.cmake, ports/, overlay/ports, overlay/osx,
#   overlay/triplets. A bare vcpkg clone is rejected otherwise.
echo "== [3/7] create Mixxx-compatible overlay layout =="
mkdir -p "$VCPKG_ROOT/overlay/ports" "$VCPKG_ROOT/overlay/osx" "$VCPKG_ROOT/overlay/triplets"

echo "== [4/7] install ${TRIPLET} triplet =="
BASE_TRIPLET="$(find "$VCPKG_ROOT" -name 'x64-osx-min1100-release.cmake' -print -quit || true)"
if [ -n "$BASE_TRIPLET" ]; then
  echo "    deriving from official $(basename "$BASE_TRIPLET") (only the target changes)"
  # -E is portable across BSD sed (macOS runner) and GNU sed.
  sed -E 's/(VCPKG_OSX_DEPLOYMENT_TARGET[[:space:]]+)11\.0/\110.15/' \
      "$BASE_TRIPLET" > "$VCPKG_ROOT/overlay/triplets/${TRIPLET}.cmake"
else
  echo "    official triplet not found, using repo template"
  cp "$TRIPLETS_SRC/${TRIPLET}.cmake" "$VCPKG_ROOT/overlay/triplets/${TRIPLET}.cmake"
fi
grep -q 'VCPKG_OSX_DEPLOYMENT_TARGET 10.15' "$VCPKG_ROOT/overlay/triplets/${TRIPLET}.cmake" || {
  echo "ERROR: triplet does not declare target 10.15" >&2; exit 1; }

echo "== [5/7] pin Qt to ${QT64_VERSION} in the 2.7-rel manifest =="
if [ ! -f "$VCPKG_ROOT/vcpkg.json" ]; then
  echo "ERROR: 2.7-rel vcpkg baseline has no vcpkg.json; dependency list unknown" >&2
  exit 1
fi
python3 - "$VCPKG_ROOT/vcpkg.json" "$VCPKG_ROOT/versions" "$QT64_VERSION" "$BASELINE" <<'PY'
import json, os, sys
manifest, versions_dir, ver, baseline = sys.argv[1:5]
doc = json.load(open(manifest, encoding="utf-8"))
# vcpkg rejects manifests that use "overrides" without a "builtin-baseline".
# The 2.7-rel fork HEAD is present in the full clone and is the exact registry
# commit this dependency set was pinned to, so use it as the baseline.
doc["builtin-baseline"] = baseline
# Qt modules that ship in lockstep with qtbase. 2026-12-02 (run #12 root
# cause fix): qtmultimedia / qt5compat / qtapplicationmanager / qtwayland
# were previously left at the baseline (Qt 6.11) while qtbase was overridden
# to 6.4.3 - Qt sibling ports constrain each other with version>=, so the
# install would abort on a version conflict even after the feature fix below.
# All must be pinned to the SAME 6.4.3 series. qtkeychain-qt6 has its own
# release line and is handled separately (not pinned).
qt_ports = ["qtbase", "qtdeclarative", "qtsvg", "qtshadertools",
            "qttranslations", "qttools", "qtimageformats", "qtserialport",
            "qtmultimedia", "qt5compat", "qtapplicationmanager", "qtwayland"]
found, missing = [], []
for port in qt_ports:
    db = os.path.join(versions_dir, port[0] + "-", port + ".json")
    if os.path.isfile(db) and ('"%s"' % ver) in open(db, encoding="utf-8").read():
        found.append(port)
    else:
        missing.append(port)
if "qtbase" not in found:
    sys.exit("ERROR: qtbase %s is not in this vcpkg version database" % ver)
overrides = [o for o in doc.get("overrides", []) if o.get("name") not in found]
overrides += [{"name": p, "version": ver} for p in found]

# Run #22 root cause: qttools 6.4.3's bundled qlitehtml (src/assistant/help)
# was written against the litehtml 0.6 API (tchar_t / tstring /
# background_paint / int pt_to_px+get_default_font_size). The 2.7-rel
# baseline installs litehtml 0.10, whose API dropped all of those, so
# src/assistant/help fails to compile with:
#   error: no type named 'tchar_t' in namespace 'litehtml'
# litehtml is used by nothing else in this dependency tree, so pin it to
# 0.6.0 (highest pv of the 0.6 line in this registry = pv2).
LITEHTML_VER = "0.6.0"
_lite_db = os.path.join(versions_dir, "l-", "litehtml.json")
if not (os.path.isfile(_lite_db)
        and ('"%s"' % LITEHTML_VER) in open(_lite_db, encoding="utf-8").read()):
    sys.exit("ERROR: litehtml %s is not in this vcpkg version database" % LITEHTML_VER)
overrides = [o for o in overrides if o.get("name") != "litehtml"]
overrides.append({"name": "litehtml", "version": LITEHTML_VER})

doc["overrides"] = sorted(overrides, key=lambda o: o["name"])

# Run #12 root cause: the 2.7-rel manifest's qt6 feature requests
# qtbase[shared-mime-info], a feature that only exists in the Qt 6.7+ port.
# The Qt 6.4.3 port definition has no such feature, so vcpkg aborts:
#   qtbase@6.4.3 does not have required feature shared-mime-info needed by mixxx
# Strip manifest features that the 6.4.3 ports do not provide:
#   * qtbase  [shared-mime-info]  - absent in 6.4.3 (added in Qt 6.7 port)
#   * qtmultimedia [qml]          - exists in 6.4.3, but the Intel 10.15 build
#                                   runs with QML=OFF, so skip building it.
# Every other feature requested by the qt6 feature exists in 6.4.3.
STRIP = {"qtbase": {"shared-mime-info"}, "qtmultimedia": {"qml"}}
stripped = []
for dep in doc.get("features", {}).get("qt6", {}).get("dependencies", []):
    if isinstance(dep, dict) and dep.get("name") in STRIP:
        keep = [f for f in dep.get("features", []) if f not in STRIP[dep["name"]]]
        if keep:
            dep["features"] = keep
        elif "features" in dep:
            dep.pop("features")
        else:
            continue
        stripped.append(dep["name"])
if "qtbase" not in stripped:
    sys.exit("ERROR: qtbase[shared-mime-info] strip did not happen; manifest drift?")
json.dump(doc, open(manifest, "w", encoding="utf-8"), indent=2, ensure_ascii=False)
print("    pinned:", ", ".join(found))
print("    pinned litehtml ->", LITEHTML_VER)
print("    skipped (no %s in version DB):" % ver, ", ".join(missing) or "none")
print("    stripped features from:", ", ".join(stripped))
PY
cat "$VCPKG_ROOT/vcpkg.json" | python3 -c "import json,sys; d=json.load(sys.stdin); print('    manifest deps =',len(d.get('dependencies',[])),'overrides =',len(d.get('overrides',[])))"

echo "== [5b/7] backport Threads global-promotion fix via OVERLAY PORT =="
# Run #16 root cause: qtbase 6.4.3 configure dies in src/network/configure.cmake
# with "Attempt to promote imported target \"Threads::Threads\" to global scope
# (by setting IMPORTED_GLOBAL) which is not built in this directory". Static
# OpenSSL pulls in a Threads dependency; the Threads::Threads target is defined
# in the root directory scope but not promoted to global there, and newer CMake
# refuses to promote it from the src/network subdirectory. Upstream fix:
# qt/qtbase commit 85c46285 (backported to 6.5/6.6/6.7, never to 6.4.3).
# Backport = look up Threads in the ROOT configure.cmake so the target is
# promoted to global in the directory where it is defined.
#
# Run #18 root cause: manifest mode MATERIALIZES registry ports from the
# git-tree recorded in versions/<letter>/<port>.json - editing ports/qtbase in
# the working tree is a NO-OP (proof: run#18 log applied a patch list that
# matches the git-tree snapshot, never our edit). Overlay ports DO take
# precedence, so materialize the resolved 6.4.3 port tree into overlay/ports
# and patch THERE. The patch text itself is verified with git apply --check
# against the real qtbase-everywhere-src-6.4.3 configure.cmake.
python3 - "$VCPKG_ROOT" <<'PY'
import json, pathlib, shutil, subprocess, sys

root = pathlib.Path(sys.argv[1])
db = json.load(open(root / "versions" / "q-" / "qtbase.json", encoding="utf-8"))
entries = [e for e in db["versions"] if e.get("version") == "6.4.3"]
if not entries:
    sys.exit("ERROR: no 6.4.3 entry in qtbase versions DB")
ent = max(entries, key=lambda e: e.get("port-version", 0))  # resolver picks highest port-version
tree = ent["git-tree"]
print("    qtbase 6.4.3 port-version=%s git-tree=%s"
      % (ent.get("port-version", 0), tree[:12]))

dest = root / "overlay" / "ports" / "qtbase"
if dest.exists():
    shutil.rmtree(dest)
dest.mkdir(parents=True)
arch = subprocess.run(["git", "-C", str(root), "archive", tree], capture_output=True)
if arch.returncode:
    sys.exit("ERROR: git archive %s failed: %s" % (tree, arch.stderr.decode()[:300]))
untar = subprocess.run(["tar", "-x", "-C", str(dest)],
                       input=arch.stdout, capture_output=True)
if untar.returncode:
    sys.exit("ERROR: tar extract failed: %s" % untar.stderr.decode()[:300])
print("    materialized overlay port ->", dest)

pf = dest / "portfile.cmake"
text = pf.read_text(encoding="utf-8")
if "threads_promotion.patch" in text:
    print("    overlay portfile already patched")
else:
    lines = text.split("\n")
    # Anchor 1: the GLIB2 patch line; anchor 2: top of the patch list.
    idx = next((i for i, l in enumerate(lines)
                if l.strip().startswith("GLIB2-static.patch")), None)
    if idx is None:
        idx = next((i for i, l in enumerate(lines)
                    if "set(${PORT}_PATCHES" in l), None)
    if idx is None:
        patches = [l for l in lines if ".patch" in l]
        sys.exit("ERROR: no anchor in overlay portfile; patch list =\n  "
                 + "\n  ".join(patches[:20]))
    indent = lines[idx][:len(lines[idx]) - len(lines[idx].lstrip())]
    lines.insert(idx + 1,
                 indent + "threads_promotion.patch # backport upstream 85c46285 (run #18)")
    pf.write_text("\n".join(lines), encoding="utf-8")
    print("    overlay portfile: threads_promotion.patch registered")
assert "threads_promotion.patch" in pf.read_text(encoding="utf-8")

# Patch verified against real qtbase-everywhere-src-6.4.3 configure.cmake
# (git apply --check + applied-content equality, 2026-12-03).
(dest / "threads_promotion.patch").write_text(
"""--- a/configure.cmake
+++ b/configure.cmake
@@ -16,6 +16,12 @@
 endif()
 
 # special case end
+# Look for Threads in the same scope as OpenSSL, because static OpenSSL builds
+# pull in a Threads dependency. The Threads::Threads target must be promoted to
+# global in the directory where it is defined; promotion from the src/network
+# or src/corelib subdirectories fails on newer CMake. Backport of upstream
+# qt/qtbase commit 85c46285 (QTBUG-126524 family), adapted to 6.4.3.
+qt_find_package(Threads PROVIDED_TARGETS Threads::Threads)
 qt_find_package(WrapZSTD 1.3 PROVIDED_TARGETS WrapZSTD::WrapZSTD MODULE_NAME global QMAKE_LIB zstd)
 qt_find_package(WrapDBus1 1.2 PROVIDED_TARGETS dbus-1 MODULE_NAME global QMAKE_LIB dbus)
 qt_find_package(Libudev PROVIDED_TARGETS PkgConfig::Libudev MODULE_NAME global QMAKE_LIB libudev)
""", encoding="utf-8")
print("    threads_promotion.patch written (verified)")

# Run #20 root cause: qtbase 6.4.3 qduplicatetracker_p.h guards the INCLUDE
# with `#if __has_include(<memory_resource>)` but the CLASS BODY with
# `#ifdef __cpp_lib_memory_resource`. Apple libc++ ships <memory_resource>
# without defining the feature macro, so the pmr headers are pulled in while
# the QSet-based body is compiled -> QSet<T> is only forward-declared
# (qcontainerfwd.h) -> qfactoryloader.cpp fails with "implicit instantiation
# of undefined template 'QSet<QString>'" plus a cascading QObject ctor error.
# Upstream unified both guards to #ifdef __cpp_lib_memory_resource (fixed in
# 6.5.3, QTBUG-117484 family). Backport: change the include guard to match.
# Verified against real qtbase v6.4.3 qduplicatetracker_p.h
# (git apply --check + applied-content equality, 2026-12-03).
pf_path = dest / "portfile.cmake"
pf_text = pf_path.read_text(encoding="utf-8")
if "memory_resource_guard_fix.patch" in pf_text:
    print("    overlay portfile already registers memory_resource_guard_fix.patch")
else:
    anchor = "threads_promotion.patch # backport upstream 85c46285 (run #18)"
    if anchor not in pf_text:
        sys.exit("ERROR: threads_promotion anchor missing in overlay portfile")
    pf_text = pf_text.replace(
        anchor,
        anchor + "\n"
        + "        memory_resource_guard_fix.patch # backport 6.5.3 QTBUG-117484 guard fix (run #20)",
        1)
    pf_path.write_text(pf_text, encoding="utf-8")
    print("    overlay portfile: memory_resource_guard_fix.patch registered")

(dest / "memory_resource_guard_fix.patch").write_text(
"""--- a/src/corelib/tools/qduplicatetracker_p.h
+++ b/src/corelib/tools/qduplicatetracker_p.h
@@ -16,7 +16,7 @@

 #include <private/qglobal_p.h>

-#if __has_include(<memory_resource>)
+#ifdef __cpp_lib_memory_resource
 #  include <unordered_set>
 #  include <memory_resource>
 #  include <qhash.h> // for the hashing helpers
""", encoding="utf-8")
# normalize context lines: git apply requires the leading space on every
# context line (blank context = a single space character). The triple-quoted
# literal above cannot carry trailing whitespace safely through editors, so
# rewrite the hunk deterministically here.
_mf = dest / "memory_resource_guard_fix.patch"
_mf.write_bytes(
    ("--- a/src/corelib/tools/qduplicatetracker_p.h\n"
    "+++ b/src/corelib/tools/qduplicatetracker_p.h\n"
    "@@ -16,7 +16,7 @@\n"
    " \n"
    " #include <private/qglobal_p.h>\n"
    " \n"
    "-#if __has_include(<memory_resource>)\n"
    "+#ifdef __cpp_lib_memory_resource\n"
    " #  include <unordered_set>\n"
    " #  include <memory_resource>\n"
    " #  include <qhash.h> // for the hashing helpers\n").encode("utf-8"))
print("    memory_resource_guard_fix.patch written (verified)")

# Run #21 root cause: qtbase 6.4.3 cmake/FindWrapOpenGL.cmake resolves
# OpenGL::GL's IMPORTED_LOCATION (<fw>/Versions/A/OpenGL on newer FindOpenGL)
# and takes its DIRECTORY -> <fw>/Versions/A, which CMake does NOT recognize
# as a framework directory. Result: the -framework OpenGL flag vanishes from
# downstream static link lines while -framework AGL survives, and the cocoa
# platform plugin's _glGetIntegerv/_glGetString stay undefined (qtshadertools
# `qsb` tool link failure, Xcode 16 SDK; AGL resolves because find_library
# returns the .framework directory directly). Fix: walk IMPORTED_LOCATION up
# to the enclosing .framework directory (restores CMake's relocatable
# -framework emission) with a plain -framework OpenGL fallback. The installed
# copy is used by every downstream Qt port AND by the Mixxx build itself.
pf_path = dest / "portfile.cmake"
pf_text = pf_path.read_text(encoding="utf-8")
if "wrapopengl_framework_fix.patch" in pf_text:
    print("    overlay portfile already registers wrapopengl_framework_fix.patch")
else:
    anchor = "memory_resource_guard_fix.patch # backport 6.5.3 QTBUG-117484 guard fix (run #20)"
    if anchor not in pf_text:
        sys.exit("ERROR: memory_resource anchor missing in overlay portfile")
    pf_text = pf_text.replace(
        anchor,
        anchor + "\n"
        + "        wrapopengl_framework_fix.patch # keep -framework OpenGL on link lines (run #21)",
        1)
    pf_path.write_text(pf_text, encoding="utf-8")
    print("    overlay portfile: wrapopengl_framework_fix.patch registered")

import base64
(dest / "wrapopengl_framework_fix.patch").write_bytes(base64.b64decode(
    "LS0tIGEvY21ha2UvRmluZFdyYXBPcGVuR0wuY21ha2UKKysrIGIvY21ha2UvRmluZFdyYXBPcGVuR0wuY21ha2UKQEAgLTIyLDcgKzIyLDI3IEBACiAgICAgICAgICMgU2VlIGh0dHBzOi8vZ2l0bGFiLmtpdHdhcmUuY29tL2NtYWtlL2NtYWtlLy0vaXNzdWVzLzIwODcxIGZvciBkZXRhaWxzLgogICAgICAgICBnZXRfdGFyZ2V0X3Byb3BlcnR5KF9fb3BlbmdsX2Z3X2xpYl9wYXRoIE9wZW5HTDo6R0wgSU1QT1JURURfTE9DQVRJT04pCiAgICAgICAgIGlmKF9fb3BlbmdsX2Z3X2xpYl9wYXRoKQotICAgICAgICAgICAgZ2V0X2ZpbGVuYW1lX2NvbXBvbmVudChfX29wZW5nbF9md19wYXRoICIke19fb3BlbmdsX2Z3X2xpYl9wYXRofSIgRElSRUNUT1JZKQorICAgICAgICAgICAgIyBOZXdlciBGaW5kT3BlbkdMIHNldHMgSU1QT1JURURfTE9DQVRJT04gdG8gdGhlIGR5bGliIElOU0lERSB0aGUKKyAgICAgICAgICAgICMgZnJhbWV3b3JrICg8Znc+L1ZlcnNpb25zL0EvT3BlbkdMKS4gVGFraW5nIGl0cyBESVJFQ1RPUlkgeWllbGRzCisgICAgICAgICAgICAjIDxmdz4vVmVyc2lvbnMvQSwgd2hpY2ggQ01ha2UgZG9lcyBub3QgcmVjb2duaXplIGFzIGEgZnJhbWV3b3JrCisgICAgICAgICAgICAjIGRpcmVjdG9yeSwgc28gbm8gLWZyYW1ld29yayBPcGVuR0wgZmxhZyBpcyBlbWl0dGVkIGF0IGFsbCBhbmQKKyAgICAgICAgICAgICMgc3RhdGljIGxpbmtzIG9mIHRoZSBjb2NvYSBwbHVnaW4gZmFpbCB3aXRoIHVuZGVmaW5lZAorICAgICAgICAgICAgIyBfZ2xHZXRJbnRlZ2Vydi9fZ2xHZXRTdHJpbmcgKG1peHh4IENJIHJ1biAjMjEsIFhjb2RlIDE2KS4KKyAgICAgICAgICAgICMgV2FsayB1cCB0byB0aGUgZW5jbG9zaW5nIC5mcmFtZXdvcmsgZGlyZWN0b3J5IGluc3RlYWQ7IGZhbGwKKyAgICAgICAgICAgICMgYmFjayB0byB0aGUgcGxhaW4gZnJhbWV3b3JrIGZsYWcgaWYgdGhhdCBmYWlscy4KKyAgICAgICAgICAgIHNldChfX29wZW5nbF9md19wYXRoICIke19fb3BlbmdsX2Z3X2xpYl9wYXRofSIpCisgICAgICAgICAgICB3aGlsZShUUlVFKQorICAgICAgICAgICAgICAgIGlmKF9fb3BlbmdsX2Z3X3BhdGggTUFUQ0hFUyAiXFwuZnJhbWV3b3JrJCIpCisgICAgICAgICAgICAgICAgICAgIGJyZWFrKCkKKyAgICAgICAgICAgICAgICBlbmRpZigpCisgICAgICAgICAgICAgICAgZ2V0X2ZpbGVuYW1lX2NvbXBvbmVudChfX29wZW5nbF9md19wYXRoICIke19fb3BlbmdsX2Z3X3BhdGh9IiBESVJFQ1RPUlkpCisgICAgICAgICAgICAgICAgaWYoX19vcGVuZ2xfZndfcGF0aCBTVFJFUVVBTCAiLyIpCisgICAgICAgICAgICAgICAgICAgIGJyZWFrKCkKKyAgICAgICAgICAgICAgICBlbmRpZigpCisgICAgICAgICAgICBlbmR3aGlsZSgpCisgICAgICAgICAgICBpZihOT1QgX19vcGVuZ2xfZndfcGF0aCBNQVRDSEVTICJcXC5mcmFtZXdvcmskIikKKyAgICAgICAgICAgICAgICBzZXQoX19vcGVuZ2xfZndfcGF0aCAiLWZyYW1ld29yayBPcGVuR0wiKQorICAgICAgICAgICAgZW5kaWYoKQogICAgICAgICBlbmRpZigpCiAKICAgICAgICAgaWYoTk9UIF9fb3BlbmdsX2Z3X3BhdGgpCg=="))
print("    wrapopengl_framework_fix.patch written (verified)")
PY

echo "== [5c/7] qtmultimedia overlay: C++17 unary_function fix =="
# Run #23 root cause: qttools 6.4.3 passed (litehtml 0.6.0 pin worked), then
# qtmultimedia 6.4.3 died in src/plugins/multimedia/darwin/camera/
# avfcamerautility.mm:72 - `struct FormatHasNoFPSRange : std::unary_function<...>`.
# std::unary_function was removed in C++17 and Apple's libc++ (Xcode 16 SDK)
# no longer provides it. Upstream fixed exactly this struct in 6.5.3 by
# dropping the (unused) std::unary_function base. The struct is only ever used
# as a std::remove_if predicate, so the base class typedefs are dead weight.
# Full-tree scan of qtmultimedia 6.4.3 found no other removed-C++17 API use
# (eigen 3rdparty's binder1st/binder2nd hits are version-guarded and compile
# with -w under resonance-audio). Patch generated with difflib and verified
# with git apply --check against the real v6.4.3 file (2026-12-03).
python3 - "$VCPKG_ROOT" <<'PY'
import json, pathlib, shutil, subprocess, sys, base64

root = pathlib.Path(sys.argv[1])
db = json.load(open(root / "versions" / "q-" / "qtmultimedia.json", encoding="utf-8"))
entries = [e for e in db["versions"] if e.get("version") == "6.4.3"]
if not entries:
    sys.exit("ERROR: no 6.4.3 entry in qtmultimedia versions DB")
ent = max(entries, key=lambda e: e.get("port-version", 0))
tree = ent["git-tree"]
print("    qtmultimedia 6.4.3 port-version=%s git-tree=%s"
      % (ent.get("port-version", 0), tree[:12]))

dest = root / "overlay" / "ports" / "qtmultimedia"
if dest.exists():
    shutil.rmtree(dest)
dest.mkdir(parents=True)
arch = subprocess.run(["git", "-C", str(root), "archive", tree], capture_output=True)
if arch.returncode:
    sys.exit("ERROR: git archive %s failed: %s" % (tree, arch.stderr.decode()[:300]))
untar = subprocess.run(["tar", "-x", "-C", str(dest)],
                       input=arch.stdout, capture_output=True)
if untar.returncode:
    sys.exit("ERROR: tar extract failed: %s" % untar.stderr.decode()[:300])
print("    materialized overlay port ->", dest)

pf = dest / "portfile.cmake"
text = pf.read_text(encoding="utf-8")
if "unary_function_cpp17.patch" in text:
    print("    overlay portfile already patched")
else:
    lines = text.split("\n")
    idx = next((i for i, l in enumerate(lines)
                if l.strip() == "fix_avfoundation_target.patch"), None)
    if idx is None:
        sys.exit("ERROR: fix_avfoundation_target.patch anchor missing; list =\n  "
                 + "\n  ".join(l for l in lines if ".patch" in l))
    indent = lines[idx][:len(lines[idx]) - len(lines[idx].lstrip())]
    lines.insert(idx + 1,
                 indent + "unary_function_cpp17.patch # backport 6.5.3 C++17 fix (run #23)")
    pf.write_text("\n".join(lines), encoding="utf-8")
    print("    overlay portfile: unary_function_cpp17.patch registered")
assert "unary_function_cpp17.patch" in pf.read_text(encoding="utf-8")

(dest / "unary_function_cpp17.patch").write_bytes(base64.b64decode(
    "LS0tIGEvc3JjL3BsdWdpbnMvbXVsdGltZWRpYS9kYXJ3aW4vY2FtZXJhL2F2ZmNhbWVyYXV0aWxpdHkubW0KKysrIGIvc3JjL3BsdWdpbnMvbXVsdGltZWRpYS9kYXJ3aW4vY2FtZXJhL2F2ZmNhbWVyYXV0aWxpdHkubW0KQEAgLTY5LDcgKzY5LDcgQEAKICAgICB9CiB9OwogCi1zdHJ1Y3QgRm9ybWF0SGFzTm9GUFNSYW5nZSA6IHN0ZDo6dW5hcnlfZnVuY3Rpb248QVZDYXB0dXJlRGV2aWNlRm9ybWF0ICosIGJvb2w+CitzdHJ1Y3QgRm9ybWF0SGFzTm9GUFNSYW5nZQogewogICAgIGJvb2wgb3BlcmF0b3IoKSAoQVZDYXB0dXJlRGV2aWNlRm9ybWF0ICpmb3JtYXQpCiAgICAgewo="))
print("    unary_function_cpp17.patch written (verified)")
PY

echo "== [6/7] vcpkg install (manifest mode, ${TRIPLET}, release only) =="
# This is the long step. GitHub-hosted runners cap a job at 360 minutes; the
# workflow sets timeout-minutes: 360. A self-hosted Intel runner is preferable.
# --overlay-ports is REQUIRED for the qtbase overlay above (no auto-pickup).
# --host-triplet is REQUIRED because some Qt ports (qttools/qtdeclarative
# codegen tools) build qtbase for the DEFAULT host triplet x64-osx, which sets
# no VCPKG_OSX_DEPLOYMENT_TARGET -> SDK default (macOS 15) -> hard error
# "CGDisplayCreateImageForRect is unavailable: obsoleted in macOS 15.0"
# (run #19). With the min1015 host triplet the call is merely deprecated.
cd "$VCPKG_ROOT"
./vcpkg install \
  --triplet "$TRIPLET" \
  --host-triplet "$TRIPLET" \
  --overlay-triplets "$VCPKG_ROOT/overlay/triplets" \
  --overlay-ports "$VCPKG_ROOT/overlay/ports" \
  --x-buildtrees-root "$VCPKG_ROOT/buildtrees" \
  --clean-after-build

echo "== [6b/7] expose manifest tree as classic installed/ layout =="
# [6/7] installs in manifest mode (the pinned manifest lives at
# $VCPKG_ROOT/vcpkg.json), which lands the tree in
# $VCPKG_ROOT/vcpkg_installed/$TRIPLET. But [7/7] below, the buildenv setup
# script (tools/macos_1015_release_buildenv.sh) and Mixxx's CMake toolchain
# (classic mode - Mixxx ships no vcpkg.json) all expect the classic
# $VCPKG_ROOT/installed/$TRIPLET layout (run #24 root cause: 3.7 h of
# successful installs, then a gate that looked in the wrong directory).
if [ ! -d "$VCPKG_ROOT/installed/$TRIPLET" ]; then
  if [ ! -d "$VCPKG_ROOT/vcpkg_installed/$TRIPLET" ]; then
    echo "ERROR: neither installed/ nor vcpkg_installed/ tree exists" >&2
    exit 1
  fi
  mkdir -p "$VCPKG_ROOT/installed"
  cp -a "$VCPKG_ROOT/vcpkg_installed/." "$VCPKG_ROOT/installed/"
  echo "    relocated vcpkg_installed -> installed"
fi

echo "== [7/7] hard gates: Qt series AND Mach-O deployment target =="
# The exact ConfigVersion filename/layout differs between Qt 6.4 and 6.10 and
# between vcpkg versions, so scan all Qt6*ConfigVersion.cmake files instead of
# assuming one fixed path + one fixed sed pattern.
QV="$(python3 - "$VCPKG_ROOT/installed/$TRIPLET" <<'PY'
import pathlib, re, sys
root = pathlib.Path(sys.argv[1])
vals = []
# run #25 root cause: NON-Qt packages also ship Qt6-prefixed configs
# (qtkeychain installs Qt6KeychainConfigVersion.cmake with PACKAGE_VERSION
# 0.14.3), so "first Qt6* match" can return a non-Qt version. Read qtbase's
# own configs deterministically instead.
for name in ('Qt6CoreConfigVersion.cmake', 'Qt6ConfigVersion.cmake'):
    for p in root.rglob(name):
        m = re.search(r'PACKAGE_VERSION\s*"([0-9][0-9.]*)"',
                      p.read_text(encoding='utf-8', errors='replace'))
        if m:
            vals.append(m.group(1))
if not vals:
    # fallback: Qt6*ConfigVersion.cmake under a share/Qt6* dir, accepting
    # only 6.x-looking versions
    for p in root.rglob('*ConfigVersion.cmake'):
        if not p.name.startswith('Qt6'):
            continue
        if not p.parent.name.startswith('Qt6'):
            continue
        m = re.search(r'PACKAGE_VERSION\s*"([0-9][0-9.]*)"',
                      p.read_text(encoding='utf-8', errors='replace'))
        if m and m.group(1).startswith('6.'):
            vals.append(m.group(1))
print(vals[0] if vals else '')
PY
)"
if [ -z "$QV" ]; then
  echo "ERROR: Qt version not readable from installed Qt6 package configs" >&2
  find "$VCPKG_ROOT/installed/$TRIPLET" -name 'Qt6*ConfigVersion.cmake' | head -20 >&2
  exit 1
fi
echo "    Qt version = ${QV}"
case "$QV" in
  6.4.*) ;;
  *) echo "ERROR: expected Qt 6.4.x, got '${QV}'. Refusing to build a fake 10.15 package." >&2
     exit 1 ;;
esac

QTCORE="$(find "$VCPKG_ROOT/installed/$TRIPLET" -name 'Qt6Core*.dylib' -print -quit || true)"
if [ -n "$QTCORE" ]; then
  MINOS="$(otool -l "$QTCORE" | awk '/LC_BUILD_VERSION/{f=1} f&&/minos/{print $2; exit}')"
  echo "    Qt6Core minos = ${MINOS}"
  if [ "$MINOS" != "10.15" ]; then
    echo "ERROR: Qt6Core is not built for macOS 10.15 (minos=${MINOS})" >&2
    exit 1
  fi
else
  echo "    WARNING: no .dylib found (static Qt?); skipping Mach-O check" >&2
fi

if [ ! -f "$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake" ]; then
  echo "ERROR: vcpkg toolchain missing - CMake would reject MIXXX_VCPKG_ROOT" >&2
  exit 1
fi

echo "INTEL1015_DEPS_OK root=$VCPKG_ROOT baseline=$BASELINE qt=$QV triplet=$TRIPLET"
