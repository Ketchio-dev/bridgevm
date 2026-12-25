#!/bin/bash
# Build: scripts/linux/viewer-build.sh /path/to/viewer
# Run:   /path/to/viewer /path/to/display.fb /path/to/input.ctl
# Offline checks instead: scripts/linux/viewer-build.sh /path/to/test-viewer --test
set -eu
here=$(cd "$(dirname "$0")" && pwd)
engine=$here/../../apps/macos/Sources/BridgeVMControl/HvfEngine
out=${1:?expected output executable path}
args=("$here/viewer.swift" "$here/viewer-image.swift")
case ${2:-} in
    --test) args+=(-D VIEWER_TEST "$here/test-viewer.swift") ;;
    '') ;;
    *) echo 'expected --test or no second argument' >&2; exit 2 ;;
esac
xcrun swiftc -O -o "$out" "${args[@]}" \
    "$engine"/HvfFramebuffer{Mapping,MappedRegion,FileIdentity,FrameReader,HeaderFields,Damage}.swift \
    "$engine"/HvfGuestCursor{File,Presenter}.swift \
    "$engine"/Hvf{DisplayCoordinates,ControlChordKeys,ModifierChord}.swift
if [[ ${2:-} == --test ]]; then
    [[ $out == */* ]] || out=./$out
    "$out"
fi
