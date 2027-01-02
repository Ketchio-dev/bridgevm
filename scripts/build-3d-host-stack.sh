#!/usr/bin/env bash
# Build BridgeVM's host 3D stack from pinned sources:
#   virglrenderer  Venus (Vulkan) and Neptune (Direct3D forwarding) with the
#                  process render server; linked by the VMM
#   LLVM 15.0.7    static, build-time only; DXMT's shader converter links it
#   DXMT           libdxmt-native.dylib, Direct3D 11 on Metal for Neptune
#   MoltenVK       libMoltenVK.dylib, Vulkan on Metal for Venus
# --renderer-only builds just virglrenderer, which is all the Rust build needs
# to link. Finished stages are skipped, so rerunning is cheap.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
usage: scripts/build-3d-host-stack.sh [--renderer-only]

Environment:
  BRIDGEVM_3D_DIR        sources, build trees and toolchains (default ~/BridgeVM/3d)
  BRIDGEVM_VENUS_PREFIX  install prefix (default $BRIDGEVM_3D_DIR/prefix)
  BRIDGEVM_PREVIEW_DEPS  runtime prepared by scripts/prepare-preview-runtime.sh
EOF
}

RENDERER_ONLY=0
case "${1:-}" in
  "") ;;
  --renderer-only) RENDERER_ONLY=1 ;;
  -h|--help) usage; exit 0 ;;
  *) usage; exit 2 ;;
esac

BRIDGEVM_3D_DIR="${BRIDGEVM_3D_DIR:-$HOME/BridgeVM/3d}"
PREFIX="${BRIDGEVM_VENUS_PREFIX:-$BRIDGEVM_3D_DIR/prefix}"
SRC="$BRIDGEVM_3D_DIR/src"
BUILD="$BRIDGEVM_3D_DIR/build"
LLVM_PREFIX="$BRIDGEVM_3D_DIR/toolchains/llvm-15.0.7"
# The app's minimum macOS. MoltenVK's Xcode project sets its own (lower) one.
export MACOSX_DEPLOYMENT_TARGET=15.0

readonly VIRGL_URL=https://github.com/utmapp/virglrenderer.git
readonly VIRGL_COMMIT=dd0652b13e589c4c124ea79123a3adcd85173f4f
readonly LLVM_URL=https://github.com/llvm/llvm-project.git
readonly LLVM_COMMIT=8dfdcc7b7bf66834a761bd8de445840ef68e4d1a # llvmorg-15.0.7
readonly DXMT_URL=https://github.com/utmapp/dxmt.git
readonly DXMT_COMMIT=1fe2e752c98207518a99c9322482f63ebb9f0232
readonly MOLTENVK_URL=https://github.com/utmapp/MoltenVK.git
readonly MOLTENVK_COMMIT=b5680e33d7dca891667adea0b4c35ffe905d1a66

VIRGL_OPTIONS=(
  -Dplatforms= -Dvtest=false -Dvenus=true -Dneptune=true -Dcheck-gl-errors=false
  -Drender-server-mode=process -Drender-server-worker=process
)

log() { printf 'build-3d-host-stack: %s\n' "$*"; }
die() { printf 'build-3d-host-stack: %s\n' "$*" >&2; exit 1; }

# Each stage leaves a stamp naming what it built; a matching stamp plus the
# stage's output means the stage is finished.
done_already() { # name key output
  [[ -e "$3" && "$(cat "$BUILD/$1.done" 2>/dev/null)" == "$2" ]] && log "$1 is up to date"
}
mark_done() { printf '%s\n' "$2" > "$BUILD/$1.done"; }

# Clone or fetch NAME at COMMIT and refuse anything else.
checkout() { # name url commit
  local dir="$SRC/$1"
  if [[ ! -d "$dir/.git" ]]; then
    git init -q "$dir"
    git -C "$dir" remote add origin "$2"
  fi
  if [[ "$(git -C "$dir" rev-parse -q --verify HEAD || true)" != "$3" ]]; then
    log "fetching $1 $3"
    git -C "$dir" fetch -q --depth 1 origin "$3"
    git -C "$dir" checkout -q --detach FETCH_HEAD
  fi
  [[ "$(git -C "$dir" rev-parse HEAD)" == "$3" ]] || die "$dir is not at the pinned commit $3"
  git -C "$dir" diff --quiet HEAD || die "$dir has local changes; discard them or delete the checkout"
}

missing=()
for tool in git meson ninja pkg-config python3; do
  command -v "$tool" >/dev/null || missing+=("$tool")
done
((${#missing[@]} == 0)) || die "missing tools: ${missing[*]} (brew install meson ninja pkgconf)"
if [[ -n "${BRIDGEVM_PREVIEW_DEPS:-}" ]]; then
  [[ -f "$BRIDGEVM_PREVIEW_DEPS/lib/pkgconfig/epoxy.pc" ]] || die "run scripts/prepare-preview-runtime.sh first"
  export PKG_CONFIG_PATH="$BRIDGEVM_PREVIEW_DEPS/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
fi
pkg-config --exists epoxy || die "libepoxy is missing (brew install libepoxy)"
python3 -c 'import yaml' 2>/dev/null ||
  die "python3 cannot import yaml (python3 -m pip install --break-system-packages pyyaml)"
# Venus loads Vulkan at runtime; the build needs only the headers.
VULKAN_INCLUDE="$(brew --prefix vulkan-headers 2>/dev/null || true)/include"
[[ -f "$VULKAN_INCLUDE/vulkan/vulkan.h" ]] || die "Vulkan headers are missing (brew install vulkan-headers)"
if ((!RENDERER_ONLY)); then
  command -v cmake >/dev/null || die "cmake is missing (brew install cmake)"
  xcrun --find xcodebuild >/dev/null 2>&1 ||
    die "the full stack needs Xcode; set DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer"
  xcrun metal --version >/dev/null 2>&1 ||
    die "the Metal toolchain is missing; run: xcodebuild -downloadComponent MetalToolchain"
fi

mkdir -p "$SRC" "$BUILD" "$PREFIX"

build_virglrenderer() {
  local key
  key="$VIRGL_COMMIT ${VIRGL_OPTIONS[*]} $MACOSX_DEPLOYMENT_TARGET $(pkg-config --modversion epoxy) ${BRIDGEVM_PREVIEW_DEPS:-}"
  done_already virglrenderer "$key" "$PREFIX/libexec/virgl_render_server" && return
  checkout virglrenderer "$VIRGL_URL" "$VIRGL_COMMIT"
  rm -rf "$BUILD/virglrenderer"
  # Header padding lets the app packager rewrite install names and add rpaths.
  CPPFLAGS="-I$VULKAN_INCLUDE" OBJCFLAGS="-I$VULKAN_INCLUDE" LDFLAGS="-Wl,-headerpad_max_install_names" \
    meson setup "$BUILD/virglrenderer" "$SRC/virglrenderer" \
    --prefix "$PREFIX" --buildtype release "${VIRGL_OPTIONS[@]}"
  meson compile -C "$BUILD/virglrenderer"
  meson install -C "$BUILD/virglrenderer" --quiet
  mark_done virglrenderer "$key"
}

build_llvm() {
  local key="$LLVM_COMMIT $MACOSX_DEPLOYMENT_TARGET"
  done_already llvm "$key" "$LLVM_PREFIX/lib/libLLVMCore.a" && return
  checkout llvm-project "$LLVM_URL" "$LLVM_COMMIT"
  rm -rf "$BUILD/llvm"
  cmake -G Ninja -S "$SRC/llvm-project/llvm" -B "$BUILD/llvm" \
    -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_PREFIX="$LLVM_PREFIX" \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DLLVM_HOST_TRIPLE=arm64-apple-darwin \
    -DCMAKE_OSX_DEPLOYMENT_TARGET="$MACOSX_DEPLOYMENT_TARGET" \
    -DLLVM_TARGETS_TO_BUILD= -DLLVM_ENABLE_ASSERTIONS=OFF \
    -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_BUILD_TOOLS=OFF -DLLVM_INCLUDE_TESTS=OFF \
    -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF
  cmake --build "$BUILD/llvm"
  cmake --install "$BUILD/llvm" >/dev/null
  mark_done llvm "$key"
}

build_dxmt() {
  local key="$DXMT_COMMIT $LLVM_COMMIT $MACOSX_DEPLOYMENT_TARGET"
  done_already dxmt "$key" "$PREFIX/lib/libdxmt-native.dylib" && return
  checkout dxmt "$DXMT_URL" "$DXMT_COMMIT"
  git -C "$SRC/dxmt" submodule update --init --recursive
  rm -rf "$BUILD/dxmt"
  meson setup "$BUILD/dxmt" "$SRC/dxmt" \
    --prefix "$PREFIX" --buildtype release -Dnative_llvm_path="$LLVM_PREFIX"
  meson compile -C "$BUILD/dxmt"
  meson install -C "$BUILD/dxmt" --quiet
  mark_done dxmt "$key"
}

build_moltenvk() {
  local key="$MOLTENVK_COMMIT"
  local icd="$PREFIX/share/vulkan/icd.d/MoltenVK_icd.json"
  done_already moltenvk "$key" "$icd" && return
  checkout MoltenVK "$MOLTENVK_URL" "$MOLTENVK_COMMIT"
  # MoltenVK builds in its own tree and fetches its pinned dependencies.
  (cd "$SRC/MoltenVK" && ./fetchDependencies --macos && make macos)
  local package="$SRC/MoltenVK/Package/Release/MoltenVK/dynamic/dylib/macOS"
  install -d "$PREFIX/lib" "$(dirname "$icd")"
  install -m 755 "$package/libMoltenVK.dylib" "$PREFIX/lib/libMoltenVK.dylib"
  sed 's#"\./libMoltenVK\.dylib"#"../../../lib/libMoltenVK.dylib"#' "$package/MoltenVK_icd.json" > "$icd"
  grep -qF '"../../../lib/libMoltenVK.dylib"' "$icd" || die "unexpected MoltenVK ICD manifest: $package/MoltenVK_icd.json"
  mark_done moltenvk "$key"
}

build_virglrenderer
if ((!RENDERER_ONLY)); then
  build_llvm
  build_dxmt
  build_moltenvk
fi
log "installed into $PREFIX"
