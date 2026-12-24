#!/usr/bin/env bash
# The project check: no live Hypervisor.framework, Windows media or GPU.
#
#   scripts/check-project.sh           # everything
#   scripts/check-project.sh --fast    # no Rust or Swift builds beyond the contracts, which open apps and attach disk images
#   scripts/check-project.sh --repo    # only the checks that also run on Linux
set -uo pipefail

# Several contract tests write their own temporary Git repositories.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR
cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit 1

# Non-login shells can see Homebrew's rustup but not its cargo/rustc proxies.
export PATH="$PATH:/usr/sbin:/sbin:${CARGO_HOME:-$HOME/.cargo}/bin:/opt/homebrew/opt/rustup/bin"
TOOLCHAIN="${BRIDGEVM_CHECK_TOOLCHAIN:-+1.97.0}"

failed=()
step() {
  local name="$1"; shift
  printf '\n=== %s ===\n' "$name"
  "$@" || { printf '%s: FAIL\n' "$name" >&2; failed+=("$name"); }
}
finish() {
  if [[ ${#failed[@]} -ne 0 ]]; then
    printf '\nproject check: FAIL\n' >&2
    printf '  - %s\n' "${failed[@]}" >&2
    exit 1
  fi
  printf '\nproject check: PASS\n'
  exit 0
}
no_home_paths() { # one once filled in the installer ISO field
  ! grep -rnE '"/Users/[^"]' --include='*.swift' apps/macos/Sources | grep -v '"/Users/me/'
}

step "capability claims" python3 scripts/render-capability-status.py --check
step "graphics compatibility claims" python3 scripts/render-graphics-compatibility.py --check
step "documentation" bash scripts/check-documentation-system.sh
step "attribution" bash scripts/check-attribution-honesty.sh
step "install bootstrap" bash scripts/check-install-bootstrap.sh
step "shell scripts" bash scripts/check-shell-scripts.sh
step "python syntax" env PYTHONPYCACHEPREFIX="${TMPDIR:-/tmp}/bridgevm-pycache" python3 -m compileall -q scripts tests apps/macos/scripts
step "guest PowerShell 5.1 syntax" pwsh -NoProfile -File scripts/check-guest-powershell.ps1
step "no home paths in the app" no_home_paths
[[ "${1:-}" != --repo ]] || finish

step "rustfmt" cargo "$TOOLCHAIN" fmt --all --check
step "contracts" bash scripts/run-contracts.sh
[[ "${1:-}" != --fast ]] || finish

step "clippy (workspace)" cargo "$TOOLCHAIN" clippy --workspace --all-targets --locked -- -D warnings
step "clippy (venus)" cargo "$TOOLCHAIN" clippy -p bridgevm-hvf --all-targets --features venus --locked -- -D warnings
step "tests (workspace)" cargo "$TOOLCHAIN" test --workspace --locked
step "tests (venus lib)" cargo "$TOOLCHAIN" test -p bridgevm-hvf --lib --features venus --locked
step "tests (probe example)" cargo "$TOOLCHAIN" test -p bridgevm-hvf --features venus --example hvf_gic_boot_probe --locked
step "swift build" swift build --package-path apps/macos
step "native app CLI and runtime" bash scripts/check-native-runtime.sh "$(swift build --package-path apps/macos --show-bin-path)/BridgeVMControl"
step "swift tests" bash scripts/run-swift-tests.sh
step "app tests" bash scripts/run-app-tests.sh
step "release-only app tests" swift test --package-path apps/macos -c release --filter HvfPackagedWrapperPolicyTests
step "release build" swift build --package-path apps/macos -c release
step "release overrides" bash scripts/check-release-overrides.sh
finish
