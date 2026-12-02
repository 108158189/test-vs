#!/usr/bin/env bash
# M9-MAC-BRAND-02 - OPT-IN fallback: Mixxx 2.5-rel x64-osx-min1015 prebuilt deps.
#
# DEFAULT OFF. This is NOT the supported Intel 10.15 path.
# The supported path rebuilds the 2.7-rel vcpkg baseline with Qt 6.4
# (scripts/build_intel1015_deps.sh). The 2.5-rel dependency set has NOT been
# ABI-verified against 2.7 sources; every downstream gate (Qt 6.4.x series,
# VCPKG_TARGET_TRIPLET, CMAKE_OSX_DEPLOYMENT_TARGET, Mach-O minos) still runs
# and will fail loudly instead of producing a fake 10.15 dmg.
#
# Usage: use_prebuilt_25_deps.sh <url> <expected-sha256> <dest-root>
# The URL and the checksum are supplied by GitHub repo variables:
#   VSDJ_DEPS25_URL  /  VSDJ_DEPS25_SHA256
# The checksum is deliberately NOT hardcoded here: downloads.mixxx.org sits
# behind Cloudflare and the official .sha256sum files could not be retrieved
# from this workstation (403 / challenge). Supply the value from the official
# .sha256sum companion file yourself. Missing => hard fail.

set -euo pipefail

URL="${1:-}"
EXPECT="${2:-}"
ROOT="${3:-}"

if [ -z "$URL" ] || [ -z "$EXPECT" ] || [ -z "$ROOT" ]; then
  echo "usage: use_prebuilt_25_deps.sh <url> <sha256> <dest-root>" >&2
  exit 1
fi

case "$URL" in
  https://downloads.mixxx.org/dependencies/2.5-rel/macOS/*min1015*.zip) ;;
  *)
    echo "ERROR: only official 2.5-rel macOS min1015 dependency zips are allowed" >&2
    echo "       got: $URL" >&2
    exit 1 ;;
esac

if ! printf '%s' "$EXPECT" | grep -Eq '^[0-9a-fA-F]{64}$'; then
  echo "ERROR: VSDJ_DEPS25_SHA256 must be a 64-char hex SHA256" >&2
  exit 1
fi

TMP="$(mktemp -d "${RUNNER_TEMP:-/tmp}/vsdj-deps25.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

echo "== [1/5] download =="
curl -fsSL --retry 3 --connect-timeout 20 "$URL" -o "$TMP/deps.zip"

echo "== [2/5] verify SHA256 =="
ACTUAL="$(shasum -a 256 "$TMP/deps.zip" | awk '{print $1}')"
# macOS runners ship bash 3.2: ${var,,} is NOT available. Use tr instead.
ACTUAL_LC="$(printf '%s' "$ACTUAL" | tr '[:upper:]' '[:lower:]')"
EXPECT_LC="$(printf '%s' "$EXPECT" | tr '[:upper:]' '[:lower:]')"
echo "    expected=$EXPECT_LC"
echo "    actual  =$ACTUAL_LC"
if [ "$ACTUAL_LC" != "$EXPECT_LC" ]; then
  echo "ERROR: dependency zip checksum mismatch - refusing to use it" >&2
  exit 1
fi

echo "== [3/5] unpack =="
mkdir -p "$TMP/unpack"
unzip -q "$TMP/deps.zip" -d "$TMP/unpack"

echo "== [4/5] locate vcpkg root and install into $ROOT =="
TOOLCHAIN="$(find "$TMP/unpack" -path '*/scripts/buildsystems/vcpkg.cmake' -print -quit || true)"
if [ -z "$TOOLCHAIN" ]; then
  echo "ERROR: no scripts/buildsystems/vcpkg.cmake inside the 2.5-rel bundle" >&2
  exit 1
fi
DEP_ROOT="$(dirname "$(dirname "$(dirname "$TOOLCHAIN")")")"
echo "    bundle vcpkg root = $DEP_ROOT"
rm -rf "$ROOT"
mkdir -p "$ROOT"
cp -R "$DEP_ROOT"/. "$ROOT"/

echo "== [5/5] hard gates before configure =="
[ -f "$ROOT/scripts/buildsystems/vcpkg.cmake" ] || {
  echo "ERROR: vcpkg toolchain missing" >&2; exit 1; }
[ -d "$ROOT/installed/x64-osx-min1015-release" ] || {
  echo "ERROR: installed tree for x64-osx-min1015-release missing" >&2; exit 1; }
QTCFG="$(find "$ROOT/installed/x64-osx-min1015-release" -name 'Qt6ConfigVersion.cmake' -print -quit || true)"
if [ -z "$QTCFG" ]; then
  echo "ERROR: Qt6ConfigVersion.cmake not found in the 2.5-rel bundle" >&2
  exit 1
fi
QV="$(sed -n 's/.*set(PACKAGE_VERSION "\([0-9.]*\)").*/\1/p' "$QTCFG" | head -1)"
echo "    bundled Qt version = ${QV}"
case "$QV" in
  6.4.*) ;;
  *)
    echo "ERROR: 2.5-rel bundle carries Qt '${QV}', expected 6.4.x." >&2
    echo "       Mixxx 2.7 sources need Qt >= 6.4 (ComponentBehavior: Bound)." >&2
    echo "       Refusing to produce a fake 10.15 package." >&2
    exit 1 ;;
esac

echo "PREBUILT25_DEPS_OK root=$ROOT qt=$QV"
echo "NOTE: downstream configure/Mach-O gates still apply; this bundle is experimental."
