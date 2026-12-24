#!/usr/bin/env bash
# Install the live-queue LaunchAgent for the current user. Idempotent.
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd -P)"
LABEL="com.ketchio.bridgevm-live"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
WORKER="$REPO/scripts/live-gates/bridgevm-live-worker.sh"
QUEUE_ROOT="${BRIDGEVM_LIVE_ROOT:-$HOME/BridgeVM/live-queue}"
WORK_ROOT="${BRIDGEVM_LIVE_WORK:-$HOME/BridgeVM/live-work}"
# launchd cannot open log files on an external volume, so they stay in the home folder.
LOGDIR="$HOME/Library/Logs/BridgeVM"
MIN_FREE_GIB="${BRIDGEVM_LIVE_MIN_FREE_GIB:-100}"

fail() { echo "preflight: $*" >&2; exit 1; }
case "$REPO/" in
    "$HOME/Desktop/"*|"$HOME/Documents/"*|"$HOME/Downloads/"*)
        fail "clone the repository outside Desktop/Documents/Downloads; LaunchAgent privacy policy blocks $REPO" ;;
esac
for tool in git python3 cargo; do command -v "$tool" >/dev/null || fail "$tool is required"; done
# This public repository must never have a self-hosted runner beside private media.
if [[ -d "$HOME/actions-runner" ]] || pgrep -qf 'Runner.Listener'; then
    fail "a GitHub Actions runner is present; this queue must not run beside one"
fi
printf 'repo:   %s\nqueue:  %s\nagent:  %s\n' "$REPO" "$QUEUE_ROOT" "$PLIST"
if [[ "${1:-}" == --dry-run ]]; then
    echo "== dry run, nothing installed =="
    exit 0
fi

(umask 077; mkdir -p "$QUEUE_ROOT" "$WORK_ROOT" "$LOGDIR")
mkdir -p "$(dirname "$PLIST")"
python3 - "$REPO/scripts/live-gates/$LABEL.plist" "$HOME" "$(id -un)" "$WORKER" "$LOGDIR" \
    "$QUEUE_ROOT" "$WORK_ROOT" "$MIN_FREE_GIB" > "$PLIST" <<'PY'
import plistlib, sys
names = ("__HOME__", "__USER__", "__WORKER__", "__LOGDIR__", "__QUEUE__", "__WORK__", "__MINIMUM__")
def fill(value):
    if isinstance(value, dict): return {key: fill(item) for key, item in value.items()}
    if isinstance(value, list): return [fill(item) for item in value]
    if isinstance(value, str):
        for name, text in zip(names, sys.argv[2:]): value = value.replace(name, text)
    return value
with open(sys.argv[1], "rb") as template:
    sys.stdout.buffer.write(plistlib.dumps(fill(plistlib.load(template)), sort_keys=False))
PY

launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
launchctl enable "gui/$(id -u)/$LABEL"
echo "installed; submit a job with: scripts/live-gates/bridgevm-live submit t1-snapshot"
echo "worker logs: $LOGDIR/worker.err.log"
echo "An external volume needs Full Disk Access for /bin/bash, granted by the operator."
