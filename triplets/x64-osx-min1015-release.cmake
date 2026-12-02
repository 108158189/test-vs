# M9-MAC-INTEL1015-01 - Intel (x86_64) macOS 10.15 release triplet.
#
# Fallback template only. build_intel1015_deps.sh prefers to copy the official
# 2.7-rel x64-osx-min1100-release.cmake and change ONLY the deployment target,
# so every other setting stays aligned with the upstream 2.7 dependency set.
#
# Qt 6.4 is the last Qt 6 series that may target macOS 10.15 (Qt 6.5 requires 11).
# Apple Silicon is unaffected: arm64 keeps arm64-osx-min1100-release / 11.0.

set(VCPKG_TARGET_ARCHITECTURE x64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE dynamic)
set(VCPKG_CMAKE_SYSTEM_NAME Darwin)
set(VCPKG_OSX_DEPLOYMENT_TARGET 10.15)
set(VCPKG_BUILD_TYPE release)
set(VCPKG_FIXUP_MACHO_RPATH ON)
