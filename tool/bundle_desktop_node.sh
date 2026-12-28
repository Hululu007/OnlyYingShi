#!/usr/bin/env bash
# Bundle the official Node.js single binary next to the desktop app.
# Usage: bundle_desktop_node.sh <windows|macos> <x64|arm64> <app-output-dir>
#   windows: <dir>/node/node.exe   (dir = build/windows/x64/runner/Release)
#   macos:   <dir>/node/node       (dir = .../OnlyYingShi.app/Contents/MacOS)
#            LICENSE -> ../Resources/NODE-LICENSE.txt (NOT MacOS/: codesign
#            treats any file under MacOS/ as a subcomponent that must be
#            signed, and a text file fails ad-hoc re-sign with
#            "code object is not signed at all" — Mac CI 2026-12-28).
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

# Extract node.exe + LICENSE (flat) from the Windows zip. Git Bash on
# CI runners has no unzip, so use a fallback chain: real Python
# (py launcher, then python3, then python - each probed, because the
# Microsoft Store placeholder stubs fail the probe), PowerShell
# Expand-Archive, 7z, and finally unzip where it exists.
extract_windows_node() {
  local zip="$CACHE/$FILE" out="$DEST/node"
  local members=("$BASE/node.exe" "$BASE/LICENSE")

  local py_cmd=()
  if command -v py >/dev/null 2>&1 && py -3 -c 'import zipfile' >/dev/null 2>&1; then
    py_cmd=(py -3)
  elif command -v python3 >/dev/null 2>&1 && python3 -c 'import zipfile' >/dev/null 2>&1; then
    py_cmd=(python3)
  elif command -v python >/dev/null 2>&1 && python -c 'import zipfile' >/dev/null 2>&1; then
    py_cmd=(python)
  fi
  if [ "${#py_cmd[@]}" -gt 0 ]; then
    "${py_cmd[@]}" - "$zip" "$out" "${members[@]}" <<'PYEOF'
import os, shutil, sys, zipfile
zip_path, out, members = sys.argv[1], sys.argv[2], sys.argv[3:]
os.makedirs(out, exist_ok=True)
with zipfile.ZipFile(zip_path) as zf:
    names = set(zf.namelist())
    for member in members:
        if member not in names:
            sys.exit(f"missing {member} in {zip_path}")
        with zf.open(member) as src, open(os.path.join(out, os.path.basename(member)), "wb") as dst:
            shutil.copyfileobj(src, dst)
PYEOF
    return
  fi

  local ps=""
  if command -v powershell >/dev/null 2>&1; then ps="powershell";
  elif command -v pwsh >/dev/null 2>&1; then ps="pwsh"; fi
  if [ -n "$ps" ]; then
    local win_zip="$zip" win_tmp
    if command -v cygpath >/dev/null 2>&1; then win_zip="$(cygpath -w "$zip")"; fi
    local tmp
    tmp="$(mktemp -d)"
    win_tmp="$tmp"
    if command -v cygpath >/dev/null 2>&1; then win_tmp="$(cygpath -w "$tmp")"; fi
    "$ps" -NoProfile -NonInteractive -Command \
      "Expand-Archive -LiteralPath '$win_zip' -DestinationPath '$win_tmp' -Force"
    mv "$tmp/$BASE/node.exe" "$tmp/$BASE/LICENSE" "$out/"
    rm -rf "$tmp"
    return
  fi

  if command -v 7z >/dev/null 2>&1; then
    7z e -y -bso0 -bsp0 -o"$out" "$zip" "${members[@]}" >/dev/null
    return
  fi
  if command -v 7za >/dev/null 2>&1; then
    7za e -y -bso0 -bsp0 -o"$out" "$zip" "${members[@]}" >/dev/null
    return
  fi
  if command -v unzip >/dev/null 2>&1; then
    unzip -o -q -j "$zip" "${members[@]}" -d "$out"
    return
  fi
  echo "no zip extractor found (need python, PowerShell, 7z or unzip)" >&2
  exit 1
}

if [ "$PLATFORM" = windows ]; then
  extract_windows_node
  mv "$DEST/node/LICENSE" "$DEST/node/NODE-LICENSE.txt"
  ls -lh "$DEST/node/node.exe"
else
  # Do NOT use --strip-components here: "$BASE/bin/node" has 3 path
  # components but "$BASE/LICENSE" has only 2, so --strip-components=2
  # silently drops LICENSE and the mv below fails (Mac CI 2026-12-28).
  # Extract both members unstripped into a staging dir, then move flat.
  staging="$(mktemp -d)"
  tar -xzf "$CACHE/$FILE" -C "$staging" "$BASE/bin/node" "$BASE/LICENSE"
  test -f "$staging/$BASE/bin/node" || { echo "missing $BASE/bin/node in $FILE" >&2; rm -rf "$staging"; exit 1; }
  test -f "$staging/$BASE/LICENSE" || { echo "missing $BASE/LICENSE in $FILE" >&2; rm -rf "$staging"; exit 1; }
  mv "$staging/$BASE/bin/node" "$DEST/node/node"
  # LICENSE goes to Contents/Resources, never Contents/MacOS (see header:
  # codesign --verify --deep --strict rejects unsigned text under MacOS/).
  RESOURCES="$(dirname "$DEST")/Resources"
  mkdir -p "$RESOURCES"
  mv "$staging/$BASE/LICENSE" "$RESOURCES/NODE-LICENSE.txt"
  # Drop a stale copy from pre-fix bundles so re-runs stay signable.
  rm -f "$DEST/node/NODE-LICENSE.txt"
  rm -rf "$staging"
  chmod +x "$DEST/node/node"
  ls -lh "$DEST/node/node" "$RESOURCES/NODE-LICENSE.txt"
fi
echo "Bundled Node $VERSION ($PLATFORM-$ARCH) into $DEST/node"
