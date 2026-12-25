#!/bin/bash
# ASSETS OUT [DRIVERS]: DRIVERS holds the signed VirtIO drivers’ serial and network folders.
# Only OUT (an app-owned, absent path) is created; never opens a VM disk.
set -euo pipefail
assets="$1"; out="$2"; drivers="${3:-}"
[[ ! -e "$out" ]]
work=$(mktemp -d "${TMPDIR:-/private/tmp}/bridgevm-guest-tools.XXXXXX")
device=""; pending=""
cleanup() {
  if [[ -n "$device" ]]; then hdiutil detach "$device" -quiet || true; fi
  if [[ -n "$pending" ]]; then rm -f "$pending"; fi
  rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/files" "$work/mount"
for name in bvagent.ps1 bvagent-input.ps1 bvagent-unicode-input.cs bvagent-key-input.cs bvagent-pointer-input.cs bvagent-text-packets.cs bvagent-text-packets-arm64.dll bvagent-window-inventory.ps1 bv-window-inventory.cs bvagent-task.ps1 bvagent-update.ps1 install.cmd bvagent-install.ps1; do
  cp -X "$assets/$name" "$work/files/$name"
done
if [[ -n "$drivers" ]]; then
  mkdir "$work/files/drivers"
  cp -RX "$drivers/serial" "$drivers/network" "$work/files/drivers/"
  cp -X "$(dirname "$0")/../docs/licenses/virtio-win-BSD-3-Clause.txt" "$work/files/drivers/LICENSE.txt"
fi
# Content-sized, rounded up for partition/filesystem overhead. exFAT: Windows hangs on a write-protected FAT drive.
kb=$(du -sk "$work/files" | awk '{print $1}')
mb=$(( (kb + 1023) / 1024 + 1 ))
(( mb >= 8 )) || mb=8
hdiutil create -quiet -size "${mb}m" -fs ExFAT -layout MBRSPUD -volname BVTOOLS "$work/tools.dmg"
hdiutil attach -nobrowse -mountpoint "$work/mount" "$work/tools.dmg" > "$work/attach"
device=$(awk 'NR==1{print $1}' "$work/attach")
cp -RX "$work/files/"* "$work/mount/"
/usr/sbin/dot_clean -m "$work/mount"
hdiutil detach "$device" -quiet
device=""
hdiutil convert -quiet -format UDTO "$work/tools.dmg" -o "$work/raw"
# Publish only a complete image even when output is on a different volume.
pending=$(mktemp "${out}.XXXXXX")
cp -X "$work/raw.cdr" "$pending"
# Windows ignores a write-protected MBR disk without a signature, which it would have to write.
printf 'BVGT' | dd of="$pending" bs=1 seek=440 conv=notrunc 2>/dev/null
chmod 400 "$pending"
mv "$pending" "$out"
