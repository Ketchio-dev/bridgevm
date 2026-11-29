#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

STORE="$(mktemp -d "/tmp/bridgevm-installed-p3-readiness.XXXXXX")"
VENUS="$STORE/venus"
VENUS_REGISTERED="$STORE/venus-registered"

mkdir -p "$VENUS" "$VENUS_REGISTERED"

write_minimal_pe() {
  local path="$1"
  local machine_low_octal="$2"
  local machine_high_octal="$3"

  dd if=/dev/zero of="$path" bs=512 count=1 >/dev/null 2>&1
  printf 'MZ' | dd of="$path" bs=1 seek=0 conv=notrunc >/dev/null 2>&1
  printf '\200\000\000\000' | dd of="$path" bs=1 seek=60 conv=notrunc >/dev/null 2>&1
  printf "PE\000\000\\$machine_low_octal\\$machine_high_octal" |
    dd of="$path" bs=1 seek=128 conv=notrunc >/dev/null 2>&1
}

fail() {
  echo "FAIL: $*" >&2
  echo "Store preserved at $STORE" >&2
  exit 1
}

assert_file_contains() {
  local path="$1"
  local needle="$2"
  local label="$3"
  [[ -f "$path" ]] || fail "$label file missing: $path"
  grep -Fq "$needle" "$path" || fail "$label missing '$needle' in $path"
}

write_package() {
  local dir="$1"
  local protocol="$2"
  local capability="${3:-kmd-only}"

  cat >"$dir/viogpu3d.inf" <<INF
[Manufacturer]
%RedHat% = RedHat,NTarm64

[RedHat.NTarm64]
%VirtioGpu3D.DeviceDesc% = VioGpu3D_Inst, PCI\\VEN_1AF4&DEV_10F7

; BridgeVMProtocol=$protocol
INF
  write_minimal_pe "$dir/viogpu3d.sys" 144 252
  printf 'fake catalog\n' >"$dir/viogpu3d.cat"
  if [[ "$capability" == "registered" ]]; then
    cat >>"$dir/viogpu3d.inf" <<'INF'

[DestinationDirs]
VioGpu3D_Files.Usermode=13

[VioGpu3D_Inst.NT]
CopyFiles=VioGpu3D_Files.Usermode
AddReg=VioGpu3D_DeviceSettings

[VioGpu3D_Files.Usermode]
viogpu_d3d10.dll,,,0
vulkan_virtio.dll,,,0
virtio_icd.arm64.json,,,0

[VioGpu3D_DeviceSettings]
HKR,,UserModeDriverName,0x00010000,%13%\viogpu_d3d10.dll,%13%\viogpu_d3d10.dll,%13%\viogpu_d3d10.dll,%13%\viogpu_d3d10.dll
HKR,,InstalledDisplayDrivers,0x00010000,viogpu_d3d10
HKR,,VulkanDriverName,0x00000000,%13%\virtio_icd.arm64.json
HKR,,OpenGLVersion,0x00010001,4096
HKR,,OpenGLFlags,0x00010001,3

[SourceDisksNames.arm64]
1="venus fixture disk",,,

[SourceDisksFiles.arm64]
viogpu_d3d10.dll=1,,
vulkan_virtio.dll=1,,
virtio_icd.arm64.json=1,,
INF
    write_minimal_pe "$dir/viogpu_d3d10.dll" 144 252
    write_minimal_pe "$dir/vulkan_virtio.dll" 144 252
    printf '%s\n' '{"ICD":{"api_version":"1.4.0","library_arch":"64","library_path":".\\vulkan_virtio.dll"},"file_format_version":"1.0.1"}' \
      >"$dir/virtio_icd.arm64.json"
    # The D3D10 UMD name also matches the VirGL scan, so name the protocol.
    printf 'VIOGPU3D_PROTOCOL=venus\n' >"$dir/bridgevm-package-provenance.env"
  fi
}

write_package "$VENUS" venus
write_package "$VENUS_REGISTERED" venus registered

source scripts/run-hvf-windows-installed-boot-args.sh
source scripts/run-hvf-windows-installed-boot-runner.sh

EVIDENCE_DIR="$STORE/venus-evidence"
mkdir -p "$EVIDENCE_DIR"
VIRTIO_GPU_3D="1"
VIOGPU3D_DIR="$VENUS"
REQUIRE_VIOGPU3D_READINESS="1"
GPU_TRACE_PROTOCOL="venus"
RUN_STATUS="0"

if write_p3_gpu_readiness; then
  fail "KMD-only Venus package unexpectedly passed render readiness"
fi

[[ "$RUN_STATUS" != "0" ]] || fail "KMD-only Venus readiness did not raise RUN_STATUS"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "host_preflight=PASS" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "host_expected_capset_id=4" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "expected_hwid=PCI\\VEN_1AF4&DEV_10F7" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "package_capability=kmd-only" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "render_candidate=false" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "injection-ready but not a render candidate" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "boot_ready=false" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "manifest=$EVIDENCE_DIR/viogpu3d-package-manifest.txt" "venus readiness"
assert_file_contains "$EVIDENCE_DIR/viogpu3d-package-manifest.txt" "protocol=venus" "venus package manifest"
assert_file_contains "$EVIDENCE_DIR/viogpu3d-package-manifest.txt" "expected_hwid=PCI\\VEN_1AF4&DEV_10F7" "venus package manifest"
assert_file_contains "$EVIDENCE_DIR/viogpu3d-package-manifest.txt" $'file=sys\tsha256=' "venus package manifest"

EVIDENCE_DIR="$STORE/venus-registered-evidence"
mkdir -p "$EVIDENCE_DIR"
VIOGPU3D_DIR="$VENUS_REGISTERED"
GPU_TRACE_PROTOCOL="auto"
RUN_STATUS="0"

write_p3_gpu_readiness || fail "registered Venus readiness unexpectedly failed"

[[ "$RUN_STATUS" == "0" ]] || fail "registered Venus readiness changed RUN_STATUS to $RUN_STATUS"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "host_protocol=venus" "registered Venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "driver_protocol=venus" "registered Venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "driver_render_candidate=true" "registered Venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "end_to_end_windows_3d=NOT_PASSED" "registered Venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "boot_ready=true" "registered Venus readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "status=0" "registered Venus readiness"

EVIDENCE_DIR="$STORE/missing-evidence"
mkdir -p "$EVIDENCE_DIR"
VIOGPU3D_DIR=""
GPU_TRACE_PROTOCOL="venus"
RUN_STATUS="0"

if write_p3_gpu_readiness; then
  fail "missing required package readiness unexpectedly passed"
fi

[[ "$RUN_STATUS" != "0" ]] || fail "missing package readiness did not raise RUN_STATUS"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "driver_package=missing" "missing readiness"
assert_file_contains "$EVIDENCE_DIR/p3-gpu-readiness.txt" "missing viogpu3d package" "missing readiness"

echo "PASS: installed Windows P3 readiness runner smoke ($STORE)"
