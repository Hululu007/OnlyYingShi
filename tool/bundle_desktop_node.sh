#!/usr/bin/env bash
# Bundle the official Node.js single binary next to the desktop app.
# Usage: bundle_desktop_node.sh <windows|macos> <x64|arm64> <app-output-dir>
#   windows: <dir>/node/node.exe   (dir = build/windows/x64/runner/Release)
#   macos:   <dir>/node/node       (dir = .../OnlyYingShi.app/Contents/MacOS)
# Dart resolves <exeDir>/node/node[.exe] first and falls back to PATH /
# ONLY_NODE_BINARY for development (lib/main.dart _makeHost).
# Only the single binary + LICENSE are extracted; npm/corepack are dropped.
# Pinned version + SHA-256 (verified against nodejs.org SHASUMS256.txt
# on 2026-12-26; hashes below are the official ones, re-verify on bump).
set -euo pipefail

PLATFORM="${1:?windows|macos}"
ARCH="${2:?x64|arm64}"
DEST="${3:?app output dir}"
VERSION="24.24.0"

case "$PLATFORM-$ARCH" in
  windows-x64) FILE="node-v${VERSION}-win-x64.zip"
    SHA256="97cde0e6f2bfc44422cdb37ea507ca06f257b8bd70852ee532d44684e46561fc" ;;
  macos-arm64) FILE="node-v${VERSION}-darwin-arm64.tar.gz"
    SHA256="a729e07b7a04780eaf657544ab0a6d6c25a64a06f835cbc4caf50d9fe4126e14" ;;
  macos-x64)   FILE="node-v${VERSION}-darwin-x64.tar.gz"
    SHA256="584e8ea7a28ae61bd74d550c23883026b6febf7c0def35588a0ff62128875272" ;;
  *) echo "unsupported $PLATFORM-$ARCH" >&2; exit 1 ;;
esac
URL="https://nodejs.org/dist/v${VERSION}/${FILE}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="${ONLY_NODE_CACHE:-$ROOT/.node-cache}"
mkdir -p "$CACHE" "$DEST/node"

if [ ! -f "$CACHE/$FILE" ]; then
  echo "Downloading $URL"
  curl -fL --retry 3 -o "$CACHE/$FILE.part" "$URL"
  mv "$CACHE/$FILE.part" "$CACHE/$FILE"
fi
# sha256sum on Linux/Windows-git-bash, shasum on macOS.
if command -v sha256sum >/dev/null 2>&1; then
  echo "$SHA256  $CACHE/$FILE" | sha256sum -c -
else
  echo "$SHA256  $CACHE/$FILE" | shasum -a 256 -c -
fi

BASE="node-v${VERSION}-$([ "$PLATFORM" = windows ] && echo win || echo darwin)-${ARCH}"
if [ "$PLATFORM" = windows ]; then
  unzip -o -q -j "$CACHE/$FILE" "$BASE/node.exe" "$BASE/LICENSE" -d "$DEST/node"
  mv "$DEST/node/LICENSE" "$DEST/node/NODE-LICENSE.txt"
  ls -lh "$DEST/node/node.exe"
else
  tar -xzf "$CACHE/$FILE" -C "$DEST/node" --strip-components=2 \
    "$BASE/bin/node" "$BASE/LICENSE"
  mv "$DEST/node/LICENSE" "$DEST/node/NODE-LICENSE.txt"
  chmod +x "$DEST/node/node"
  ls -lh "$DEST/node/node"
fi
echo "Bundled Node $VERSION ($PLATFORM-$ARCH) into $DEST/node"
