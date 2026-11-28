#!/usr/bin/env bash
# Check what scripts/build-3d-host-stack.sh installs for the Rust venus feature.
set -euo pipefail

BRIDGEVM_3D_DIR="${BRIDGEVM_3D_DIR:-"$HOME/BridgeVM/3d"}"
BRIDGEVM_VENUS_PREFIX="${BRIDGEVM_VENUS_PREFIX:-"$BRIDGEVM_3D_DIR/prefix"}"

lib_path="$BRIDGEVM_VENUS_PREFIX/lib/libvirglrenderer.dylib"
[[ -f "$lib_path" ]] || { echo "FAIL: missing $lib_path" >&2; exit 1; }

otool -L "$lib_path"
# Read all of nm's output: grep -q would exit at the first match and fail the
# pipeline (pipefail) with a broken pipe.
exports="$(nm -U "$lib_path" | awk '{print $NF}')"
grep -Fxq _virgl_renderer_init <<<"$exports" || {
  echo "FAIL: $lib_path does not export virgl_renderer_init" >&2
  exit 1
}

server_path="$BRIDGEVM_VENUS_PREFIX/libexec/virgl_render_server"
[[ -x "$server_path" ]] || { echo "FAIL: missing executable $server_path" >&2; exit 1; }

vkr_count="$(nm -U "$server_path" | grep -c 'vkr_' || true)"
((vkr_count > 100)) || {
  echo "FAIL: expected >100 vkr_ symbols in $server_path, found $vkr_count" >&2
  exit 1
}

printf 'PASS: native Venus artifacts\n'
printf '  library: %s\n' "$lib_path"
printf '  render server: %s\n' "$server_path"
printf '  vkr_ symbols: %s\n' "$vkr_count"
