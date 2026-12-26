#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
MACOS_DIR="$ROOT/apps/macos"
DEBUG_ENTITLEMENTS="$MACOS_DIR/HvfRunner.entitlements"
# The release probe runs under the hardened runtime and opens the guest
# microphone's AudioQueue input, so it alone also carries audio-input.
RELEASE_ENTITLEMENTS="$MACOS_DIR/HvfProbe.release.entitlements"
IDENTITY="${BRIDGEVM_CODESIGN_IDENTITY:--}"
CODESIGN_OPTIONS="${BRIDGEVM_HVF_PROBE_CODESIGN_OPTIONS:-}"
RELEASE=0

usage() {
  cat >&2 <<'EOF'
usage: apps/macos/scripts/build-sign-hvf-windows-probe.sh [--release] [--output PATH] [--bundle-frameworks DIR]
       apps/macos/scripts/build-sign-hvf-windows-probe.sh --verify-only PATH

Builds the real hvf_gic_boot_probe used by the installed-Windows wrapper,
signs it with the Apple Hypervisor.framework entitlement, verifies the result,
and prints the signed binary path.

Environment:
  BRIDGEVM_CODESIGN_IDENTITY       codesign identity, defaults to ad-hoc '-'
  BRIDGEVM_HVF_PROBE_ENTITLEMENTS  entitlements plist path; defaults to the
                                    debug plist, or the release plist with
                                    --release
  BRIDGEVM_HVF_PROBE_CODESIGN_OPTIONS
                                    optional codesign --options value; defaults
                                    to runtime with --release
  BRIDGEVM_BUNDLE_3D_STACK=1        with --bundle-frameworks, also bundle the
                                    render server, DXMT and MoltenVK from a full
                                    scripts/build-3d-host-stack.sh prefix
                                    (development builds only)
EOF
}

VERIFY_ONLY=""
OUTPUT=""
BUNDLE_FRAMEWORKS=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --release)
      RELEASE=1
      shift
      ;;
    --output)
      [[ $# -ge 2 ]] || {
        usage
        exit 2
      }
      OUTPUT="$2"
      shift 2
      ;;
    --bundle-frameworks)
      [[ $# -ge 2 ]] || {
        usage
        exit 2
      }
      BUNDLE_FRAMEWORKS="$2"
      shift 2
      ;;
    --verify-only)
      [[ $# -ge 2 ]] || {
        usage
        exit 2
      }
      VERIFY_ONLY="$2"
      shift 2
      ;;
    --help|-h)
      usage
      exit 0
      ;;
    *)
      usage
      exit 2
      ;;
  esac
done

ENTITLEMENTS="${BRIDGEVM_HVF_PROBE_ENTITLEMENTS:-$DEBUG_ENTITLEMENTS}"
if [[ "$RELEASE" == "1" ]]; then
  ENTITLEMENTS="${BRIDGEVM_HVF_PROBE_ENTITLEMENTS:-$RELEASE_ENTITLEMENTS}"
  if [[ "$IDENTITY" != "-" ]]; then
    CODESIGN_OPTIONS="${BRIDGEVM_HVF_PROBE_CODESIGN_OPTIONS:-runtime}"
  fi
fi

# otool paths can contain spaces. Strip its labels and trailing annotations
# rather than selecting a whitespace-delimited field.
linked_dylib() {
  otool -L "$1" | awk -v leaf="$2" 'NR > 1 {
    sub(/^[[:space:]]+/, ""); sub(/ \(compatibility version .*/, "")
    n = split($0, parts, "/")
    if (parts[n] == leaf) print
  }'
}

probe_rpaths() {
  otool -l "$1" | awk '/cmd LC_RPATH/ {
    getline; getline; sub(/^[[:space:]]*path /, ""); sub(/ \(offset [0-9]+\)$/, ""); print
  }'
}

verify_probe() {
  local bin="$1"
  codesign --verify --strict "$bin" >/dev/null 2>&1 || {
    echo "hvf_gic_boot_probe signature verification failed: $bin" >&2
    exit 1
  }
  local required=(com.apple.security.hypervisor)
  [[ "$RELEASE" == "1" ]] && required+=(com.apple.security.device.audio-input)
  codesign -d --entitlements :- "$bin" 2>/dev/null |
    python3 "$ROOT/scripts/verify-signing-entitlements.py" "${required[@]}" --profile "$RELEASE"
  if [[ "$bin" == */Contents/Resources/target/release/examples/hvf_gic_boot_probe ]]; then
    local contents="${bin%/Resources/target/release/examples/hvf_gic_boot_probe}"
    local frameworks="$contents/Frameworks"
    local bundled=("$frameworks/libvirglrenderer.1.dylib")
    if [[ -e "$contents/Helpers/virgl_render_server" ]]; then
      bundled+=("$contents/Helpers/virgl_render_server" "$frameworks/libdxmt-native.dylib" "$frameworks/libMoltenVK.dylib")
      [[ -s "$contents/Resources/vulkan/icd.d/MoltenVK_icd.json" ]] || {
        echo "hvf_gic_boot_probe bundled 3D stack lacks its MoltenVK ICD manifest" >&2
        exit 1
      }
    fi
    local dependency
    for dependency in "${bundled[@]}" "$frameworks/libepoxy.0.dylib"; do
      [[ -f "$dependency" ]] || {
        echo "hvf_gic_boot_probe bundled dependency is missing: $dependency" >&2
        exit 1
      }
      codesign --verify --strict "$dependency" >/dev/null 2>&1 || {
        echo "hvf_gic_boot_probe bundled dependency signature failed: $dependency" >&2
        exit 1
      }
    done
    if otool -L "$bin" "${bundled[@]}" \
      | awk '/^[[:space:]]+\// { print }' \
      | grep -E '/Users/|/opt/homebrew/' >/dev/null; then
      echo "hvf_gic_boot_probe retains a development-host dylib path" >&2
      exit 1
    fi
    # A build-prefix rpath would let dlopen by leaf name (the renderer opens
    # libdxmt-native.dylib that way) load a development copy.
    if probe_rpaths "$bin" | grep -v '^@' >/dev/null; then
      echo "hvf_gic_boot_probe retains an absolute rpath" >&2
      exit 1
    fi
  fi
}

sign_bundled() {
  local codesign_args=(--force --sign "$IDENTITY")
  if [[ -n "$CODESIGN_OPTIONS" ]]; then
    codesign_args+=(--options "$CODESIGN_OPTIONS")
  fi
  codesign "${codesign_args[@]}" "$1" >/dev/null
}

# Development builds only, and only on request: the render server that runs
# Venus and Neptune, DXMT (Direct3D 11 on Metal) and MoltenVK. DXMT is
# LGPL-2.1-or-later; whether a public build carries it, and offers its source,
# is the operator's licensing call, so BRIDGEVM_BUNDLE_3D_STACK stays unset in
# release packaging.
bundle_3d_stack() {
  local prefix="$1"
  local frameworks="$2"
  local contents
  contents="$(dirname "$frameworks")"
  local server="$prefix/libexec/virgl_render_server"
  local icd="$prefix/share/vulkan/icd.d/MoltenVK_icd.json"
  local artifact
  for artifact in "$server" "$prefix/lib/libdxmt-native.dylib" "$prefix/lib/libMoltenVK.dylib" "$icd"; do
    [[ -f "$artifact" ]] || {
      echo "BRIDGEVM_BUNDLE_3D_STACK=1 needs a full scripts/build-3d-host-stack.sh prefix; missing $artifact" >&2
      exit 1
    }
  done
  install -d "$contents/Helpers" "$contents/Resources/vulkan/icd.d" "$contents/Resources/licenses"
  install -m 755 "$server" "$contents/Helpers/virgl_render_server"
  install -m 755 "$prefix/lib/libdxmt-native.dylib" "$prefix/lib/libMoltenVK.dylib" "$frameworks/"
  install_name_tool -id "@rpath/libdxmt-native.dylib" "$frameworks/libdxmt-native.dylib"
  # The render server dlopens DXMT and MoltenVK by leaf name, which dyld also
  # resolves against the executable's rpaths.
  install_name_tool -add_rpath "@executable_path/../Frameworks" "$contents/Helpers/virgl_render_server"
  local bundled_icd="$contents/Resources/vulkan/icd.d/MoltenVK_icd.json"
  sed 's#"\.\./\.\./\.\./lib/libMoltenVK\.dylib"#"../../../Frameworks/libMoltenVK.dylib"#' "$icd" > "$bundled_icd"
  grep -qF '"../../../Frameworks/libMoltenVK.dylib"' "$bundled_icd" || {
    echo "unexpected MoltenVK ICD manifest: $icd" >&2
    exit 1
  }
  local license
  for license in DXMT-LGPL-2.1-or-later.txt LLVM-Apache-2.0-WITH-LLVM-exception.txt \
    MoltenVK-Apache-2.0.txt directx-native-Apache-2.0.txt; do
    install -m 644 "$ROOT/docs/licenses/$license" "$contents/Resources/licenses/$license"
  done
  for artifact in "$frameworks/libdxmt-native.dylib" "$frameworks/libMoltenVK.dylib" \
    "$contents/Helpers/virgl_render_server"; do
    sign_bundled "$artifact"
  done
}

bundle_runtime() {
  local bin="$1"
  local frameworks="$2"
  local virgl_source epoxy_source virgl_name epoxy_name
  virgl_source="$(linked_dylib "$bin" libvirglrenderer.1.dylib)"
  [[ -f "$virgl_source" ]] || {
    echo "hvf_gic_boot_probe libvirglrenderer dependency is missing: ${virgl_source:-<not linked>}" >&2
    exit 1
  }
  epoxy_source="$(linked_dylib "$virgl_source" libepoxy.0.dylib)"
  [[ -f "$epoxy_source" ]] || {
    echo "libvirglrenderer libepoxy dependency is missing: ${epoxy_source:-<not linked>}" >&2
    exit 1
  }
  virgl_name="$(basename "$virgl_source")"
  epoxy_name="$(basename "$epoxy_source")"
  [[ "$virgl_name" == "libvirglrenderer.1.dylib" && "$epoxy_name" == "libepoxy.0.dylib" ]] || {
    echo "unexpected HVF graphics dependency names: $virgl_name $epoxy_name" >&2
    exit 1
  }
  install -d "$frameworks"
  install -m 755 "$virgl_source" "$frameworks/$virgl_name"
  install -m 755 "$epoxy_source" "$frameworks/$epoxy_name"
  install_name_tool -id "@rpath/$virgl_name" "$frameworks/$virgl_name"
  install_name_tool -change "$epoxy_source" "@loader_path/$epoxy_name" "$frameworks/$virgl_name"
  install_name_tool -id "@rpath/$epoxy_name" "$frameworks/$epoxy_name"
  install_name_tool -change "$virgl_source" "@loader_path/../../../../Frameworks/$virgl_name" "$bin"
  # build.rs links the renderer with an rpath to its build prefix.
  if probe_rpaths "$bin" | grep -xF "$(dirname "$virgl_source")" >/dev/null; then
    install_name_tool -delete_rpath "$(dirname "$virgl_source")" "$bin"
  fi
  sign_bundled "$frameworks/$epoxy_name"
  sign_bundled "$frameworks/$virgl_name"
  if [[ "${BRIDGEVM_BUNDLE_3D_STACK:-}" == "1" ]]; then
    bundle_3d_stack "$(dirname "$(dirname "$virgl_source")")" "$frameworks"
  fi
}

if [[ -n "$VERIFY_ONLY" ]]; then
  [[ -x "$VERIFY_ONLY" ]] || {
    echo "hvf_gic_boot_probe is missing or not executable: $VERIFY_ONLY" >&2
    exit 1
  }
  verify_probe "$VERIFY_ONLY"
  printf '%s\n' "$VERIFY_ONLY"
  exit 0
fi

[[ -f "$ENTITLEMENTS" ]] || {
  echo "Entitlements file not found: $ENTITLEMENTS" >&2
  exit 1
}

cargo_args=(build --locked --quiet -p bridgevm-hvf --example hvf_gic_boot_probe --features venus)
if [[ "$RELEASE" == "1" ]]; then
  cargo_args+=(--release)
fi
BIN="$(python3 "$MACOS_DIR/scripts/cargo-built-artifact.py" --root "$ROOT" \
  --target hvf_gic_boot_probe --kind example -- "${cargo_args[@]}")"
codesign_args=(--force --sign "$IDENTITY" --entitlements "$ENTITLEMENTS")
if [[ -n "$CODESIGN_OPTIONS" ]]; then
  codesign_args+=(--options "$CODESIGN_OPTIONS")
fi
codesign "${codesign_args[@]}" "$BIN" >/dev/null

SIGNED_BIN="$BIN"
if [[ -n "$OUTPUT" ]]; then
  install -d "$(dirname "$OUTPUT")"
  install -m 755 "$BIN" "$OUTPUT"
  codesign "${codesign_args[@]}" "$OUTPUT" >/dev/null
  SIGNED_BIN="$OUTPUT"
fi

if [[ -n "$BUNDLE_FRAMEWORKS" ]]; then
  [[ -n "$OUTPUT" ]] || {
    echo "--bundle-frameworks requires --output" >&2
    exit 2
  }
  bundle_runtime "$SIGNED_BIN" "$BUNDLE_FRAMEWORKS"
  codesign "${codesign_args[@]}" "$SIGNED_BIN" >/dev/null
fi

verify_probe "$SIGNED_BIN"
printf '%s\n' "$SIGNED_BIN"
