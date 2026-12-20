#!/usr/bin/env bash
# Prepares the amneziawg-android submodule to coexist with the
# wireguard-android Maven artifact in a single APK.
#
# Problem: both libraries ship native libs with identical filenames
# (libwg-go.so, libwg.so, libwg-quick.so) into jniLibs/<abi>/. Both
# Java GoBackends call System.loadLibrary("wg-go") to dlopen the
# .so. At APK merge time AGP errors with "Duplicate JNI library"
# OR silently picks one — either way the AmneziaWG backend wouldn't
# be able to load its own binary.
#
# Solution: rename AmneziaWG's native artefacts to `*-awg.so` and
# patch its Java loader to call System.loadLibrary("wg-go-awg")
# etc. WireGuard's `wg-go.so` keeps its name; AWG's `wg-go-awg.so`
# coexists in the same jniLibs/<abi>/ folder.
#
# Files patched (all under android/vendor/amneziawg-android/tunnel):
#   - build.gradle.kts                                     (CMake targets list,
#                                                           SDK levels, AGP
#                                                           plugin id, 16 KB
#                                                           page alignment)
#   - tools/CMakeLists.txt                                 (add_executable / add_custom_target names)
#   - tools/libwg-go/Makefile                              (output filename + -soname)
#   - src/main/java/org/amnezia/awg/backend/GoBackend.java (loadSharedLibrary arg)
#
# Idempotent — re-running skips files that already have the renamed
# symbols (grep-test).
#
# Must run BEFORE the first `./gradlew build` after a fresh
# submodule init, and after every `git submodule update` that pulls
# new upstream commits which might re-introduce the names.
#
# Pattern stolen from android/scripts/prepare-strongswan.sh.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AWG_DIR="${REPO_ROOT}/vendor/amneziawg-android/tunnel"

if [ ! -d "${AWG_DIR}" ]; then
    echo "ERROR: ${AWG_DIR} not found — run 'git submodule update --init --recursive' first" >&2
    exit 1
fi

# Per-file patch helpers ----------------------------------------------------

patch_gradle() {
    local f="${AWG_DIR}/build.gradle.kts"
    if grep -q '"libwg-go-awg.so"' "$f"; then
        echo "  build.gradle.kts: already patched"
        return
    fi
    sed -i 's|"libwg-go.so", "libwg.so", "libwg-quick.so"|"libwg-go-awg.so", "libwg-awg.so", "libwg-quick-awg.so"|' "$f"
    echo "  build.gradle.kts: patched (cmake targets)"
}

patch_cmake() {
    local f="${AWG_DIR}/tools/CMakeLists.txt"
    if grep -q 'libwg-go-awg.so' "$f"; then
        echo "  CMakeLists.txt: already patched"
        return
    fi
    sed -i \
        -e 's|libwg-quick\.so|libwg-quick-awg.so|g' \
        -e 's|libwg-go\.so|libwg-go-awg.so|g' \
        -e 's|libwg\.so|libwg-awg.so|g' \
        "$f"
    echo "  CMakeLists.txt: patched (target names)"
}

patch_libwg_go_makefile() {
    local f="${AWG_DIR}/tools/libwg-go/Makefile"
    if grep -q 'libwg-go-awg.so' "$f"; then
        echo "  libwg-go/Makefile: already patched"
        return
    fi
    sed -i 's|libwg-go\.so|libwg-go-awg.so|g' "$f"
    echo "  libwg-go/Makefile: patched (output filename + soname)"
}

patch_gobackend_loader() {
    local f="${AWG_DIR}/src/main/java/org/amnezia/awg/backend/GoBackend.java"
    if grep -q '"wg-go-awg"' "$f"; then
        echo "  GoBackend.java: already patched"
        return
    fi
    sed -i 's|loadSharedLibrary(context, "wg-go")|loadSharedLibrary(context, "wg-go-awg")|' "$f"
    echo "  GoBackend.java: patched (System.loadLibrary call)"
}

# When the AWG tunnel module is built as a sub-project of OUR
# privycs-vpn root, its `plugins { alias(libs.plugins.android.library) }`
# block resolves to "com.android.library 8.3.0" from upstream's
# version catalog. But our root project's build.gradle.kts already
# loads the AGP jar at version 8.3.2 via `com.android.application
# apply false` — same jar exports both application and library
# plugins. Gradle errors with
#   "plugin is already on the classpath with an unknown version,
#    so compatibility cannot be checked"
# because the parent-classpath version is unknown to the sub-project's
# plugin resolver, but its catalog wants a specific 8.3.0.
#
# Fix: drop the `alias(libs.plugins.android.library)` and replace with
# bare `id("com.android.library")`. With no version specified the
# sub-project inherits whatever AGP is on the parent's classpath.
# Since 8.3.0 and 8.3.2 are patch-compatible (same minor) this is
# safe.
patch_plugins_block() {
    local f="${AWG_DIR}/build.gradle.kts"
    if grep -q 'id("com.android.library")' "$f"; then
        echo "  tunnel/build.gradle.kts plugins block: already patched"
        return
    fi
    sed -i 's|alias(libs.plugins.android.library)|id("com.android.library")|' "$f"
    echo "  tunnel/build.gradle.kts: patched (plugins block uses inherited AGP)"
}

# The upstream AWG repo sets compileSdk / minSdk / ndkVersion /
# buildToolsVersion globally in its OWN settings.gradle.kts via
# the `com.android.settings` plugin + SettingsExtension. When we
# include `:amneziawg-tunnel` as a sub-project of OUR root, our
# settings.gradle.kts does NOT apply that plugin (we can't —
# it would override our app's own SDK levels). So the AWG
# tunnel module has NO compileSdk and AGP fails at configure
# time with "compileSdkVersion is not specified".
#
# Fix: inject the values directly into the `android { ... }`
# block of tunnel/build.gradle.kts, right after the opening
# brace. Match upstream's values from its settings.gradle.kts.
patch_sdk_levels() {
    local f="${AWG_DIR}/build.gradle.kts"
    if grep -q 'compileSdk = 35' "$f"; then
        echo "  tunnel/build.gradle.kts SDK levels: already patched"
        return
    fi
    # Insert four lines right after `android {` (which appears alone
    # on its line). ndkVersion must match the NDK actually installed
    # in CI (see .github/workflows/android-build.yml NDK_VERSION env)
    # — using upstream's 26.1.10909125 would force AGP to try and
    # download a second NDK at build time.
    sed -i '/^android {$/a\
    compileSdk = 35\
    buildToolsVersion = "35.0.0"\
    ndkVersion = "27.3.13750724"\
    defaultConfig { minSdk = 24 }' "$f"
    echo "  tunnel/build.gradle.kts: patched (compileSdk/minSdk/ndkVersion/buildToolsVersion)"
}

# Google Play requires 16 KB-aligned native libraries from 2027-02-01 for
# apps targeting API 35+. Measured on the v1.1.5.131 AAB, all three AWG
# libraries shipped at 4 KB (0x1000): libwg-awg.so, libwg-quick-awg.so and
# libwg-go-awg.so.
#
# The knob is the NDK's own, not hand-rolled linker flags. With NDK r27 the
# default CMake toolchain file is android-legacy.toolchain.cmake, which does
# this (verified in the installed NDK, build/cmake/android-legacy.toolchain.cmake):
#
#     if(ANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES)
#       list(APPEND ANDROID_COMPILER_FLAGS -D__BIONIC_NO_PAGE_SIZE_MACRO)
#       if(ANDROID_ABI STREQUAL arm64-v8a OR ANDROID_ABI STREQUAL x86_64)
#         list(APPEND ANDROID_LINKER_FLAGS -Wl,-z,max-page-size=16384)
#       endif()
#     endif()
#
# and later folds ANDROID_LINKER_FLAGS into CMAKE_SHARED_LINKER_FLAGS. That
# matters twice here: it aligns the two C targets directly, AND it reaches
# the Go library, because tools/CMakeLists.txt hands the Go build
# "LDFLAGS=${CMAKE_SHARED_LINKER_FLAGS}", which libwg-go/Makefile forwards
# into CGO_LDFLAGS. One argument covers all three.
#
# 32-bit is untouched by design: the NDK gates the linker flag on arm64-v8a
# and x86_64 only, matching Google's requirement, which concerns 64-bit
# devices.
#
# This is also exactly how strongSwan is already compliant -- upstream sets
# APP_SUPPORT_FLEXIBLE_PAGE_SIZES := true in its Application.mk, which is
# the ndk-build spelling of the same switch.
patch_page_sizes() {
    local f="${AWG_DIR}/build.gradle.kts"
    if grep -q 'ANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES' "$f"; then
        echo "  tunnel/build.gradle.kts 16 KB pages: already patched"
        return
    fi
    sed -i '/-DGRADLE_USER_HOME=/a\
                    arguments("-DANDROID_SUPPORT_FLEXIBLE_PAGE_SIZES=ON")' "$f"
    echo "  tunnel/build.gradle.kts: patched (16 KB page alignment)"
}

# Apply ---------------------------------------------------------------------

echo "Patching amneziawg-android tunnel module for coexistence with"
echo "wireguard-android in the same APK (rename libwg-* to libwg-*-awg):"

patch_gradle
patch_cmake
patch_libwg_go_makefile
patch_gobackend_loader
patch_plugins_block
patch_sdk_levels
patch_page_sizes

echo "Done. Vanilla WG and AmneziaWG can now coexist in the merged APK."
