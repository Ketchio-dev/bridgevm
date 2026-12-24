#!/usr/bin/env bash
# Build the optional, manually started Windows Arm64 desktop observer.
set -euo pipefail
if [[ $# != 1 || -z $1 ]]; then
    echo 'usage: scripts/windows/build-button-observer.sh OUTPUT.exe' >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
"${ZIG:-zig}" cc -target aarch64-windows-gnu -std=c11 -O2 -Wall -Wextra -Werror -municode \
    "$here/button-observer.c" "$here/button-reader.c" -o "$1" \
    -lole32 -loleaut32 -ldwmapi -ladvapi32 -luser32 -luuid
