#!/usr/bin/env bash
# Boot the scripted WinPE installer (NSID 1) and let it write Windows to the target (NSID 2).
set -euo pipefail

usage() {
  cat >&2 <<'USAGE'
usage: scripts/run-hvf-windows-scripted-install.sh --source RAW --target RAW --vars FD --evidence-dir DIR [options]

  --source RAW       Bootable WinPE scripted installer raw disk.
  --target RAW       Existing raw disk to install Windows on.
  --vars FD          Writable UEFI vars file.
  --evidence-dir DIR Gets preflight.txt, run.log, target-stat.txt, cleanup.txt and ramfb/.
  --watchdog-ms N    Probe watchdog in milliseconds (280000).
  --max-reboots N    Reboots before giving up (8).
  --ram-mib N        Guest RAM in MiB (4096).
  --release          Use the release probe.
  --skip-build       Do not build the probe first.
USAGE
  exit 2
}

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="" TARGET="" VARS="" EVIDENCE_DIR="" WATCHDOG_MS=280000 MAX_REBOOTS=8 RAM_MIB=4096 PROFILE=debug SKIP_BUILD=0
while (( $# )); do
  case "$1" in
    --release) PROFILE=release; shift; continue ;;
    --skip-build) SKIP_BUILD=1; shift; continue ;;
  esac
  (( $# >= 2 )) || usage
  case "$1" in
    --source) SOURCE="$2" ;;
    --target) TARGET="$2" ;;
    --vars) VARS="$2" ;;
    --evidence-dir) EVIDENCE_DIR="$2" ;;
    --watchdog-ms) WATCHDOG_MS="$2" ;;
    --max-reboots) MAX_REBOOTS="$2" ;;
    --ram-mib) RAM_MIB="$2" ;;
    *) usage ;;
  esac
  shift 2
done
[[ -n "$EVIDENCE_DIR" ]] || usage
for file in "$SOURCE" "$TARGET" "$VARS"; do
  [[ -f "$file" ]] || { echo "FAIL: file not found: ${file:-<none>}" >&2; exit 1; }
done

# Windows is installed only under the pinned Secure Boot + TPM2 firmware.
FIRMWARE_SHA256=241ce0117723bf30008e83ce1329528c3486398ce6256d943cd1300defffd8ff
case "$ROOT" in
  */Contents/Resources) FIRMWARE_CODE="$ROOT/firmware/edk2-aarch64-secure-code.fd" ;;
  *) FIRMWARE_CODE="$ROOT/crates/bridgevm-hvf/firmware/edk2-aarch64-secure-code.fd" ;;
esac
[[ "$(/usr/bin/shasum -a 256 -- "$FIRMWARE_CODE" 2>/dev/null)" == "$FIRMWARE_SHA256 "* ]] || {
  echo "FAIL: firmware is missing or is not the pinned Secure Boot + TPM2 build: $FIRMWARE_CODE" >&2
  exit 1
}

BIN="$ROOT/target/$PROFILE/examples/hvf_gic_boot_probe"
PROBE_PID="" PARENT_WATCH_PID=""
install -d "$EVIDENCE_DIR/ramfb"

cleanup() {
  local status=$? tries=0
  set +e
  # If the app is gone its pipe is too, and a job notice written there would kill us mid-cleanup.
  exec >> "$EVIDENCE_DIR/cleanup.txt" 2>&1
  [[ -z "$PARENT_WATCH_PID" ]] || kill -TERM "$PARENT_WATCH_PID" 2>/dev/null
  if [[ -n "$PROBE_PID" ]] && kill -TERM "$PROBE_PID" 2>/dev/null; then
    while kill -0 "$PROBE_PID" 2>/dev/null && (( tries++ < 20 )); do sleep 0.1; done
    kill -KILL "$PROBE_PID" 2>/dev/null
  fi
  printf 'cleanup_status=%s\n' "$status"
  exit "$status"
}
trap cleanup EXIT
# A crashed or force-quit app signals nothing, so the VM would run on unseen and a retry
# would start a second one. When the process that started this script is gone, stop the
# way Cancel does (SIGTERM), so cleanup still stops the probe.
(
  set +e; parent="$PPID" nap=""
  trap 'kill "$nap" 2>/dev/null; exit 0' TERM
  while kill -0 "$parent" 2>/dev/null; do sleep 1 & nap="$!"; wait "$nap"; done
  kill -TERM "$$"
) </dev/null >/dev/null 2>&1 &
PARENT_WATCH_PID="$!"

if [[ "$SKIP_BUILD" != 1 ]]; then
  build=(build --manifest-path "$ROOT/Cargo.toml" --target-dir "$ROOT/target" -p bridgevm-hvf --example hvf_gic_boot_probe)
  [[ "$PROFILE" != release ]] || build+=(--release)
  cargo "${build[@]}"
  codesign --sign - --entitlements "$ROOT/apps/macos/HvfRunner.entitlements" --force "$BIN"
fi
# No xHCI: it blocked the scripted WinPE install, which needs no keyboard.
PROBE_ENV=(
  BRIDGEVM_DISABLE_XHCI=1 "BRIDGEVM_RAM_MIB=$RAM_MIB"
  BRIDGEVM_RAMFB=1 "BRIDGEVM_RAMFB_DUMP_DIR=$EVIDENCE_DIR/ramfb" "BRIDGEVM_RAMFB_SAMPLE_MS=1000,5000,15000,60000,100000"
  "BRIDGEVM_NVME_DISK=$SOURCE" "BRIDGEVM_NVME_DISK2=$TARGET" BRIDGEVM_NVME_DISK2_WRITABLE=1
  "BRIDGEVM_AARCH64_UEFI_CODE=$FIRMWARE_CODE" "BRIDGEVM_AARCH64_UEFI_VARS=$VARS" BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE=1
  "BRIDGEVM_BOOT_PROBE_WATCHDOG_MS=$WATCHDOG_MS" "BRIDGEVM_BOOT_PROBE_MAX_REBOOTS=$MAX_REBOOTS"
  BRIDGEVM_TRACE_MSIX=1 BRIDGEVM_TRACE_SPI=1
)
{ date -u; printf '%s\n' "firmware_sha256=$FIRMWARE_SHA256" "${PROBE_ENV[@]}"; } > "$EVIDENCE_DIR/preflight.txt"
env "${PROBE_ENV[@]}" "$BIN" > "$EVIDENCE_DIR/run.log" 2>&1 &
PROBE_PID="$!"
status=0
wait "$PROBE_PID" || status=$?
PROBE_PID=""
# bvinstall.cmd writes install-success.txt last, to the EFI partition in the disk's first 277 MiB. Reading
# it from the image needs no mount, which can hang in macOS.
if [[ "$status" == 0 ]]; then
  head -c 314572800 "$TARGET" | LC_ALL=C grep -aA2 'bridgevm-windows-install-success-v1' | LC_ALL=C grep -ac '^bcdboot=complete' > /dev/null || {
    echo "FAIL: Windows Setup did not finish"; status=1
  }
fi
{ printf 'run_status=%s\n' "$status"; ls -lh "$TARGET" "$VARS"; } > "$EVIDENCE_DIR/target-stat.txt"
exit "$status"
