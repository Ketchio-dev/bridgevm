# Check Fedora OpenGL against a private Venus stack

These two patches are for **internal validation only**. Never use the resulting
prefix for app packaging, releases or public CI artifacts. Neither the product
build nor the regular host stack builder applies them. Use a separate scratch
directory and discard it after testing.

On the pinned MoltenVK build, Zink can request host transfers for an optimal
depth/stencil image, then find no usable memory type. The format patch stops
offering that unsupported transfer, leaving GPU depth attachments in private
memory. It does not enable CPU access to combined Metal depth/stencil textures.
The compiler patch handles a single uniform descriptor containing packed 32-bit
words. It separates the descriptor count from the word count, carries both
bounds through split access chains, and keeps the zero check on repeated loads.
It does not implement arbitrary buffer layouts or geometry shader translation.

## Build an isolated copy

Start from a clean, complete [pinned stack](../install.md) built on Apple
silicon with Xcode. Set `BRIDGEVM_3D_DIR` to its build root, `BRIDGEVM_VENUS_PREFIX`
to its installed prefix, and `SCRATCH` to a separate existing APFS directory.
Run from the repository root. The patches have zero lines of context; check
both source revisions and use the clean copied indexes, not a working tree
with local changes. Rebuild SPIRV-Cross first: MoltenVK links its packaged
archive, not the adjacent C++ sources.

```bash
set -eu
scripts/check-third-party-patch-registry.sh
patches="$PWD/scripts/patches"
work=$(mktemp -d "$SCRATCH/venus-check.XXXXXXXX")
echo "Private validation directory: $work"
cp -cR "$BRIDGEVM_3D_DIR/src/MoltenVK" "$work/MoltenVK"
cp -cR "$BRIDGEVM_VENUS_PREFIX" "$work/prefix"
(
  cd "$work/MoltenVK"
  # Both upstream revisions are pinned: utmapp/MoltenVK and utmapp/SPIRV-Cross.
  test "$(git rev-parse HEAD)" = b5680e33d7dca891667adea0b4c35ffe905d1a66
  test "$(git -C External/SPIRV-Cross rev-parse HEAD)" = 84173e8d2ba913b65276062d90e8c19dcbc0136d
  git diff --quiet HEAD
  git -C External/SPIRV-Cross diff --quiet HEAD
  git apply --index --unidiff-zero "$patches/moltenvk-depth-host-transfer.patch"
  git -C External/SPIRV-Cross apply --index --unidiff-zero "$patches/spirv-cross-zink-uniform.patch"
  xcodebuild -jobs 4 -project ExternalDependencies.xcodeproj -scheme SPIRV-Cross-macOS \
    -destination generic/platform=macOS -configuration Release -derivedDataPath "$work/cross" build
  cp "$work/cross/Build/Products/Release/libSPIRVCross.a" \
    External/build/Release/SPIRVCross.xcframework/macos-arm64_x86_64/libSPIRVCross.a
  lib=Package/Release/MoltenVK/dynamic/dylib/macOS/libMoltenVK.dylib
  rm -f "$lib"
  xcodebuild -jobs 4 -project MoltenVKPackaging.xcodeproj -scheme 'MoltenVK Package (macOS only)' \
    -destination generic/platform=macOS -configuration Release -derivedDataPath "$work/mvk" build
  install -m755 "$lib" "$work/prefix/lib/libMoltenVK.dylib"
)
```

## Verify the guest path

The optional guest checks require [the Fedora depth and uniform probes](https://github.com/Ketchio-dev/bridgevm/pull/1534)
(revision `555e6f14e506673ba886fa083f11037579e37a74` or a checkout containing
those changes). Older harnesses ignore these options and can report success
without exercising either fix. Run the following from the checkout containing
the probes, in the same shell as the private build.

Use the [Fedora smoke](../../scripts/linux/fedora-smoke.sh) with a trusted,
unbooted Fedora 45 ARM64 raw image and signed Venus probe. Pass the private
prefix as the last argument only. Keep the normal prefix unchanged. The two
optional GL checks require the depth-on and depth-off results to differ, and
all 24,576 pixels across six frames to match as a vertex uniform moves a
triangle. Vulkan depth checks also need `glslangValidator` on the host.

```bash
grep -q BRIDGEVM_LINUX_ZINK_UNIFORM scripts/linux/fedora-smoke.sh || exit 1
BRIDGEVM_LINUX_ZINK_DEPTH=1 BRIDGEVM_LINUX_ZINK_UNIFORM=1 BRIDGEVM_LINUX_VENUS_DEPTH=1 \
  scripts/linux/fedora-smoke.sh --desktop --devices "$FEDORA_RAW" "$PROBE" "$SCRATCH" "$work/prefix"
```

Expect both Vulkan depth formats, the GL depth control and the six uniform
frames in the output. These are offscreen checks, not an application
compatibility or performance result. Remove only the printed private directory
once the probe has exited.
