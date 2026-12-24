#!/usr/bin/env bash
# Produce a compressed .dmg for a packaged BridgeVM app. A browser download of it is quarantined,
# so docs/install.md walks through the one-time "Open Anyway".
set -euo pipefail
[[ $# == 4 && "$1" == --app && "$3" == --output ]] || { echo "usage: $0 --app BridgeVM.app --output OUT.dmg" >&2; exit 2; }
APP="$2" OUT="$4"
[[ ! -e "$OUT" && ! -L "$OUT" ]] || { echo "FAIL: output already exists: $OUT" >&2; exit 1; }
codesign --verify --deep --strict "$APP"
mkdir -p "$(dirname "$OUT")"
work="$(mktemp -d "$(dirname "$OUT")/.bridgevm-package.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir "$work/volume"
cp -R "$APP" "$work/volume/"
ln -s /Applications "$work/volume/Applications"
hdiutil create -volname BridgeVM -srcfolder "$work/volume" -format UDZO "$work/app.dmg"
# A freshly made image is sometimes still busy on hosted runners; only that error is retried.
for delay in 0.5 1 last; do
  if hdiutil verify "$work/app.dmg" 2> "$work/error"; then break; fi
  cat "$work/error" >&2
  [[ "$delay" != last ]] && grep -Fq 'Resource temporarily unavailable' "$work/error" || exit 1
  sleep "$delay"
done
mv "$work/app.dmg" "$OUT"
shasum -a 256 "$OUT"
