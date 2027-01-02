#!/usr/bin/env bash
# Copies Homebrew's libtpms (the VM's TPM 2.0) and the libcrypto it needs into the app, with
# their licences. The VMM loads libtpms from there (crates/bridgevm-hvf/src/tpm_libtpms.rs).
set -euo pipefail
APP="${1:-}"
[[ "$APP" == *.app && -d "$APP/Contents" ]] || { echo "usage: apps/macos/scripts/bundle-libtpms.sh APP" >&2; exit 2; }
IDENTITY="${BRIDGEVM_CODESIGN_IDENTITY:--}"
VERSION=0.10.2
FRAMEWORKS="$APP/Contents/Frameworks"
LICENSES="$APP/Contents/Resources/licenses"
if [[ -n "${BRIDGEVM_PREVIEW_DEPS:-}" ]]; then
  tpms="$BRIDGEVM_PREVIEW_DEPS/lib/libtpms.0.dylib"
else
  tpms="$(realpath /opt/homebrew/opt/libtpms/lib/libtpms.0.dylib)"
  [[ "$tpms" == */Cellar/libtpms/$VERSION/* ]] || { echo "packaging needs Homebrew libtpms $VERSION, found $tpms" >&2; exit 1; }
fi

outside() { otool -L "$1" | awk 'NR > 1 { sub(/^[[:space:]]+/, ""); sub(/ \(compatibility version .*/, ""); print }' | grep -Ev '^(/usr/lib/|/System/Library/|@)' | grep -v "/$(basename "$1")\$" || true; }
crypto="$(outside "$tpms")"
if [[ -n "${BRIDGEVM_PREVIEW_DEPS:-}" && "$crypto" != "$BRIDGEVM_PREVIEW_DEPS/lib/libcrypto.3.dylib" ]]; then
  echo "libtpms is not linked to the prepared preview runtime" >&2; exit 1
fi
[[ "$crypto" == */libcrypto.3.dylib && -z "$(outside "$(realpath "$crypto")")" ]] || {
  echo "libtpms needs more than libcrypto: $crypto" >&2
  exit 1
}
install -d "$FRAMEWORKS" "$LICENSES"
install -m 755 "$tpms" "$FRAMEWORKS/libtpms.0.dylib"
install -m 755 "$(realpath "$crypto")" "$FRAMEWORKS/libcrypto.3.dylib"
install -m 644 "${tpms%/lib/*}/LICENSE" "$LICENSES/libtpms-LICENSE.txt"
install -m 644 "$(realpath "$crypto" | sed 's#/lib/[^/]*$##')/LICENSE.txt" "$LICENSES/openssl-Apache-2.0.txt"
install_name_tool -change "$crypto" @loader_path/libcrypto.3.dylib "$FRAMEWORKS/libtpms.0.dylib"
for library in libcrypto.3.dylib libtpms.0.dylib; do
  install_name_tool -id "@rpath/$library" "$FRAMEWORKS/$library"
  if [[ "$IDENTITY" == "-" ]]; then
    codesign --force --sign - "$FRAMEWORKS/$library"
  else
    codesign --force --sign "$IDENTITY" --options runtime --timestamp "$FRAMEWORKS/$library"
  fi
done
