#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT"

STORE="$(mktemp -d "/tmp/bridgevm-p3-gpu-readiness.XXXXXX")"
VENUS="$STORE/venus"
VENUS_REGISTERED="$STORE/venus-registered"
VIRGL="$STORE/virgl"
UNREGISTERED="$STORE/virgl-unregistered"

mkdir -p "$VENUS" "$VENUS_REGISTERED" "$VIRGL" "$UNREGISTERED"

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

assert_contains() {
  local haystack="$1"
  local needle="$2"
  local label="$3"
  case "$haystack" in
    *"$needle"*) ;;
    *) fail "$label missing '$needle'; got: $haystack" ;;
  esac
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
  if [[ "$capability" == "venus-registered" ]]; then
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
  elif [[ "$capability" != "kmd-only" ]]; then
    cat >>"$dir/viogpu3d.inf" <<'INF'

[DestinationDirs]
VioGpu3D_Files.Usermode=11

[VioGpu3D_Inst.NT]
CopyFiles=VioGpu3D_Files.Usermode
AddReg=VioGpu3D_DeviceSettings

[VioGpu3D_Files.Usermode]
viogpu_d3d10.dll,viogpu_d3d10_arm64.dll,,0
viogpu_wgl.dll,viogpu_wgl_arm64.dll,,0

[SourceDisksNames.arm64]
1="fixture disk",,,

[SourceDisksFiles.arm64]
viogpu_d3d10_arm64.dll=1,,
viogpu_wgl_arm64.dll=1,,
INF
    if [[ "$capability" == "registered" ]]; then
      cat >>"$dir/viogpu3d.inf" <<'INF'

[VioGpu3D_DeviceSettings]
HKR,,UserModeDriverName,0x00010000,%11%\viogpu_d3d10.dll,%11%\viogpu_d3d10.dll,%11%\viogpu_d3d10.dll,%11%\viogpu_d3d10.dll
HKR,,OpenGLDriverName,0x00010000,%11%\viogpu_wgl.dll
HKR,,InstalledDisplayDrivers,0x00010000,viogpu_d3d10,viogpu_d3d10,viogpu_d3d10
HKR,,OpenGLVersion,%REG_DWORD%,4096
HKR,,OpenGLFlags,%REG_DWORD%,3
INF
    fi
    write_minimal_pe "$dir/viogpu_d3d10_arm64.dll" 144 252
    write_minimal_pe "$dir/viogpu_wgl_arm64.dll" 144 252
  fi
}

write_package "$VENUS" venus
write_package "$VENUS_REGISTERED" venus venus-registered
write_package "$VIRGL" virgl registered
write_package "$UNREGISTERED" virgl unregistered

FAKE_VENUS_PROBE="$STORE/fake-venus-host-probe.sh"
cat >"$FAKE_VENUS_PROBE" <<'SH'
#!/usr/bin/env bash
printf 'requested_protocol=venus\n'
printf 'renderer_available=true\n'
printf 'host_renderer_venus=AVAILABLE\n'
printf 'VENUS_CAPSET_OK ver=0 size=160\n'
SH
chmod +x "$FAKE_VENUS_PROBE"

host_only_output="$(scripts/check-hvf-windows-p3-gpu-readiness.sh 2>&1)" ||
  fail "host-only readiness failed unexpectedly: $host_only_output"

assert_contains "$host_only_output" "host_preflight=PASS" "host-only readiness"
assert_contains "$host_only_output" "host_expected_capset_id=4" "host-only readiness"
assert_contains "$host_only_output" "driver_package=missing" "host-only readiness"
assert_contains "$host_only_output" "end_to_end_windows_3d=NOT_PASSED" "host-only readiness"
assert_contains "$host_only_output" "boot_ready=false" "host-only readiness"

missing_required_output="$(scripts/check-hvf-windows-p3-gpu-readiness.sh --require-driver-package 2>&1)" &&
  fail "missing required driver package unexpectedly passed: $missing_required_output"

assert_contains "$missing_required_output" "missing viogpu3d package" "missing required readiness"

VENUS_MANIFEST="$STORE/venus-manifest.txt"
venus_output="$(scripts/check-hvf-windows-p3-gpu-readiness.sh --driver-dir "$VENUS" --manifest "$VENUS_MANIFEST" 2>&1)" &&
  fail "KMD-only Venus package unexpectedly passed render readiness: $venus_output"

assert_contains "$venus_output" "host_protocol=venus" "venus readiness"
assert_contains "$venus_output" "expected_hwid=PCI\\VEN_1AF4&DEV_10F7" "venus readiness"
assert_contains "$venus_output" "manifest=$VENUS_MANIFEST" "venus readiness"
assert_contains "$venus_output" "package_capability=kmd-only" "venus readiness"
assert_contains "$venus_output" "render_candidate=false" "venus readiness"
assert_contains "$venus_output" "injection-ready but not a render candidate" "venus readiness"
assert_contains "$venus_output" "boot_ready=false" "venus readiness"
assert_file_contains "$VENUS_MANIFEST" "protocol=venus" "venus manifest"
assert_file_contains "$VENUS_MANIFEST" "expected_hwid=PCI\\VEN_1AF4&DEV_10F7" "venus manifest"
assert_file_contains "$VENUS_MANIFEST" $'file=sys\tsha256=' "venus manifest"

id_mismatch_output="$(
  scripts/check-hvf-windows-p3-gpu-readiness.sh --driver-dir "$VENUS" --pci-device-id 1050 2>&1
)" && fail "readiness unexpectedly accepted mismatched DEV_1050: $id_mismatch_output"

assert_contains "$id_mismatch_output" "expected_hwid=PCI\\VEN_1AF4&DEV_1050" "HWID mismatch readiness"
assert_contains "$id_mismatch_output" "does not advertise expected PCI\\VEN_1AF4&DEV_1050" "HWID mismatch readiness"

unregistered_output="$(scripts/check-hvf-windows-p3-gpu-readiness.sh --driver-dir "$UNREGISTERED" 2>&1)" &&
  fail "unregistered UMD package unexpectedly passed render readiness: $unregistered_output"

assert_contains "$unregistered_output" "package_capability=umd-payload-unregistered" "unregistered readiness"
assert_contains "$unregistered_output" "render_candidate=false" "unregistered readiness"
assert_contains "$unregistered_output" "user-mode-dlls-present-but-inf-registration-missing" "unregistered readiness"
assert_contains "$unregistered_output" "injection-ready but not a render candidate" "unregistered readiness"
assert_contains "$unregistered_output" "boot_ready=false" "unregistered readiness"

virgl_output="$(scripts/check-hvf-windows-p3-gpu-readiness.sh --driver-dir "$VIRGL" 2>&1)" &&
  fail "virgl readiness unexpectedly passed: $virgl_output"

assert_contains "$virgl_output" "driver_protocol=virgl" "virgl readiness"
assert_contains "$virgl_output" "driver_render_candidate=true" "virgl readiness"
assert_contains "$virgl_output" "boot_ready=false" "virgl readiness"
assert_contains "$virgl_output" "runs only Venus" "virgl readiness"

venus_ready_output="$(
  PROBE_HOST_RENDERER=1 \
    VENUS_HOST_RENDERER_PROBE="$FAKE_VENUS_PROBE" \
    scripts/check-hvf-windows-p3-gpu-readiness.sh --driver-dir "$VENUS_REGISTERED" 2>&1
)" || fail "registered Venus readiness failed: $venus_ready_output"

assert_contains "$venus_ready_output" "host_protocol=venus" "registered Venus readiness"
assert_contains "$venus_ready_output" "driver_protocol=venus" "registered Venus readiness"
assert_contains "$venus_ready_output" "driver_render_candidate=true" "registered Venus readiness"
assert_contains "$venus_ready_output" "host_renderer_venus_probe_command=$FAKE_VENUS_PROBE" "registered Venus readiness"
assert_contains "$venus_ready_output" "host_renderer_venus=AVAILABLE" "registered Venus readiness"
assert_contains "$venus_ready_output" "end_to_end_windows_3d=NOT_PASSED" "registered Venus readiness"
assert_contains "$venus_ready_output" "boot_ready=true" "registered Venus readiness"
assert_contains "$venus_ready_output" "--gpu-trace-protocol venus" "registered Venus readiness"
assert_contains "$venus_ready_output" "PASS: P3 Windows GPU readiness" "registered Venus readiness"

echo "PASS: Windows P3 GPU readiness smoke ($STORE)"
