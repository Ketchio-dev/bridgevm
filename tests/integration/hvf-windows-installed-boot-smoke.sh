#!/usr/bin/env bash
# The installed-boot wrapper, run with a fake probe and swtpm: what the probe is told, who gets the
# vTPM key, and when a run counts as clean.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WRAPPER="$ROOT/scripts/run-hvf-windows-installed-boot.sh"
STORE="$(mktemp -d /tmp/bridgevm-installed-boot.XXXXXX)"
trap 'rm -rf "$STORE"' EXIT
touch "$STORE/disk.raw" "$STORE/vars.fd" "$STORE/code.fd"
fail() { echo "FAIL: $*" >&2; exit 1; }
boot() {
  bash "$WRAPPER" --target "$STORE/disk.raw" --vars "$STORE/vars.fd" --firmware-code "$STORE/code.fd" \
    --evidence-dir "$STORE/evidence" "$@"
}
# The value the probe would see: the last one wins in env(1).
expect() { # OUTPUT NAME VALUE|unset
  local got
  got="$(grep "^BRIDGEVM_$2=" <<< "$1" | tail -1 | cut -d= -f2- || true)"
  [[ "${got:-unset}" == "$3" ]] || fail "$2 is ${got:-unset}, want $3"
}

app="$(boot --print-policy --display-export-ms 100 --ramfb-display-export-ms 33 --display-export-fb "$STORE/fb" \
  --smp-cpus 4 --nvme-durable-flush)"
expect "$app" DISPLAY_EXPORT_MS 100
expect "$app" VIRTIO_GPU_SCANOUT_READBACK_MS 100
expect "$app" RAMFB_DISPLAY_EXPORT_MS 33
expect "$app" NVME_FLUSH durable
expect "$app" SMP_CPUS 4
expect "$app" DISABLE_XHCI 1
expect "$app" VIRTIO_GPU unset
expect "$(boot --print-policy --virtio-gpu --enable-xhci)" VIRTIO_GPU_3D unset
expect "$(boot --print-policy --virtio-gpu --enable-xhci)" DISABLE_XHCI unset
three_d="$(BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS=0 boot --print-policy --virtio-gpu --virtio-gpu-3d \
  --virtio-gpu-device-id 1050 --performance-risk aggressive --gpu-trace-protocol venus)"
expect "$three_d" VIRTIO_GPU_3D 1
expect "$three_d" VIRTIO_GPU_PCI_DEVICE_ID 0x1050
expect "$three_d" VIRTIO_GPU_DIRECT_RENDERER 1
expect "$three_d" VIRTIO_GPU_SCANOUT_READBACK_MS 0
if boot --print-policy --no-such-option 2>/dev/null; then fail "an unknown option was accepted"; fi

cat > "$STORE/probe" <<'PROBE'
#!/bin/bash
env | grep '^BRIDGEVM_'
[[ -z "${BRIDGEVM_SWTPM_DATA_SOCKET:-}" ]] || [[ -S "$BRIDGEVM_SWTPM_DATA_SOCKET" && -S "$BRIDGEVM_SWTPM_CONTROL_SOCKET" ]] || exit 9
[[ -z "$(cat)" ]] || exit 8 # the vTPM key must not reach the probe
echo 'BVAGENT SERVICE start t=1'
printf '%s\n' '=== EDK2 boot probe (with Apple hv_gic) ===' "$(cat "$(dirname "$0")/stop")" \
  'host media: NVMe disk written back: /tmp/disk.raw (4096 bytes)' 'serial raw bytes: 0 output bytes: 0' \
  '--- serial (tail) ---' '' '--- end ---'
exit "$(cat "$(dirname "$0")/status")"
PROBE
chmod +x "$STORE/probe"
export BRIDGEVM_PREBUILT_PROBE="$STORE/probe"
run() { # STOP-LINE PROBE-STATUS WANTED-STATUS [options]
  local want="$3" got=0
  printf '%s' "$1" > "$STORE/stop"; printf '%s' "$2" > "$STORE/status"
  shift 3
  boot "$@" 2>/dev/null </dev/null || got=$?
  [[ "$got" == "$want" ]] || fail "exit $got, want $want: $(cat "$STORE/evidence/run.log")"
}
off='stop: PSCI 0x84000008 (system off)'
BRIDGEVM_NVME_DISK2=/tmp/other.raw BRIDGEVM_NVME_DISK2_WRITABLE=1 BRIDGEVM_DATA_DISKS=/tmp/data.raw \
  run "$off" 0 0 --agent-service-control "$STORE/ctl"
seen="$(cat "$STORE/evidence/run.log")"
expect "$seen" NVME_DISK2 unset
expect "$seen" DATA_DISKS /tmp/data.raw
expect "$seen" VIRTIO_CONSOLE_CTL "$STORE/ctl"
run 'stop: suspended to disk' 0 0 --agent-service-control "$STORE/ctl"
run 'stop: watchdog' 0 1 --agent-service-control "$STORE/ctl"
run 'stop: watchdog' 0 0
run "$off" 42 42 --agent-service-control "$STORE/ctl" --exit-on-reset

printf '%s' "$off" > "$STORE/stop"; printf 0 > "$STORE/status"
key=000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
xxd -r -p <<< "$key" | boot --vtpm-state-dir "$STORE/tpm" --swtpm-bin "$ROOT/tests/fixtures/fake-swtpm.py" --swtpm-key-stdin \
  || fail "vTPM run failed: $(cat "$STORE/evidence/run.log")"
[[ "$(cat "$STORE/tpm/fake-key.sha256")" == "$(xxd -r -p <<< "$key" | shasum -a 256 | cut -d' ' -f1)" ]] || fail "swtpm did not get the key"
[[ -f "$STORE/tpm/fake-state.persistent" ]] || fail "vTPM state was not kept"
socket="$(sed -n 's/^BRIDGEVM_SWTPM_DATA_SOCKET=//p' "$STORE/evidence/run.log")"
[[ -n "$socket" && ! -e "$(dirname "$socket")" ]] || fail "swtpm's socket directory was left behind"
! pgrep -f "$socket" >/dev/null || fail "swtpm was left running"

# The app is gone: its pipe is closed when the wrapper stops, and swtpm must still go.
printf '#!/bin/bash\necho "$BRIDGEVM_SWTPM_DATA_SOCKET"; exec sleep 600\n' > "$STORE/probe"
rm -r "$STORE/evidence"
bash -c 'echo $$ > "$1"; shift; exec bash "$@"' _ "$STORE/pid" "$WRAPPER" --target "$STORE/disk.raw" --vars "$STORE/vars.fd" \
  --firmware-code "$STORE/code.fd" --evidence-dir "$STORE/evidence" --vtpm-state-dir "$STORE/tpm" \
  --swtpm-bin "$ROOT/tests/fixtures/fake-swtpm.py" 2>&1 | true &
until [[ -s "$STORE/evidence/run.log" ]]; do sleep 0.1; done
socket="$(cat "$STORE/evidence/run.log")"
kill -TERM "$(cat "$STORE/pid")"
wait
grep -q '^cleanup_status=' "$STORE/evidence/cleanup.txt" || fail "cleanup was cut short"
! pgrep -f "$socket" >/dev/null || fail "swtpm outlived a closed app"
echo "PASS: installed-boot wrapper"
