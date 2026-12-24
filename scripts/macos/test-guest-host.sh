#!/bin/bash
# Native Apple silicon smoke test. No restore media required or accepted.
set -euo pipefail
probe="$(dirname "$0")/guest-host.sh"
[[ $# == 0 || ( $# == 1 && $1 == --host-only ) ]] || exit 64

usage=$("$probe" --help)
reject_flags() {
    local output status=0
    output=$("$probe" "$@" 2>&1) || status=$?
    [[ $status == 64 && $output == "$usage" ]] || { echo "Expected usage error for: $*" >&2; exit 1; }
}
reject_flags --json --json
reject_flags --json --help
reject_flags --ipsw --json
reject_flags --json --ipsw
reject_flags --json --ipsw /unused.ipsw
reject_flags --ipsw /unused.ipsw --json
reject_flags --json /unused.ipsw

plain_status=0; json_status=0
report=$("$probe" 2>&1) || plain_status=$?
json=$("$probe" --json) || json_status=$?
python3 -IB -c '
import json, re, sys
plain, status, encoded, result = sys.argv[1:]
cpus = re.search(r"CPUs: (\d+)\.\.\.(\d+)", plain)
ram = re.search(r"Memory: (\d+)\.\.\.(\d+) bytes", plain)
supported = "(general virtualization): true" in plain
apis = "Mac guest APIs (arm64):" in plain
expected = dict(general_vz_supported=supported, mac_guest_apis_available=apis,
                minimum_cpu_count=int(cpus[1]), maximum_cpu_count=int(cpus[2]), cpu_count_step=1,
                minimum_memory_bytes=int(ram[1]), maximum_memory_bytes=int(ram[2]), memory_step_bytes=1048576,
                configuration_validated=False, guest_booted=False)
assert json.dumps(json.loads(encoded), sort_keys=True) == json.dumps(expected, sort_keys=True)
assert int(status) == int(result) == (0 if supported and apis else 1)
' "$report" "$plain_status" "$json" "$json_status"
if [[ $plain_status != 0 ]]; then
    printf '%s\n' "$report" >&2
    if [[ $report == *'Virtualization unavailable.'* || $report == *'Mac guest APIs are unavailable'* ||
          $report == *'Mac guest APIs require macOS 12'* ]]; then
        echo 'SKIP: run on an Apple silicon host with virtualization support.'
        exit 0
    fi
    exit 1
fi
[[ $report == *'No image or VM configuration tested.'* ]]
if [[ ${1:-} == --host-only ]]; then
    echo 'Host-only report and flag checks passed.'
    exit 0
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/test-guest-host.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
export TMPDIR
TMPDIR=$(cd "$work" && pwd -P)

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
