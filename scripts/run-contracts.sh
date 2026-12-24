#!/usr/bin/env bash
# Run the self-contained tests in tests/integration and the --self-test of every
# script that has one, several at a time. Needs macOS; starts no VM.
#
#   scripts/run-contracts.sh [PATTERN]   # only names matching this grep -E pattern
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
LOGS=$(mktemp -d "${TMPDIR:-/tmp}/bridgevm-contracts.XXXXXX")
trap 'rm -rf "$LOGS"' EXIT
export LOGS PYTHONDONTWRITEBYTECODE=1

run() {
  local log status=0 start=$SECONDS
  log="$LOGS/$(basename "$1").log"
  case $1 in
    *.py) python3 "$@" ;;
    *) bash "$@" ;;
  esac >"$log" 2>&1 </dev/null || status=$?
  if [[ $status -eq 0 ]]; then
    echo "PASS $1 ($((SECONDS - start))s)"
  else
    printf 'FAIL %s (exit %s)\n%s\n' "$1" "$status" "$(cat "$log")"
    return 1
  fi
}
export -f run

# These take arguments: a built binary, a private virtualenv or a parent test.
# The last one only runs others of these.
skipped='bridgevm-mcp-test|native-app-cli-contract|native-runtime-transport-contract|compile-control-resources-smoke|t17-cancel-ends-product-test|t17-queued-retention-contract|windows-product-e2e-contract-smoke'
names=$({
  git ls-files tests/integration |
    grep -E '(-(test|contracts?|smoke|receipt)|/windows-product-e2e-[a-z-]+)\.(py|sh)$' |
    grep -vE "/($skipped)\."
  git grep -lF -e --self-test -- 'scripts/*.py' 'scripts/*.sh' 'apps/macos/scripts/*' |
    grep -v '^scripts/run-contracts\.sh$' | sed 's/$/ --self-test/'
} | grep -E -- "${1:-.}")
# Built once: even an up-to-date cargo build deletes the helper and copies it
# again, under a contract that is using it.
if grep -q '/t1[79]-selected-' <<<"$names"; then
  BRIDGEVM_TEST_SNAPSHOT_HELPER=$(bash scripts/prepare-hvf-import-test-helper.sh)
  export BRIDGEVM_TEST_SNAPSHOT_HELPER
fi
xargs -P "${JOBS:-4}" -L 1 bash -c 'run "$@"' run <<<"$names"
echo "contracts: PASS"
