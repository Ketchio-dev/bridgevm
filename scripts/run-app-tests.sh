#!/usr/bin/env bash
# `swift test` for the app with the real helper binaries its tests start.
# Extra arguments go to swift test.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$ROOT/scripts/prepare-native-test-helpers.sh" "$@"
swift test --package-path "$ROOT/apps/macos" "$@"
