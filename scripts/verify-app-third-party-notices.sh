#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP="${1:-}"
[[ -n "$APP" && -d "$APP/Contents" ]] || { echo "usage: scripts/verify-app-third-party-notices.sh APP" >&2; exit 2; }
resources="$APP/Contents/Resources"
frameworks="$APP/Contents/Frameworks"
project_license="$resources/LICENSE"
notice="$resources/THIRD-PARTY-NOTICES.md"
[[ -s "$project_license" ]] || { echo "BridgeVM license is missing from the app" >&2; exit 1; }
cmp -s "$ROOT/LICENSE" "$project_license" || { echo "bundled BridgeVM license differs from the repository source" >&2; exit 1; }
[[ -s "$notice" ]] || { echo "third-party notice is missing from the app" >&2; exit 1; }
cmp -s "$ROOT/THIRD-PARTY-NOTICES.md" "$notice" || {
  echo "bundled third-party notice differs from the repository source" >&2
  exit 1
}
"$ROOT/scripts/verify-bundled-firmware-provenance.sh" "$APP"
"$ROOT/scripts/verify-bundled-wimlib-runtime.sh" "$APP"
"$ROOT/apps/macos/scripts/bundle-windows-catalog-verifier.sh" --verify-only "$APP" >/dev/null
for license in virglrenderer-MIT.txt libepoxy-MIT.txt libtpms-LICENSE.txt openssl-Apache-2.0.txt \
  swtpm-BSD-3-Clause.txt; do
  [[ -s "$resources/licenses/$license" ]] || {
    echo "bundled host license is missing: $license" >&2
    exit 1
  }
done
"$ROOT/scripts/verify-rust-dependency-inventory.sh" "$resources/licenses/rust-dependencies.tsv"
"$ROOT/scripts/verify-rust-license-bundle.sh" "$resources/licenses/rust-dependencies.tsv" "$resources/licenses/rust-license-texts.txt"
if find "$APP/Contents" -type f -name '*.a' -print -quit | grep -q .; then
  echo "static archive found in distribution; its licences cannot be checked" >&2
  exit 1
fi
# A release app carries these libraries and nothing else outside our own code: all are permissive.
allowed=' libvirglrenderer.1.dylib libepoxy.0.dylib libtpms.0.dylib libcrypto.3.dylib '
if [[ -e "$APP/Contents/Helpers/virgl_render_server" ]]; then allowed+='libdxmt-native.dylib libMoltenVK.dylib '; fi
while IFS= read -r library; do
  [[ "$allowed" == *" $(basename "$library") "* ]] || {
    echo "the app carries a library THIRD-PARTY-NOTICES.md does not list: ${library#"$APP/"}" >&2
    exit 1
  }
done < <(find "$APP/Contents" -name '*.dylib')
# Development builds packaged with BRIDGEVM_BUNDLE_3D_STACK=1 also carry the
# render server, DXMT and MoltenVK. DXMT is LGPL: it must stay a separate dylib
# that the render server loads by name at runtime.
if [[ -e "$APP/Contents/Helpers/virgl_render_server" ]]; then
  for license in DXMT-LGPL-2.1-or-later.txt LLVM-Apache-2.0-WITH-LLVM-exception.txt \
    MoltenVK-Apache-2.0.txt directx-native-Apache-2.0.txt; do
    [[ -s "$resources/licenses/$license" ]] || {
      echo "bundled 3D stack license is missing: $license" >&2
      exit 1
    }
  done
  if [[ ! -f "$frameworks/libdxmt-native.dylib" || -L "$frameworks/libdxmt-native.dylib" ]] ||
    ! grep -aqF libdxmt-native.dylib "$APP/Contents/Helpers/virgl_render_server"; then
    echo "LGPL component is not a replaceable, runtime-loaded dylib: libdxmt-native.dylib" >&2
    exit 1
  fi
  printf 'lgpl_dynamic_load=libdxmt-native.dylib consumer=Helpers/virgl_render_server\n'
fi
printf 'notice_sha256=%s\n' "$(shasum -a 256 "$notice" | awk '{ print $1 }')"
printf 'framework_count=%s\n' "$(find "$frameworks" -maxdepth 1 -type f -name '*.dylib' | wc -l | tr -d ' ')"
echo 'third_party_notice_gate=pass'
