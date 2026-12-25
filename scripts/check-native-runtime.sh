#!/usr/bin/env bash
# The ordinary CLI against a stand-in for the app; no app window or VM.
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
cd "$ROOT"
[[ $# == 1 ]] || { echo "usage: check-native-runtime.sh ABSOLUTE_NATIVE_BINARY" >&2; exit 2; }
python3 -B tests/integration/native-app-cli-contract.py "$1"
