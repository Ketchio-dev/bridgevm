#!/usr/bin/env bash
# A16: a release build cannot be redirected by environment or PATH. A string
# absent from the release executable cannot be read there.
#
#   swift build --package-path apps/macos -c release && scripts/check-release-overrides.sh
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
bin=$(swift build --package-path apps/macos -c release --show-bin-path)
for product in BridgeVMControl BridgeVMProductE2E; do
  text=$(strings -a "$bin/$product")
  if grep -E 'BRIDGEVM_REPO_ROOT|BRIDGEVM_SWTPM_BIN|/usr/local/bin/swtpm' <<< "$text"; then
    echo "release overrides: FAIL ($product can be redirected)" >&2
    exit 1
  fi
done
echo "release overrides: PASS"
