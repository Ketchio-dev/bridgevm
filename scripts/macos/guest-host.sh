#!/bin/bash
# Developer probe only. Never sign the app or keep the entitled executable.
set -euo pipefail
source_file="$(dirname "$0")/guest-host.swift"
if [[ $# != 2 || ${1:-} != --ipsw || ${2:-} == -* ]]; then
    exec xcrun swift -j 1 "$source_file" "$@"
fi

umask 077
work=$(mktemp -d "${TMPDIR:-/tmp}/guest-host.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
printf '%s\n' '<plist version="1.0"><dict><key>com.apple.security.virtualization</key><true/></dict></plist>' > "$work/probe.plist"
xcrun swiftc -j 1 -Xlinker -no_adhoc_codesign "$source_file" -o "$work/probe"
/usr/bin/codesign --sign - --timestamp=none --entitlements "$work/probe.plist" "$work/probe"
"$work/probe" "$@"
