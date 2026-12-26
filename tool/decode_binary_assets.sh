#!/usr/bin/env bash
# Binary assets (icons, gradle wrapper jar) are stored base64 under
# tool/binary-assets/ because the push channel only carries UTF-8 text.
# Run before building from a fresh clone / in CI. Idempotent.
#
# Root cause of the Windows CI failure (run 51970259535): the repo had no
# .gitattributes, so the Windows checkout converted the .b64 files to CRLF.
# GNU base64 (Git Bash / Linux) treats the CR in CRLF as invalid input and
# exits with "base64: invalid input", while the Ubuntu checkout kept LF and
# passed. Fixed at the source by .gitattributes pinning *.b64 (and *.sh)
# to eol=lf; the tr below additionally strips CR so a checkout that still
# has CRLF (old clone, autocrlf override) decodes correctly everywhere.
# tr/find/base64 exist in Git Bash, Linux and macOS, so no Python
# interpreter name differences (python3/python/py) are involved.
set -euo pipefail
cd "$(dirname "$0")/.."
find tool/binary-assets -name '*.b64' -print0 |
while IFS= read -r -d '' f; do
  rel="${f#tool/binary-assets/}"
  target="${rel%.b64}"
  mkdir -p "$(dirname "$target")"
  tr -d '\r' < "$f" | base64 -d > "$target"
done
echo "binary assets decoded"
