#!/usr/bin/env bash
# Deterministic project check.
#
# The AGENTS.md/CI gate; no live Hypervisor.framework, Windows media or GPU.
#
#   scripts/check-project.sh [--fast]   # --fast is the truth/format subset
set -uo pipefail

# Several contract tests initialize and write their own temporary Git repositories.
# Inherited repository overrides would redirect those operations outside the fixture.
if [[ ${GIT_DIR+x} || ${GIT_WORK_TREE+x} || ${GIT_INDEX_FILE+x} || ${GIT_COMMON_DIR+x} ]]; then
  printf 'Unset Git repository overrides (GIT_DIR, GIT_WORK_TREE, GIT_INDEX_FILE, GIT_COMMON_DIR) before running the project check.\n' >&2
  exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

# Non-login checks can see Homebrew's rustup but not its cargo/rustc proxies.
# Keep the caller's tools first, including in Python and shell subprocesses.
export PATH="$PATH:/usr/sbin:/sbin:${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/opt/rustup/bin"

TOOLCHAIN="${BRIDGEVM_CHECK_TOOLCHAIN:-+1.97.0}"
FAST=0
[[ "${1:-}" == "--fast" ]] && FAST=1

failures=0
declare -a failed_steps=()

step() {
  local name="$1"; shift
  printf '\n=== %s ===\n' "$name"
  if "$@"; then
    printf '%s: PASS\n' "$name"
  else
    printf '%s: FAIL\n' "$name" >&2
    failures=$((failures + 1))
    failed_steps+=("$name")
  fi
}

step "capability registry and landing page" bash -c 'bash scripts/check-capability-registry.sh && python3 scripts/check-landing-page.py'
step "contract and schema json" python3 scripts/check-contract-schema-json.py docs/machine-contract/qemu-virt-deviations.json schemas/bridgevm-capability-v1.json schemas/windows-hvf-3d-off-product-e2e-receipt-v1.json schemas/windows-hvf-import-product-e2e-receipt-v1.json schemas/b8-clean-install-receipt-v1.json
step "contract module validation" python3 tests/integration/contract-schema-json-test.py
step "general preview manifest" python3 scripts/generate-general-preview-manifest.py --self-test
step "documentation system" bash scripts/check-documentation-system.sh
step "documentation references" python3 scripts/check-doc-references.py
step "shell scripts" bash scripts/check-shell-scripts.sh
step "python scripts" python3 scripts/check-python-scripts.py
step "development VM control CLI" python3 tests/integration/vmctl-test.py
step "guest PowerShell 5.1 syntax" pwsh -NoProfile -File scripts/check-guest-powershell.ps1
step "audio result classifiers" bash -c 'python3 scripts/audio-playback-result.py --self-test && python3 tests/integration/audio-playback-host-stats-contract.py && python3 tests/integration/audio-teardown-result-test.py && python3 tests/integration/hda-microphone-live-check-lane-test.py'
step "guest input and bounded output contracts" bash -c 'python3 tests/integration/guest-input-live-cleanup-test.py && python3 tests/integration/guest-input-live-signal-test.py && python3 tests/integration/d4-bounded-output-contract.py && python3 tests/integration/hvf-diagnostic-output-contract.py'
step "workflow yaml" bash -c 'python3 scripts/check-workflow-yaml.py && python3 tests/integration/workflow-yaml-test.py'
step "swift force casts" python3 scripts/check-swift-force-casts.py
step "tests are reachable" python3 scripts/check-tests-are-reachable.py
step "virtio queue narrowing" scripts/check-virtio-queue-narrowing.sh
step "active IOSurface capture" tests/integration/active-iosurface-capture-smoke.py
step "hvf window protocol" scripts/check-hvf-windows-coherence-protocol.sh
step "Windows product contracts" bash -c 'tests/integration/windows-product-e2e-contract-smoke.sh && python3 tests/integration/native-snapshot-export-evidence-contract.py && python3 tests/integration/native-snapshot-export-json-contract.py && scripts/check-selected-windows-media-contracts.sh && scripts/check-retained-windows-contracts.sh && python3 tests/integration/hvf-install-staging-contract.py'
step "attribution honesty" scripts/check-attribution-honesty.sh
step "packaged HVF entitlements" bash -c 'scripts/verify-app-hvf-entitlements.sh --self-test && python3 tests/integration/package-publication-contract.py'
step "install verify" bash -c 'python3 tests/integration/live-installer-dry-run-contract.py && python3 tests/integration/live-installer-launch-contract.py && bash tests/integration/install-verify-smoke.sh && python3 tests/integration/b8-clean-install-tier-contract.py && python3 tests/integration/b8-clean-install-adversarial-contract.py && python3 tests/integration/b8-clean-install-fifo-contract.py'
step "rustfmt" cargo "$TOOLCHAIN" fmt --all --check
if [[ $FAST -eq 1 ]]; then
  printf '\n--- fast subset complete ---\n'
else
  step "clippy (workspace)" cargo "$TOOLCHAIN" clippy --workspace --all-targets --locked -- -D warnings
  step "clippy (venus)" cargo "$TOOLCHAIN" clippy -p bridgevm-hvf --all-targets --features venus --locked -- -D warnings
  step "tests (workspace)" cargo "$TOOLCHAIN" test --workspace --locked
  step "tests (venus lib)" cargo "$TOOLCHAIN" test -p bridgevm-hvf --lib --features venus --locked
  step "tests (probe example)" cargo "$TOOLCHAIN" test -p bridgevm-hvf --features venus --example hvf_gic_boot_probe --locked

  source "$ROOT/scripts/check-project-macos.sh"
fi

printf '\n========================================\n'
if [[ $failures -ne 0 ]]; then
  printf 'project check: FAIL (%d step(s))\n' "$failures" >&2
  printf '  - %s\n' "${failed_steps[@]}" >&2
  exit 1
fi
printf 'project check: PASS\n'
