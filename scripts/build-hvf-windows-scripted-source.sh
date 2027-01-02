#!/usr/bin/env bash
# Build the scripted Windows 11 ARM64 installer source disk, including a
# sealed user-supplied signed virtio payload and BridgeVM-owned guest agent.
# The ISO's own files are copied unchanged. Windows Setup starts from boot.wim, finds
# autounattend.xml on this disk and runs the bvinstall.cmd it names.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/hvf-disk-image-utils.sh"
ISO="${ISO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/ISO/Win11_25H2_English_Arm64_v2.iso}"
ASSETS="${ASSETS:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/win-assets}"
IMAGE_INDEX="${WINDOWS_IMAGE_INDEX:-1}"
OUT="${OUT:-$HOME/BridgeVM/win-nvme-src.raw}"
log() { printf '[build-src] %s\n' "$*"; }
[[ -f "$ISO" ]] || { echo "FAIL: ISO not found: $ISO" >&2; exit 1; }
[[ "$IMAGE_INDEX" =~ ^[0-9]+$ ]] || { echo "FAIL: WINDOWS_IMAGE_INDEX must be a number" >&2; exit 1; }
ISO_DEV=""
DST_DEV=""
MOUNT_ROOT=""
WORK_ROOT=""
cleanup() {
  # A Cancel during the cleanup must not end it before the detach (":" rather than "": children keep the default).
  trap : TERM
  # If the app is gone its pipe is too; a job notice written there would kill us before the detach.
  exec >/dev/null 2>&1
  # Cancel or Quit sends SIGTERM to this shell only. Stop the copy it
  # was waiting on first; it would keep the disks busy (no detach) and run on.
  local child
  for child in $(jobs -pr); do kill -TERM "$child" || true; done
  wait || true
  # A transient hold during Cancel can otherwise leave the hidden ISO busy on Try Again.
  local device
  for device in "$ISO_DEV" "$DST_DEV"; do
    [[ -n "$device" ]] || continue
    bridgevm_detach_image "$device" && continue
    [[ $? == 16 ]] || continue  # EBUSY, not a timeout or missing device
    sleep 2
    bridgevm_detach_image "$device" || true
  done
  [[ -n "$WORK_ROOT" ]] && rm -rf "$WORK_ROOT" || true
  [[ -n "${MOUNT_ROOT:-}" ]] && rmdir "$MOUNT_ROOT/iso" "$MOUNT_ROOT/dst/"* "$MOUNT_ROOT/dst" "$MOUNT_ROOT" 2>/dev/null || true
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
# Attach an image and keep its device in the variable NAME. A Cancel waits until the device is known:
# an ISO left attached would make every retry fail as busy.
attach_image() {  # NAME ARGUMENTS...
  local name="$1" rc=0; shift
  CANCELLED=""
  trap 'CANCELLED=1' TERM
  ATTACHED="$(hdiutil attach "$@")" || rc=$?
  printf -v "$name" '%s' "$(awk 'NR==1{print $1}' <<<"$ATTACHED")"
  trap - TERM
  [[ -z "$CANCELLED" ]] || exit 143
  return "$rc"
}
mkdir -p "$(dirname "$OUT")"; OUT="$(cd "$(dirname "$OUT")" && pwd -P)/$(basename "$OUT")"
WORK_ROOT="$(mktemp -d "$(dirname "$OUT")/bridgevm-win-source.XXXXXX")"
# Disk Arbitration requires an owned mountpoint even when OUT is on a volume
# that ignores ownership. Only these two empty directories use host storage.
HOST_TEMP="$(getconf DARWIN_USER_TEMP_DIR)"
MOUNT_ROOT="$(mktemp -d "${HOST_TEMP%/}/bridgevm-win-mount.XXXXXX")"
ISO_MNT="$MOUNT_ROOT/iso"
DST_VOL="$MOUNT_ROOT/dst/WINSETUP"; WIM_VOL="$MOUNT_ROOT/dst/WINIMAGE"
mkdir "$ISO_MNT" "$MOUNT_ROOT/dst"
PROVISION_STAGE="$WORK_ROOT/provisioning"
TMPDIR="$WORK_ROOT" "$SCRIPT_DIR/stage-hvf-windows-guest-payload.sh" \
  --payload-dir "${WINDOWS_GUEST_PAYLOAD_DIR:-}" --manifest "${WINDOWS_GUEST_PAYLOAD_MANIFEST:-}" \
  --assets "$ASSETS" --output "$PROVISION_STAGE" \
  --catalog-verifier "${WINDOWS_GUEST_PAYLOAD_CATALOG_VERIFIER:-}"
UNATTEND_PATH="${WINDOWS_UNATTEND_PATH:-$ASSETS/unattend.xml}"
[[ "$UNATTEND_PATH" == /* && -f "$UNATTEND_PATH" && ! -L "$UNATTEND_PATH" ]] || { echo "FAIL: unattend answer file must be an absolute regular non-symlink file" >&2; exit 1; }
log "attaching ISO"
attach_image ISO_DEV -readonly -nobrowse -mountpoint "$ISO_MNT" "$ISO"
[[ "$ISO_DEV" == /dev/* && -d "$ISO_MNT" ]] || { echo "FAIL: ISO attach did not produce a device and mount" >&2; exit 1; }
log "ISO mounted at $ISO_MNT"
# An x64 Windows ISO cannot boot here: say so now, not after minutes of copying (the app turns this
# line into its own sentence).
find "$ISO_MNT/" -maxdepth 3 -ipath '*/efi/boot/bootaa64.efi' -print -quit | grep -q . \
  || { echo "FAIL: not-arm64-iso: the ISO has no efi/boot/bootaa64.efi, so it is not Windows for Arm" >&2; exit 1; }
IMAGE="install.wim"; [[ -f "$ISO_MNT/sources/$IMAGE" ]] || IMAGE="install.esd"  # dism applies both
if [[ -n "${BRIDGEVM_EDITION_TOKEN:-}" ]]; then
  "${BRIDGEVM_EDITION_CHECKER:-}" --check-windows-edition "$ISO_MNT/sources/$IMAGE" "$IMAGE_INDEX" "$BRIDGEVM_EDITION_TOKEN" \
    || { echo "FAIL: windows-edition-mismatch" >&2; exit 1; }
fi
log "creating destination raw $OUT"
rm -f "$OUT"
# An MBR with two partitions: FAT16 with what starts Windows PE, and exFAT with install.wim or install.esd, which is too big for FAT.
# macOS 27 gives a volume 20 seconds to open. A FAT32 volume for everything took 1 to 20 on a busy Mac; each of these
# took under 3. No diskutil: it formats through storagekitd, which hangs for good once another disk's mount blocked it.
BOOT_MIB=2048
WIM_BYTES="$(stat -f %z "$ISO_MNT/sources/$IMAGE")"
WIM_MIB=$((WIM_BYTES / 1048576 + 128))
mkfile -n "$((BOOT_MIB + WIM_MIB))m" "$OUT"
partition() {  # TYPE FIRST_MIB END_MIB: one MBR entry
  local n
  printf '\\x%02x' 0 255 255 255 "$1" 255 255 255
  for n in $(($2 * 2048)) $((($3 - $2) * 2048)); do
    printf '\\x%02x' $((n & 255)) $((n >> 8 & 255)) $((n >> 16 & 255)) $((n >> 24 & 255))
  done
}
printf "$(partition 14 1 "$BOOT_MIB"; partition 7 "$BOOT_MIB" "$((BOOT_MIB + WIM_MIB))")" \
  | dd of="$OUT" bs=1 seek=446 conv=notrunc 2>/dev/null
printf '\x55\xaa' | dd of="$OUT" bs=1 seek=510 conv=notrunc 2>/dev/null
attach_image DST_DEV -imagekey diskimage-class=CRawDiskImage -nomount "$OUT"
log "destination attached at $DST_DEV"
newfs_msdos -F 16 -c 64 -v WINSETUP "${DST_DEV}s1"
newfs_exfat -v WINIMAGE "${DST_DEV}s2"
bridgevm_detach_image "$DST_DEV"
DST_DEV=""
attach_image DST_DEV -imagekey diskimage-class=CRawDiskImage -nobrowse -mountroot "$MOUNT_ROOT/dst" "$OUT"
[[ "$DST_DEV" == /dev/* ]] && grep -qF "$DST_VOL" <<<"$ATTACHED" && grep -qF "$WIM_VOL" <<<"$ATTACHED" \
  || { echo "FAIL: macOS did not open the setup disk" >&2; exit 1; }
log "copying ISO tree (only what starts Windows PE)"
rsync -a --include /sources/boot.wim --exclude '/sources/*' --exclude /support --exclude /setup.exe "$ISO_MNT"/ "$DST_VOL"/
chmod -R u+w "$DST_VOL"  # the ISO's files are read-only, and it may carry an answer file of its own
mkdir -p "$DST_VOL/bridgevm"
cp -R "$PROVISION_STAGE" "$DST_VOL/bridgevm/provisioning"
rm -rf "$PROVISION_STAGE"
cp "$ASSETS/bvinstall.cmd" "$ASSETS/bvdiskpart.txt" "$DST_VOL/bridgevm/"
printf '%s\r\n' "$IMAGE_INDEX" > "$DST_VOL/bridgevm/image-index.txt"
# Setup documents both places; which ones it searches depends on the version and the kind of disk.
cp "$ASSETS/autounattend.xml" "$DST_VOL/autounattend.xml"
cp "$ASSETS/autounattend.xml" "$DST_VOL/sources/autounattend.xml"
log "staging unattend.xml at source root"
cp "$UNATTEND_PATH" "$DST_VOL/unattend.xml"

log "copying the Windows image"
cp "$ISO_MNT/sources/$IMAGE" "$WIM_VOL/$IMAGE" &
WIM_COPY="$!"
# The app shows this percentage: the copy takes minutes on a slow or busy drive.
while (( WIM_BYTES > 0 )) && sleep 2 && kill -0 "$WIM_COPY" 2>/dev/null; do
  copied="$(stat -f %z "$WIM_VOL/$IMAGE" 2>/dev/null)" || continue
  # The destination can reach its final size before cp reports a write error.
  log "copied $((copied >= WIM_BYTES ? 99 : copied * 100 / WIM_BYTES))% of the Windows image"
done
wait "$WIM_COPY"

log "finishing installation media"
sync
# A slow drive or a program looking at the volume can hold it for a while.
bridgevm_detach_image "$DST_DEV" || { sleep 2; bridgevm_detach_image "$DST_DEV"; }
DST_DEV=""
# The setup disk is complete now; cleanup tries the ISO again.
if bridgevm_detach_image "$ISO_DEV"; then ISO_DEV=""; fi

log "DONE: scripted installer source at $OUT"
log "next: scripts/run-hvf-windows-scripted-install.sh --source $OUT --target <NSID2.raw> --vars <vars.fd> ..."
