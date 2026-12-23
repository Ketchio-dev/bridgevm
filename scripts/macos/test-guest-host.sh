#!/bin/bash
# Native Apple silicon smoke test. No restore media required or accepted.
set -euo pipefail
probe="$(dirname "$0")/guest-host.sh"
work=$(mktemp -d "${TMPDIR:-/tmp}/test-guest-host.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR
TMPDIR=$(cd "$work" && pwd -P)

report=$("$probe")
[[ $report == *'No image or VM configuration tested.'* ]]

expect_failure() {
    local expected=$1 message=$2 output status=0
    shift 2
    output=$("$probe" "$@" 2>&1) || status=$?
    if [[ $status != "$expected" || $output != *"$message"* || $output == *"$TMPDIR"* ]]; then
        printf 'Unexpected probe result (status %s):\n%s\n' "$status" "$output" >&2
        exit 1
    fi
    if compgen -G "$TMPDIR/guest-host.*" > /dev/null; then
        echo 'Probe left a temporary build directory behind.' >&2
        exit 1
    fi
}

expect_failure 64 'absolute .ipsw' --ipsw 'https://example.invalid/image.ipsw'
expect_failure 1 'Cannot access IPSW' --ipsw "$TMPDIR/missing.ipsw"
printf 'not a restore image\n' > "$TMPDIR/invalid sample.ipsw"
ln -s 'invalid sample.ipsw' "$TMPDIR/link.ipsw"
expect_failure 1 'avoid symlinks' --ipsw "$TMPDIR/link.ipsw"
# Reach the real entitled framework loader, not just an extension or header check.
expect_failure 1 'Virtualization.framework could not load' --ipsw "$TMPDIR/invalid sample.ipsw"
echo 'Host and local IPSW failure paths passed.'
