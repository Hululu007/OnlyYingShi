#!/usr/bin/env bash
# Fetch pinned digidem/nodejs-mobile Android libnode (full flavor) into
# android/app/src/main/jniLibs/<abi>/libnode.so for the build.
# The ~76MB zip / ~85MB-per-ABI .so files are NOT committed to this repo;
# CI (and local dev) downloads them here and verifies the pinned SHA-256.
# Mirror policy: if digidem ever disappears, re-host this exact zip
# (same SHA-256) somewhere we control and change ONLY the URL below.
set -euo pipefail

VERSION="24.24.0-0"
ZIP="nodejs-mobile-android-${VERSION}.zip"
URL="https://github.com/digidem/nodejs-mobile/releases/download/v${VERSION}/${ZIP}"
SHA256="8d563b4b51c3308a5ae97553294c890725b0bd71d7a2d24a2ba77d74115dbbc7"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="${ONLY_NODE_CACHE:-$ROOT/.node-cache}"
JNILIBS="$ROOT/android/app/src/main/jniLibs"
mkdir -p "$CACHE" "$JNILIBS"

if [ ! -f "$CACHE/$ZIP" ]; then
  echo "Downloading $URL"
  curl -fL --retry 3 -o "$CACHE/$ZIP.part" "$URL"
  mv "$CACHE/$ZIP.part" "$CACHE/$ZIP"
fi

echo "$SHA256  $CACHE/$ZIP" | sha256sum -c -

rm -rf "$CACHE/android"
mkdir -p "$CACHE/android"
# Only the .so files; headers are not needed (node_bridge.cpp declares
# node::Start itself) and the Node LICENSE ships in assets/licenses/.
unzip -o -q "$CACHE/$ZIP" 'bin/*/libnode.so' -d "$CACHE/android"

for abi in arm64-v8a armeabi-v7a x86_64; do
  src="$CACHE/android/bin/$abi/libnode.so"
  test -f "$src" || { echo "missing $src" >&2; exit 1; }
  mkdir -p "$JNILIBS/$abi"
  cp "$src" "$JNILIBS/$abi/libnode.so"
  echo "$abi libnode.so $(stat -c%s "$src" 2>/dev/null || stat -f%z "$src") bytes"
done

# 16KB page-size alignment check (LOAD segments must be 0x4000-aligned).
# Verified locally 2026-12-26 for all three ABIs; re-check in CI so a
# future pin bump cannot silently regress to 4KB (ReelFlow's libnode
# was 4KB-only and risks failing to load on 16KB-page devices).
if command -v readelf >/dev/null 2>&1; then
  for abi in arm64-v8a armeabi-v7a x86_64; do
    if readelf -lW "$JNILIBS/$abi/libnode.so" | grep -E '^[[:space:]]+LOAD' | grep -qv '0x4000$'; then
      echo "ERROR: $abi libnode.so LOAD segment not 16KB aligned" >&2
      readelf -lW "$JNILIBS/$abi/libnode.so" | grep -E '^[[:space:]]+LOAD' >&2
      exit 1
    fi
    echo "$abi libnode.so 16KB alignment OK"
  done
else
  echo "readelf not found; skipping 16KB alignment check"
fi
echo "Android libnode $VERSION ready in $JNILIBS"

# Regression guard (v1.0.2 real-device failure): libnode.so DT_NEEDEDs
# libc++_shared.so. If the app does not package it (ANDROID_STL=c++_shared
# + linking c++_shared in CMake), System.loadLibrary("node") throws
# UnsatisfiedLinkError and Node never starts. Fail the build loudly here
# instead of shipping an APK that cannot load Node.
if command -v readelf >/dev/null 2>&1; then
  for abi in arm64-v8a armeabi-v7a x86_64; do
    if readelf -d "$JNILIBS/$abi/libnode.so" | grep -q 'libc++_shared\.so'; then
      grep -q 'ANDROID_STL=c++_shared' "$ROOT/android/app/build.gradle.kts" || {
        echo "ERROR: $abi libnode needs libc++_shared.so but ANDROID_STL=c++_shared missing in build.gradle.kts" >&2
        exit 1
      }
      grep -q 'c++_shared' "$ROOT/android/app/src/main/cpp/CMakeLists.txt" || {
        echo "ERROR: $abi libnode needs libc++_shared.so but CMakeLists does not link c++_shared" >&2
        exit 1
      }
    fi
  done
  echo "libc++_shared packaging guard OK"
fi
