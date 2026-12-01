#!/bin/bash
# Fetches nxnative at the commit pinned in nxnative.lock into ./nxnative and applies patches/*.patch in order.
# Works on macOS, Linux and Git Bash on Windows. Fails if the checkout does not match the lock or a patch does not apply.
set -euo pipefail
here=$(cd "$(dirname "$0")/.." && pwd)
sha=$(tr -d ' \r\n' < "$here/nxnative.lock")
dst=${1:-$here/nxnative}
if [ ! -d "$dst/.git" ]; then
  git init -q "$dst"
  git -C "$dst" remote add origin https://github.com/seedds/nxnative.git
fi
git -C "$dst" -c core.autocrlf=false fetch -q --depth 1 origin "$sha"
git -C "$dst" -c core.autocrlf=false checkout -q --force FETCH_HEAD
git -C "$dst" clean -qfdx
[ "$(git -C "$dst" rev-parse HEAD)" = "$sha" ] || { echo "nxnative is not at $sha"; exit 1; }
for p in "$here"/patches/*.patch; do
  git -C "$dst" apply --check "$p"
  git -C "$dst" apply "$p"
  echo "applied $(basename "$p")"
done
echo "nxnative $sha ready in $dst"
