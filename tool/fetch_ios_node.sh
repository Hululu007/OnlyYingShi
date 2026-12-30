#!/usr/bin/env bash
# Fetch pinned digidem/nodejs-mobile iOS NodeMobile.xcframework into
# ios/NodeMobile.xcframework for the build. Same pinned version as
# Android libnode (tool/fetch_android_node.sh) so both mobile ends run
# the identical Node. The ~40MB zip / ~64MB-per-slice framework is NOT
# committed; CI (and local dev) downloads it here, SHA-256 verified.
# Mirror policy: if digidem disappears, re-host this exact zip (same
# SHA-256) somewhere we control and change ONLY the URL below.
set -euo pipefail

VERSION="24.24.0-0"
ZIP="nodejs-mobile-ios-${VERSION}.zip"
URL="https://github.com/digidem/nodejs-mobile/releases/download/v${VERSION}/${ZIP}"
SHA256="79360cec946a2b1f5428da99ed184f21160260b73238a7ec8603a8d79e196341"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CACHE="${ONLY_NODE_CACHE:-$ROOT/.node-cache}"
DEST="$ROOT/ios/NodeMobile.xcframework"
mkdir -p "$CACHE"

if [ ! -f "$CACHE/$ZIP" ]; then
  echo "Downloading $URL"
  curl -fL --retry 3 -o "$CACHE/$ZIP.part" "$URL"
  mv "$CACHE/$ZIP.part" "$CACHE/$ZIP"
fi

if command -v sha256sum >/dev/null 2>&1; then
  echo "$SHA256  $CACHE/$ZIP" | sha256sum -c -
else
  echo "$SHA256  $CACHE/$ZIP" | shasum -a 256 -c -
fi

rm -rf "$CACHE/ios" "$DEST"
mkdir -p "$CACHE/ios"
unzip -o -q "$CACHE/$ZIP" 'NodeMobile.xcframework/*' -d "$CACHE/ios"
cp -R "$CACHE/ios/NodeMobile.xcframework" "$DEST"

# Device slice must exist and carry the node_start entry point the
# Swift bridge binds via @_silgen_name; fail the build loudly here
# instead of shipping an IPA whose Node cannot start.
BIN="$DEST/ios-arm64/NodeMobile.framework/NodeMobile"
test -f "$BIN" || { echo "missing $BIN" >&2; exit 1; }
# strings (not nm): nm cannot read Mach-O on Linux dev boxes and
# would false-fail; the symbol name must appear in the export trie.
if command -v strings >/dev/null 2>&1; then
  # pipefail + grep early-exit SIGPIPEs strings; capture first.
  SYMS="$(strings "$BIN" | grep '_node_start' || true)"
  [ -n "$SYMS" ] || {
    echo "ERROR: NodeMobile device slice has no _node_start symbol" >&2
    exit 1
  }
  echo "node_start symbol OK"
fi
echo "iOS NodeMobile $VERSION ready in $DEST"
