#!/usr/bin/env bash
# Build the WinPE-scripted Windows 11 ARM64 installer source disk, including a
# sealed user-supplied signed virtio payload and BridgeVM-owned guest agent.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/hvf-disk-image-utils.sh"
ISO="${ISO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ISO/Win11_25H2_English_Arm64_v2.iso}"
ASSETS="${ASSETS:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/win-assets}"; WIMLIB="${WIMLIB:-}"
FILE_COMPARE="${WINDOWS_FILE_COMPARE:-}"
OUT="${OUT:-$HOME/BridgeVM/win-nvme-src.raw}"
SWM_SPLIT_MB="${SWM_SPLIT_MB:-3800}"     # keep each .swm < FAT32 4 GiB limit
log() { printf '[build-src] %s\n' "$*"; }
[[ -f "$ISO" ]] || { echo "FAIL: ISO not found: $ISO" >&2; exit 1; }
[[ "$WIMLIB" == /* && -x "$WIMLIB" ]] || { echo "FAIL: WIMLIB must name an absolute executable" >&2; exit 1; }
[[ "$FILE_COMPARE" == /* && -f "$FILE_COMPARE" && ! -L "$FILE_COMPARE" ]] || { echo "FAIL: WINDOWS_FILE_COMPARE must name an absolute regular non-symlink file" >&2; exit 1; }
ISO_DEV=""
DST_DEV=""
MOUNT_ROOT=""
WORK_ROOT=""
cleanup() {
  # If the app is gone its pipe is too; a job notice written there would kill us before the detach.
  exec >/dev/null 2>&1
  # Cancel or Quit sends SIGTERM to this shell only. Stop the copy, split or
  # digest it was waiting on first; it would keep the disks busy (no detach) and run on.
  pkill -TERM -P $$ 2>/dev/null || true
  for _ in {1..50}; do pgrep -qP $$ || break; sleep 0.1; done
  [[ -n "${ISO_DEV:-}" ]] && bridgevm_detach_image "$ISO_DEV" 2>/dev/null || true
  [[ -n "${DST_DEV:-}" ]] && bridgevm_detach_image "$DST_DEV" 2>/dev/null || true
  [[ -n "$WORK_ROOT" ]] && rm -rf "$WORK_ROOT" || true
  [[ -n "${MOUNT_ROOT:-}" ]] && rmdir "$MOUNT_ROOT/iso" "$MOUNT_ROOT/dst" "$MOUNT_ROOT" 2>/dev/null || true
}
trap cleanup EXIT
# A crashed or force-quit app signals nothing, so the copy would run on with the ISO
# attached and a retry would rebuild the same file. When the process that started this
# script is gone, stop the way Cancel does (SIGTERM); cleanup also stops this watcher.
(
  set +e; parent="$PPID" nap=""
  trap 'kill "$nap" 2>/dev/null; exit 0' TERM
  while kill -0 "$parent" 2>/dev/null; do sleep 1 & nap="$!"; wait "$nap"; done
  kill -TERM "$$"
) </dev/null >/dev/null 2>&1 &
mkdir -p "$(dirname "$OUT")"; OUT="$(cd "$(dirname "$OUT")" && pwd -P)/$(basename "$OUT")"
WORK_ROOT="$(mktemp -d "$(dirname "$OUT")/bridgevm-win-source.XXXXXX")"
# Disk Arbitration requires an owned mountpoint even when OUT is on a volume
# that ignores ownership. Only these two empty directories use host storage.
HOST_TEMP="$(getconf DARWIN_USER_TEMP_DIR)"
MOUNT_ROOT="$(mktemp -d "${HOST_TEMP%/}/bridgevm-win-mount.XXXXXX")"
ISO_MNT="$MOUNT_ROOT/iso"
DST_VOL="$MOUNT_ROOT/dst"
mkdir "$ISO_MNT" "$DST_VOL"
PROVISION_STAGE="$WORK_ROOT/provisioning"
TMPDIR="$WORK_ROOT" "$SCRIPT_DIR/stage-hvf-windows-guest-payload.sh" \
  --payload-dir "${WINDOWS_GUEST_PAYLOAD_DIR:-}" --manifest "${WINDOWS_GUEST_PAYLOAD_MANIFEST:-}" \
  --assets "$ASSETS" --output "$PROVISION_STAGE" \
  --catalog-verifier "${WINDOWS_GUEST_PAYLOAD_CATALOG_VERIFIER:-}"
UNATTEND_PATH="${WINDOWS_UNATTEND_PATH:-$ASSETS/unattend.xml}"
[[ "$UNATTEND_PATH" == /* && -f "$UNATTEND_PATH" && ! -L "$UNATTEND_PATH" ]] || { echo "FAIL: unattend answer file must be an absolute regular non-symlink file" >&2; exit 1; }
log "attaching ISO"
ISO_ATTACH="$(hdiutil attach -readonly -nobrowse -mountpoint "$ISO_MNT" "$ISO")"
ISO_DEV="$(awk 'NR==1{print $1}' <<<"$ISO_ATTACH")"
[[ "$ISO_DEV" == /dev/* && -d "$ISO_MNT" ]] || { echo "FAIL: ISO attach did not produce a device and mount" >&2; exit 1; }
log "ISO mounted at $ISO_MNT"
# An x64 Windows ISO cannot boot here: say so now, not after minutes of copying (the app turns this
# line into its own sentence).
find "$ISO_MNT/" -maxdepth 3 -ipath '*/efi/boot/bootaa64.efi' -print -quit | grep -q . \
  || { echo "FAIL: not-arm64-iso: the ISO has no efi/boot/bootaa64.efi, so it is not Windows for Arm" >&2; exit 1; }
log "creating destination raw $OUT"
rm -f "$OUT"
SIZE_MIB=$(( $(stat -f %z "$ISO") / 1048576 + 1024 ))  # the ISO's files plus 1 GiB
mkfile -n "${SIZE_MIB}m" "$OUT"
# An MBR with one FAT32 partition from 1 MiB to the end, as on a Windows setup stick. diskutil would do this through
# storagekitd, which hangs for good once another disk's mount blocked it.
sectors=$(( (SIZE_MIB - 1) * 2048 ))
printf "$(printf '\\x%02x' 0 255 255 255 12 255 255 255 0 8 0 0 \
  $((sectors & 255)) $((sectors >> 8 & 255)) $((sectors >> 16 & 255)) $((sectors >> 24 & 255)))" \
  | dd of="$OUT" bs=1 seek=446 conv=notrunc 2>/dev/null
printf '\x55\xaa' | dd of="$OUT" bs=1 seek=510 conv=notrunc 2>/dev/null
DST_DEV="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nomount "$OUT" | awk 'NR==1{print $1}')"
log "destination attached at $DST_DEV"
# macOS 27 reads the whole FAT to mount a volume and gives up after 20 seconds, which the default 8 KiB clusters
# exceed at this size; 64 KiB clusters keep the FAT small.
newfs_msdos -F 32 -c 128 -v WINSETUP "${DST_DEV}s1"
bridgevm_detach_image "$DST_DEV"
DST_DEV=""
DST_ATTACH="$(hdiutil attach -imagekey diskimage-class=CRawDiskImage -nobrowse -mountpoint "$DST_VOL" "$OUT")"
DST_DEV="$(awk 'NR==1{print $1}' <<<"$DST_ATTACH")"
[[ "$DST_DEV" == /dev/* && -d "$DST_VOL" ]] || { echo "FAIL: destination attach did not produce a device and mount" >&2; exit 1; }
log "copying ISO tree (excluding install.wim)"
rsync -a --exclude 'sources/install.wim' "$ISO_MNT"/ "$DST_VOL"/
mkdir -p "$DST_VOL/bridgevm"
cp -R "$PROVISION_STAGE" "$DST_VOL/bridgevm/provisioning"
rm -rf "$PROVISION_STAGE"
log "staging unattend.xml at source root"
cp "$UNATTEND_PATH" "$DST_VOL/unattend.xml"

log "splitting install.wim -> install.swm/install*.swm (<${SWM_SPLIT_MB}MB each)"
"$WIMLIB" split "$ISO_MNT/sources/install.wim" "$DST_VOL/sources/install.swm" "$SWM_SPLIT_MB"

log "injecting bvinstall payload and native comparator into boot.wim image 2"
"$WIMLIB" update "$DST_VOL/sources/boot.wim" 2 <<UPDATE
add "$ASSETS/winpeshl.ini" /Windows/System32/winpeshl.ini
add "$ASSETS/bvinstall.cmd" /Windows/System32/bvinstall.cmd
add "$ASSETS/bvdiskpart.txt" /Windows/System32/bvdiskpart.txt
add "$FILE_COMPARE" /Windows/System32/bv-file-compare.exe
UPDATE

sync
bridgevm_detach_image "$DST_DEV"
DST_DEV=""
bridgevm_detach_image "$ISO_DEV"
ISO_DEV=""
SOURCE_SHA256="$(/usr/bin/openssl dgst -sha256 -r "$OUT" | cut -d' ' -f1)"
printf '%s\n' "$SOURCE_SHA256" > "$OUT.sha256.tmp"
mv "$OUT.sha256.tmp" "$OUT.sha256"

log "DONE: scripted installer source at $OUT"
log "next: scripts/run-hvf-windows-scripted-install.sh --source $OUT --target <NSID2.raw> --vars <vars.fd> ..."
