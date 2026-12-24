#!/usr/bin/env bash
# Produce the curl-installable .tar.gz for a packaged BridgeVM app. A tarball fetched with curl
# carries no com.apple.quarantine, so this is the primary install path without a Developer ID.
set -euo pipefail
[[ $# == 4 && "$1" == --app && "$3" == --output ]] || { echo "usage: $0 --app BridgeVM.app --output OUT.tar.gz" >&2; exit 2; }
APP="$2" OUT="$4"
[[ ! -e "$OUT" && ! -L "$OUT" ]] || { echo "FAIL: output already exists: $OUT" >&2; exit 1; }
mkdir -p "$(dirname "$OUT")"
work="$(mktemp -d "$(dirname "$OUT")/.bridgevm-package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
tar -czf "$work/app.tar.gz" -C "$(dirname "$APP")" "$(basename "$APP")"
# Verify what a user will unpack, not the input.
tar -xzf "$work/app.tar.gz" -C "$work"
codesign --verify --deep --strict "$work/$(basename "$APP")"
mv "$work/app.tar.gz" "$OUT"
shasum -a 256 "$OUT"
