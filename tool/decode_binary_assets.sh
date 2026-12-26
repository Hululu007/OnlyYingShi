#!/usr/bin/env bash
# Binary assets (icons, gradle wrapper jar) are stored base64 under
# tool/binary-assets/ because the push channel only carries UTF-8 text.
# Run before building from a fresh clone / in CI. Idempotent.
set -euo pipefail
cd "$(dirname "$0")/.."
find tool/binary-assets -name '*.b64' | while read -r f; do
  rel="${f#tool/binary-assets/}"
  target="${rel%.b64}"
  mkdir -p "$(dirname "$target")"
  base64 -d "$f" > "$target"
done
echo "binary assets decoded"
