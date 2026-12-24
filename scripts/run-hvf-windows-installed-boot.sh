#!/bin/bash
# Boot an installed Windows disk with the HVF probe: options become the probe's BRIDGEVM_* variables, and
# this script owns the probe and its swtpm. The probe checks the values. Sourcing it only defines functions.
set -euo pipefail

ROOT="$(cd "$(dirname "$(/bin/realpath "${BASH_SOURCE[0]}")")/.." && pwd -P)"

usage() {
  cat >&2 <<'USAGE'
usage: scripts/run-hvf-windows-installed-boot.sh --target RAW --vars FD --evidence-dir DIR [options]

  --target RAW               Installed Windows raw disk, booted writable.
  --vars FD                  Its writable UEFI variables.
  --evidence-dir DIR         Gets run.log, preflight.txt, target-stat.txt, cleanup.txt and ramfb/.
  --firmware-code FD         AArch64 UEFI code (default: BridgeVM's, then Homebrew QEMU's).
  --ram-mib N                Guest memory (4096).      --smp-cpus N   Guest CPUs (1).
  --watchdog-ms N            Stop after N ms (900000). --no-watchdog  Run until Windows shuts down.
  --max-reboots N            Reboots in this process (8). --max-exits N  Stop after N exits on a CPU.
  --exit-on-reset            Exit 42 on a guest reset instead of rebooting in process.
  --daily                    6 GiB, 4 CPUs, a one-day watchdog and a release build.
  --release                  Use the release probe.    --skip-build   Do not build it first.
  --print-policy             Print the probe's variables and exit.

Display and input:
  --enable-xhci              Attach the USB keyboard and pointer.
  --input-control PATH       Read live KEY/POINTER/RESIZE/SNAPSHOT commands appended to PATH.
  --ramfb-samples LIST       Comma-separated ms at which to save the boot framebuffer.
  --display-export-fb PATH   Shared framebuffer for a live window.
  --display-export-ppm PATH  Keep PATH replaced with the current frame.
  --display-export-ms N      Export and virtio-gpu readback period (500).
  --ramfb-display-export-ms N  --display-export-fb period without virtio-gpu.
  --guest-resolution WxH     Windows display resolution.
  --virtio-gpu               2D virtio-gpu display. --virtio-gpu-3d wins when both are given.
  --virtio-gpu-3d            3D (Venus) virtio-gpu.    --virtio-gpu-device-id 1050|10f7  (10f7)
  --performance-risk MODE    aggressive turns on the direct renderer and IOSurface scanout.
  --gpu-trace PATH           Write a JSONL trace of the 3D commands.

Devices:
  --virtio-net               User-mode NAT network.
  --hda, --hda-coreaudio, --hda-microphone   HDA audio, with Mac playback, with the Mac microphone.
  --nvme-durable-flush       Every guest flush waits for F_FULLFSYNC.
  --nvme-buffered-io         Buffered NVMe data path (diagnostic).
  --vtpm-state-dir DIR       TPM 2.0 whose swtpm state lives in DIR.
  --swtpm-bin CMD            swtpm command (swtpm).
  --swtpm-key-stdin          Read the 32-byte state key from standard input.

Guest agent and boot timing:
  --agent-service-control PATH  Run agent commands appended to PATH.
  --agent-service-command CMD   First command (whoami).
  --agent-clipboard-sync     Sync the clipboard.
  --agent-share-host DIR --agent-share-guest DIR   Shared folder.
  --agent-share-ms N (2000)  --agent-share-max-kb N (8192)
  --boot-timer, --boot-timer-ramfb-ms N, --boot-timer-desktop-agent, --boot-timer-desktop-checksum64 N
USAGE
}

parse_args() {
  TARGET="" VARS="" EVIDENCE_DIR="" FIRMWARE_CODE="" BUILD_PROFILE=debug SKIP_BUILD=0 DAILY=0 PRINT_POLICY=0
  RAM_MIB="" SMP_CPUS="" WATCHDOG_MS="" ENABLE_XHCI=0 DISPLAY_EXPORT=0 DISPLAY_EXPORT_MS=500
  VIRTIO_GPU=0 VIRTIO_GPU_3D=0 GPU_DEVICE_ID="" GPU_TRACE="" PERFORMANCE_RISK=balanced
  VTPM_STATE_DIR="" SWTPM_BIN=swtpm SWTPM_KEY_STDIN=0
  AGENT_CONTROL="" AGENT_COMMAND=whoami SHARE_HOST="" SHARE_GUEST="" SHARE_MS=2000 SHARE_MAX_KB=8192
  OPTION_ENV=()
  local option
  while (( $# )); do
    option="$1"; shift
    case "$option" in
      --no-watchdog) OPTION_ENV+=(BRIDGEVM_BOOT_PROBE_WATCHDOG_DISABLED=1); continue ;;
      --exit-on-reset) OPTION_ENV+=(BRIDGEVM_EXIT_ON_RESET=1); continue ;;
      --daily) DAILY=1; continue ;;
      --release) BUILD_PROFILE=release; continue ;;
      --skip-build) SKIP_BUILD=1; continue ;;
      --print-policy) PRINT_POLICY=1; continue ;;
      --enable-xhci) ENABLE_XHCI=1; continue ;;
      --virtio-gpu) VIRTIO_GPU=1; continue ;;
      --virtio-gpu-3d) VIRTIO_GPU_3D=1; continue ;;
      --virtio-net) OPTION_ENV+=(BRIDGEVM_VIRTIO_NET=1 BRIDGEVM_VIRTIO_NET_BACKEND=nat); continue ;;
      --hda) OPTION_ENV+=(BRIDGEVM_HDA=1); continue ;;
      --hda-coreaudio) OPTION_ENV+=(BRIDGEVM_HDA=1 BRIDGEVM_HDA_COREAUDIO=1); continue ;;
      --hda-microphone) OPTION_ENV+=(BRIDGEVM_HDA=1 BRIDGEVM_HDA_MICROPHONE=1); continue ;;
      --nvme-durable-flush) OPTION_ENV+=(BRIDGEVM_NVME_FLUSH=durable); continue ;;
      --nvme-buffered-io) OPTION_ENV+=(BRIDGEVM_NVME_BUFFERED_IO=1); continue ;;
      --swtpm-key-stdin) SWTPM_KEY_STDIN=1; continue ;;
      --agent-clipboard-sync) OPTION_ENV+=(BRIDGEVM_VIRTIO_CONSOLE_CLIPSYNC=1); continue ;;
      --boot-timer) OPTION_ENV+=(BRIDGEVM_BOOT_TIMER=1); continue ;;
      --boot-timer-desktop-agent)
        OPTION_ENV+=(BRIDGEVM_BOOT_TIMER=1 BRIDGEVM_BOOT_TIMER_DESKTOP_AGENT=1 BRIDGEVM_VIRTIO_CONSOLE=1); continue ;;
      --no-guest-disk-harvest) continue ;; # Nothing mounts the guest disk any more; older callers still say so.
      -h|--help) usage; exit 0 ;;
    esac
    (( $# )) || { usage; echo "FAIL: unknown option or missing value: $option" >&2; exit 2; }
    case "$option" in
      --target) TARGET="$1" ;;
      --vars) VARS="$1" ;;
      --evidence-dir) EVIDENCE_DIR="$1" ;;
      --firmware-code) FIRMWARE_CODE="$1" ;;
      --ram-mib) RAM_MIB="$1" ;;
      --smp-cpus) SMP_CPUS="$1" ;;
      --watchdog-ms) WATCHDOG_MS="$1" ;;
      --max-reboots) OPTION_ENV+=("BRIDGEVM_BOOT_PROBE_MAX_REBOOTS=$1") ;;
      --max-exits) OPTION_ENV+=("BRIDGEVM_BOOT_PROBE_MAX_EXITS=$1") ;;
      --input-control) OPTION_ENV+=("BRIDGEVM_INPUT_CONTROL=$1") ;;
      --ramfb-samples) OPTION_ENV+=("BRIDGEVM_RAMFB_SAMPLE_MS=$1") ;;
      --display-export-fb) DISPLAY_EXPORT=1; OPTION_ENV+=("BRIDGEVM_DISPLAY_EXPORT_FB=$1") ;;
      --display-export-ppm) DISPLAY_EXPORT=1; OPTION_ENV+=("BRIDGEVM_DISPLAY_EXPORT_PPM=$1") ;;
      --display-export-ms) DISPLAY_EXPORT_MS="$1" ;;
      --ramfb-display-export-ms) OPTION_ENV+=("BRIDGEVM_RAMFB_DISPLAY_EXPORT_MS=$1") ;;
      --guest-resolution) OPTION_ENV+=("BRIDGEVM_GUEST_RESOLUTION=$1") ;;
      --virtio-gpu-device-id) GPU_DEVICE_ID="$1" ;;
      --performance-risk) PERFORMANCE_RISK="$1" ;;
      --gpu-trace) GPU_TRACE="$1" ;;
      --gpu-trace-protocol) ;; # Venus is the only 3D protocol; the app still names it.
      --vtpm-state-dir) VTPM_STATE_DIR="$1" ;;
      --swtpm-bin) SWTPM_BIN="$1" ;;
      --agent-service-control) AGENT_CONTROL="$1" ;;
      --agent-service-command) AGENT_COMMAND="$1" ;;
      --agent-share-host) SHARE_HOST="$1" ;;
      --agent-share-guest) SHARE_GUEST="$1" ;;
      --agent-share-ms) SHARE_MS="$1" ;;
      --agent-share-max-kb) SHARE_MAX_KB="$1" ;;
      --boot-timer-ramfb-ms) OPTION_ENV+=(BRIDGEVM_BOOT_TIMER=1 "BRIDGEVM_BOOT_TIMER_RAMFB_MS=$1") ;;
      --boot-timer-desktop-checksum64) OPTION_ENV+=(BRIDGEVM_BOOT_TIMER=1 "BRIDGEVM_BOOT_TIMER_DESKTOP_CHECKSUM64=$1") ;;
      *) usage; echo "FAIL: unknown option: $option" >&2; exit 2 ;;
    esac
    shift
  done
  if [[ "$DAILY" == 1 ]]; then
    : "${RAM_MIB:=6144}" "${SMP_CPUS:=4}" "${WATCHDOG_MS:=86400000}"
    [[ "$SKIP_BUILD" == 1 ]] || BUILD_PROFILE=release
  fi
  : "${RAM_MIB:=4096}" "${WATCHDOG_MS:=900000}"
  [[ -n "$TARGET" && -n "$VARS" && -n "$EVIDENCE_DIR" ]] || { usage; exit 2; }
  if [[ -z "$FIRMWARE_CODE" ]]; then
    for FIRMWARE_CODE in "$ROOT/firmware/edk2-aarch64-secure-code.fd" \
      "$ROOT/crates/bridgevm-hvf/firmware/edk2-aarch64-secure-code.fd" \
      /opt/homebrew/share/qemu/edk2-aarch64-code.fd /usr/local/share/qemu/edk2-aarch64-code.fd; do
      [[ ! -f "$FIRMWARE_CODE" ]] || break
    done
  fi
  local file
  for file in "$TARGET" "$VARS" "$FIRMWARE_CODE"; do
    [[ -f "$file" ]] || { echo "FAIL: file not found: $file" >&2; exit 1; }
  done
}

# A packaged app runs only its own signed probe, and gives the vTPM key only to its own signed swtpm.
select_probe() {
  local target_dir="${CARGO_TARGET_DIR:-$ROOT/target}"
  if [[ "$ROOT" == *.app/Contents/Resources ]]; then
    /usr/bin/codesign --verify --deep --strict "${ROOT%/Contents/Resources}" >/dev/null 2>&1 \
      || { echo "FAIL: packaged app signature verification failed" >&2; exit 1; }
    SKIP_BUILD=1
    BIN="$ROOT/target/release/examples/hvf_gic_boot_probe"
    SWTPM_BIN="${ROOT%/Resources}/Helpers/swtpm"
  elif [[ -n "${BRIDGEVM_PREBUILT_PROBE:-}" ]]; then
    SKIP_BUILD=1
    BIN="$BRIDGEVM_PREBUILT_PROBE"
  else
    BIN="$target_dir/$BUILD_PROFILE/examples/hvf_gic_boot_probe"
  fi
}

build_probe() {
  [[ "$SKIP_BUILD" != 1 ]] || return 0
  local -a args=(build --manifest-path "$ROOT/Cargo.toml" -p bridgevm-hvf --example hvf_gic_boot_probe
    --target-dir "${CARGO_TARGET_DIR:-$ROOT/target}")
  [[ "$BUILD_PROFILE" != release ]] || args+=(--release)
  [[ "$VIRTIO_GPU_3D" != 1 ]] || args+=(--features venus)
  cargo "${args[@]}"
  codesign --sign - --entitlements "$ROOT/apps/macos/HvfRunner.entitlements" --force "$BIN"
}

# The probe sees only these inherited BRIDGEVM_* variables, so an old shell cannot attach another
# writable disk or switch guest commands on. Options win over them, except where noted below.
FORWARDED=" DATA_DISKS SECOND_DISPLAY SUSPEND_STATE GUEST_RTC_EPOCH GUEST_RESOLUTION NET_FORWARD BOOT_MENU_WAIT_MS
  BOOT_PROGRESS_KILL HOST_DIAGNOSTIC_STOP_REQUEST DISABLE_VIRTIO_ISO ENABLE_EL2 VBLANK_HZ DISPLAY_REFRESH_HZ
  XHCI_REPORT_INTERVAL_MS RAMFB_SAMPLE_UNTIL_COMPLETE RAMFB_DIRTY_WATCH NVME_FLUSH NVME_ASYNC_FLUSH NVME_UNLOCKED_IO
  VIRTIO_CONSOLE_AGENT_UPDATE VIRTIO_CONSOLE_AGENT_UPDATE_MARKER VIRTIO_CONSOLE_AGENT_UPDATE_SESSION
  HDA HDA_PCM_OUT HDA_COREAUDIO HDA_MICROPHONE HDA_CAPTURE_TEST_WAV HDA_COREAUDIO_TEST_REBUILD_MS
  VIRTIO_GPU VIRTIO_GPU_RES VIRTIO_GPU_TRACE_JSONL VIRTIO_GPU_TRACE_SUBMIT_PREFIX VIRTIO_GPU_HOSTMEM_MIB
  VIRTIO_GPU_DIRECT_RENDERER VIRTIO_GPU_IOSURFACE_SCANOUT VIRTIO_GPU_IOSURFACE_VERIFY VIRTIO_GPU_ASYNC_PRESENT
  TEST_SUSPEND_GAP_MS TEST_CLIP_PASTEBOARD HVF_FAKE_BATTERY KD_SERIAL_SOCKET DUMP_ON_RESET DUMP_ON_RESET_MAX
  SMP_TRACE TRACE_HDA TRACE_PL011 TRACE_MSIX TRACE_SPI TRACE_XHCI_MMIO TRACE_XHCI_BRINGUP TRACE_DCI5_EMISSION
  TRACE_VENUS_START "

build_probe_env() {
  local name
  PROBE_ENV=(
    "BRIDGEVM_NVME_DISK=$TARGET" BRIDGEVM_NVME_DISK_WRITABLE=1
    "BRIDGEVM_AARCH64_UEFI_CODE=$FIRMWARE_CODE" "BRIDGEVM_AARCH64_UEFI_VARS=$VARS" BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE=1
    "BRIDGEVM_RAM_MIB=$RAM_MIB" "BRIDGEVM_BOOT_PROBE_WATCHDOG_MS=$WATCHDOG_MS"
    BRIDGEVM_BOOT_PROBE_MAX_REBOOTS=8 BRIDGEVM_RAMFB=1 "BRIDGEVM_RAMFB_DUMP_DIR=$EVIDENCE_DIR/ramfb"
    "BRIDGEVM_RAMFB_SAMPLE_MS=1000,5000,15000,30000,60000,90000,120000"
    BRIDGEVM_RECENT_NVME_COMMANDS=4096 BRIDGEVM_RECENT_PCIE_MMIO=2048 BRIDGEVM_RECENT_PCIE_PIO=1024
  )
  for name in $FORWARDED; do
    name="BRIDGEVM_$name"
    [[ -z "${!name:-}" ]] || PROBE_ENV+=("$name=${!name}")
  done
  [[ -z "$SMP_CPUS" ]] || PROBE_ENV+=("BRIDGEVM_SMP_CPUS=$SMP_CPUS")
  [[ "$ENABLE_XHCI" == 1 ]] || PROBE_ENV+=(BRIDGEVM_DISABLE_XHCI=1)
  PROBE_ENV+=(${OPTION_ENV[@]+"${OPTION_ENV[@]}"})
  if [[ -n "$AGENT_CONTROL" ]]; then
    PROBE_ENV+=(BRIDGEVM_VIRTIO_CONSOLE=1 BRIDGEVM_VIRTIO_CONSOLE_TEST=1 BRIDGEVM_VIRTIO_CONSOLE_TEST_PERIODIC=1
      "BRIDGEVM_VIRTIO_CONSOLE_CMDS=$AGENT_COMMAND" "BRIDGEVM_VIRTIO_CONSOLE_TEST_TIMEOUT_MS=$WATCHDOG_MS"
      BRIDGEVM_VIRTIO_CONSOLE_SERVICE=1 "BRIDGEVM_VIRTIO_CONSOLE_CTL=$AGENT_CONTROL"
      "BRIDGEVM_VIRTIO_CONSOLE_PRINT_DIR=$EVIDENCE_DIR/print")
    [[ -z "$SHARE_HOST" ]] || PROBE_ENV+=("BRIDGEVM_VIRTIO_CONSOLE_SHARE=$SHARE_HOST::$SHARE_GUEST"
      "BRIDGEVM_VIRTIO_CONSOLE_SHARE_MS=$SHARE_MS" "BRIDGEVM_VIRTIO_CONSOLE_SHARE_MAX_KB=$SHARE_MAX_KB")
  fi
  if [[ "$VIRTIO_GPU_3D" == 1 ]]; then
    # The Venus renderer needs its render server and a BAR2 small enough for EDK2 to assign.
    local server="${RENDER_SERVER_EXEC_PATH:-${BRIDGEVM_VENUS_PREFIX:-${BRIDGEVM_3D_DIR:-$HOME/BridgeVM/3d}/prefix}/libexec/virgl_render_server}"
    PROBE_ENV+=(BRIDGEVM_VIRTIO_GPU=1 BRIDGEVM_VIRTIO_GPU_3D=1 BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL=venus
      "BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB=${BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB:-512}")
    [[ ! -x "$server" ]] || PROBE_ENV+=("RENDER_SERVER_EXEC_PATH=$server")
    [[ -z "$GPU_TRACE" ]] || PROBE_ENV+=("BRIDGEVM_VIRTIO_GPU_TRACE_JSONL=$GPU_TRACE")
    if [[ -n "$GPU_DEVICE_ID" ]]; then
      PROBE_ENV+=("BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID=0x${GPU_DEVICE_ID#0x}")
    else
      PROBE_ENV+=(BRIDGEVM_VIRTIO_GPU_3D_BIND_ID=1)
    fi
    # IOSurface serves the window; 100 ms paces the CPU fallback copy (0 would mean uncapped, not off).
    [[ "$PERFORMANCE_RISK" != aggressive ]] || PROBE_ENV+=(BRIDGEVM_VIRTIO_GPU_DIRECT_RENDERER=1
      BRIDGEVM_VIRTIO_GPU_ASYNC_SCANOUT=1 BRIDGEVM_VIRTIO_GPU_IOSURFACE_SCANOUT=1
      BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS=100)
  elif [[ "$VIRTIO_GPU" == 1 ]]; then
    PROBE_ENV+=(BRIDGEVM_VIRTIO_GPU=1)
  fi
  # The period belongs to every export: a framebuffer-only caller once fell back to a 16 ms readback.
  [[ "$DISPLAY_EXPORT" == 0 ]] || PROBE_ENV+=("BRIDGEVM_DISPLAY_EXPORT_MS=$DISPLAY_EXPORT_MS"
    "BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS=$DISPLAY_EXPORT_MS")
  # A/B knobs: the caller's value wins over the defaults above, 0 included.
  for name in BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS BRIDGEVM_VIRTIO_GPU_ASYNC_SCANOUT; do
    [[ -z "${!name:-}" ]] || PROBE_ENV+=("$name=${!name}")
  done
}

stop_owned() { # PID: TERM, then KILL after two seconds.
  local pid="$1" tries=0
  [[ -n "$pid" ]] || return 0
  kill -TERM "$pid" 2>/dev/null || return 0
  while kill -0 "$pid" 2>/dev/null && (( tries++ < 20 )); do sleep 0.1; done
  kill -KILL "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

start_swtpm() {
  local tries=0
  local -a key=()
  [[ -n "$VTPM_STATE_DIR" ]] || return 0
  install -d -m 700 "$VTPM_STATE_DIR"
  SWTPM_RUNTIME_DIR="$(mktemp -d "${TMPDIR:-/tmp}/bridgevm-vtpm.XXXXXX")"
  local data="$SWTPM_RUNTIME_DIR/data.sock" control="$SWTPM_RUNTIME_DIR/control.sock"
  # Only swtpm sees the key, on fd 0: bash would give a background command /dev/null, so pass stdin
  # explicitly and close our copy before the probe starts.
  [[ "$SWTPM_KEY_STDIN" != 1 ]] || key=(--key "fd=0,format=binary,mode=aes-256-cbc")
  "$SWTPM_BIN" socket --tpm2 --tpmstate "dir=$VTPM_STATE_DIR" \
    --server "type=unixio,path=$data,mode=0600" --ctrl "type=unixio,path=$control,mode=0600" \
    --flags not-need-init,startup-clear --log "file=$EVIDENCE_DIR/swtpm.log,level=20" \
    ${key[@]+"${key[@]}"} <&0 > "$EVIDENCE_DIR/swtpm-launch.log" 2>&1 &
  SWTPM_PID=$!
  exec 0</dev/null
  until [[ -S "$data" && -S "$control" ]]; do
    kill -0 "$SWTPM_PID" 2>/dev/null && (( tries++ < 100 )) || {
      echo "FAIL: swtpm did not start; see $EVIDENCE_DIR/swtpm-launch.log" >&2
      return 1
    }
    sleep 0.05
  done
  # The control socket lets the probe power-cycle the TPM on a guest reset.
  PROBE_ENV+=("BRIDGEVM_SWTPM_DATA_SOCKET=$data" "BRIDGEVM_SWTPM_CONTROL_SOCKET=$control")
}

stop_swtpm() {
  stop_owned "$SWTPM_PID"
  SWTPM_PID=""
  [[ -z "$SWTPM_RUNTIME_DIR" ]] || rm -rf -- "$SWTPM_RUNTIME_DIR"
  SWTPM_RUNTIME_DIR=""
}

cleanup() {
  local status=$?
  set +e
  # If the app is gone its pipe is too, and a job notice written there would kill us mid-cleanup.
  exec >> "$EVIDENCE_DIR/cleanup.txt" 2>&1
  stop_owned "$PROBE_PID"
  stop_swtpm
  printf 'cleanup_status=%s\n' "$status"
  exit "$status"
}

# With the agent service on, success means Windows itself shut down or suspended and its disk was written back.
guest_ended_cleanly() {
  local report="$ROOT/scripts/hvf-terminal-report.sh" log="$EVIDENCE_DIR/run.log"
  grep -q '^BVAGENT SERVICE start' "$log" \
    && { /bin/bash "$report" --require-system-off "$log" || /bin/bash "$report" --require-suspended "$log"; } \
    && /bin/bash "$report" --require-nvme-write-back "$log"
}

main() {
  local name status=0
  parse_args "$@"
  build_probe_env
  if [[ "$PRINT_POLICY" == 1 ]]; then
    printf '%s\n' "${PROBE_ENV[@]}"
    return 0
  fi
  select_probe
  install -d "$EVIDENCE_DIR/ramfb"
  PROBE_PID="" SWTPM_PID="" SWTPM_RUNTIME_DIR=""
  trap cleanup EXIT
  build_probe
  start_swtpm
  {
    date -u
    printf 'probe=%s\nfirmware_code=%s\nvtpm_enabled=%s\n' "$BIN" "$FIRMWARE_CODE" "$([[ -z "$VTPM_STATE_DIR" ]]; echo $?)"
    printf '%s\n' "${PROBE_ENV[@]}"
  } > "$EVIDENCE_DIR/preflight.txt"
  (
    for name in $(compgen -e BRIDGEVM_); do unset "$name"; done
    exec /usr/bin/env "${PROBE_ENV[@]}" "$BIN"
  ) > "$EVIDENCE_DIR/run.log" 2>&1 &
  PROBE_PID=$!
  wait "$PROBE_PID" || status=$?
  PROBE_PID=""
  if [[ "$status" == 0 && -n "$AGENT_CONTROL" ]] && ! guest_ended_cleanly; then
    echo "FAIL: Windows did not shut down cleanly; see $EVIDENCE_DIR/run.log" >&2
    status=1
  fi
  { printf 'run_status=%s\n' "$status"; ls -lh "$TARGET" "$VARS"; } > "$EVIDENCE_DIR/target-stat.txt"
  return "$status"
}

[[ "${BASH_SOURCE[0]}" != "$0" ]] || main "$@"
