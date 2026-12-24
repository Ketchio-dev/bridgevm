#!/usr/bin/env bash
# THIRD-PARTY-PATCHES.tsv lists every patch we carry, with its upstream
# revision, licence text and exact bytes; the notices name what we build.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
registry=THIRD-PARTY-PATCHES.tsv
errors=0
fail() { echo "$1" >&2; errors=$((errors + 1)); }
sha() { shasum -a 256 "$1" | cut -d' ' -f1; }

difference=$(comm -3 <(git ls-files '*.patch' '*.diff' | sort) <(tail -n +2 "$registry" | cut -f1 | sort))
[[ -z "$difference" ]] || fail "tracked patches and registry rows differ: $difference"

while IFS=$'\t' read -r patch component revision license scope _ license_text license_sha patch_sha; do
  [[ -n "$component" && -n "$license" && "$revision" =~ ^[0-9a-f]{40}$ ]] || fail "incomplete registry row: $patch"
  [[ "$(sha "$patch")" == "$patch_sha" ]] || fail "patch digest is stale: $patch"
  [[ "$(sha "$license_text")" == "$license_sha" ]] || fail "licence digest is stale: $license_text"
  case $scope in
    product-bundled) ;;
    internal-validation-only)
      users=$(git grep -lF "$(basename "$patch")" -- .github apps packaging scripts ':!scripts/patches' || true)
      [[ -z "$users" ]] || fail "internal-only patch is used by a build: $patch ($users)" ;;
    *) fail "unknown distribution scope: $patch ($scope)" ;;
  esac
done < <(tail -n +2 "$registry")

# The host 3D stack is built unpatched from pinned commits.
for pin in VIRGL_COMMIT DXMT_COMMIT MOLTENVK_COMMIT LLVM_COMMIT; do
  commit=$(sed -n "s/^readonly $pin=\([0-9a-f]\{40\}\).*/\1/p" scripts/build-3d-host-stack.sh)
  [[ -n "$commit" ]] && grep -qF "$commit" THIRD-PARTY-NOTICES.md || fail "THIRD-PARTY-NOTICES.md does not name the built $pin $commit"
done

[[ $errors -eq 0 ]] || { echo "third-party patch registry: FAIL ($errors)" >&2; exit 1; }
echo "third-party patch registry: PASS"
