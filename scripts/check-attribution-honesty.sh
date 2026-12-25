#!/usr/bin/env bash
# Licence obligations and provenance claims that can be checked from the tree.
# scripts/verify-app-third-party-notices.sh checks a built app.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
errors=0
fail() { echo "$1" >&2; errors=$((errors + 1)); }

[[ -s LICENSE ]] || fail "LICENSE is missing"
for required in "## Provenance of BridgeVM's own code" "## Guest operating systems"; do
  grep -qF "$required" THIRD-PARTY-NOTICES.md || fail "THIRD-PARTY-NOTICES.md no longer contains: $required"
done

# BridgeVM redistributes no guest OS.
images=$(git ls-files | grep -Ei '\.(iso|vhdx?|wim|esd)$' || true)
[[ -z "$images" ]] || fail "an operating-system image is tracked in git: $images"

# Naming another VMM is fine; claiming to be derived from one is not.
claims=$(git grep -niE '(derived from|based on|ported from|adapted from|copied from|borrowed from|taken from|fork of)[^.]{0,40}\b(qemu|crosvm|utm|parallels|vmware|virtualbox|bochs|xen)\b' \
  -- '*.rs' '*.swift' '*.md' ':!THIRD-PARTY-NOTICES.md' || true)
[[ -z "$claims" ]] || fail "a file claims BridgeVM code derives from another product: $claims"

for text in docs/licenses/virglrenderer-MIT.txt docs/licenses/libepoxy-MIT.txt \
  docs/licenses/Mesa-patched-files-MIT.txt docs/licenses/DXVK-zlib.txt \
  docs/licenses/swtpm-BSD-3-Clause.txt docs/licenses/virtio-win-BSD-3-Clause.txt crates/bridgevm-hvf/firmware/edk2-licenses.txt \
  docs/licenses/DXMT-LGPL-2.1-or-later.txt docs/licenses/LLVM-Apache-2.0-WITH-LLVM-exception.txt \
  docs/licenses/MoltenVK-Apache-2.0.txt docs/licenses/directx-native-Apache-2.0.txt; do
  [[ -s "$text" ]] || fail "a promised licence text is missing: $text"
done

! grep -E '^[[:space:]]*"(A?GPL|LGPL|MPL)-' deny.toml || fail "deny.toml allows a copyleft licence for statically linked crates"
scripts/check-third-party-patch-registry.sh || fail "third-party patch registry failed"

[[ $errors -eq 0 ]] || { echo "attribution: FAIL ($errors)" >&2; exit 1; }
echo "attribution: PASS"
