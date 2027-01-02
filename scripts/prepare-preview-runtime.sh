#!/usr/bin/env bash
# Use the same arm64 macOS 15 libraries on newer Macs and hosted builders.
# Extract only into our own build tree; never change the system Homebrew prefix.
set -euo pipefail
prefix="${BRIDGEVM_PREVIEW_DEPS:-}"
[[ "$prefix" == /* && ! -e "$prefix" && ! -L "$prefix" ]] || {
  echo 'Set BRIDGEVM_PREVIEW_DEPS to a new absolute directory for the preview runtime.' >&2
  exit 2
}
mkdir -p "$(dirname "$prefix")"
work="$(mktemp -d "$(dirname "$prefix")/.preview-build.XXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work"

# Homebrew's anonymous GHCR header. Pin the arm64_sequoia bottle digests, not
# just the formula versions. libtpms: homebrew-core 918b0d7fd69f045c93f45ce5caa3940735c52476.
bottle() {
  local url="https://ghcr.io/v2/homebrew/core/$1/blobs/sha256:$2"
  curl -q -fsSL --proto '=https' --retry 3 -H 'Authorization: Bearer QQ==' "$url" -o bottle.tar.gz
  echo "$2  bottle.tar.gz" | shasum -a 256 -c -
  tar -xzf bottle.tar.gz
}
bottle libepoxy 8567ad4e5598374741b4762cbbff1a2aa57cf97947b4742304c49613b0abd419
bottle libtpms 0439dcadfc4c140158d1a5d7f63c7ffeb3fdc69b4e90943c422e3d5de7664a7e
bottle openssl/3 eb56ed4fdd3af6052b641db5185817375af1549d17ec94cdf081c95e680bfe68

epoxy=libepoxy/1.5.10
tpms=libtpms/0.10.2
crypto=openssl@3/3.5.10
mkdir -p runtime/lib/pkgconfig runtime/include
cp -R "$epoxy/include/epoxy" "$crypto/include/openssl" runtime/include/
install -m 644 "$tpms/LICENSE" "$crypto/LICENSE.txt" runtime/
# pkg-config expands pcfiledir relative to the final location of the file.
sed "s|^prefix=.*|prefix=\${pcfiledir}/../..|" "$epoxy/lib/pkgconfig/epoxy.pc" >runtime/lib/pkgconfig/epoxy.pc
for source in "$epoxy/lib/libepoxy.0.dylib" "$tpms/lib/libtpms.0.dylib" "$crypto/lib/libcrypto.3.dylib"; do
  name="$(basename "$source")"
  dest="runtime/lib/$name"
  install -m 755 "$source" "$dest"
  install_name_tool -id "$prefix/lib/$name" "$dest"
  if [[ "$name" == libtpms.0.dylib ]]; then
    install_name_tool -change '@@HOMEBREW_PREFIX@@/opt/openssl@3/lib/libcrypto.3.dylib' \
      "$prefix/lib/libcrypto.3.dylib" "$dest"
  fi
  codesign --force --sign - "$dest"
done
ln -s libepoxy.0.dylib runtime/lib/libepoxy.dylib
ln -s libcrypto.3.dylib runtime/lib/libcrypto.dylib
mv runtime "$prefix"
