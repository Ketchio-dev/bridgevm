#!/bin/bash
# Exercise simulated Fedora tool output through the guest entry point without a GPU or VM.
set -euo pipefail
scene=$(dirname "$0")/venus-scene.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export PATH="$work:$PATH" XDG_RUNTIME_DIR="$work" WAYLAND_DISPLAY=wayland-0
export VK_DRIVER_FILES=unrelated.json DISPLAY=:1
cat >"$work/timeout" <<'STUB'
#!/bin/bash
set -eu
[[ $VK_DRIVER_FILES == /usr/share/vulkan/icd.d/virtio_icd.aarch64.json && -z ${DISPLAY:-} ]]
shift 3 # -k grace duration
name='Virtio-GPU Venus (Apple M4)'
if [[ $* == 'vulkaninfo --summary' ]]; then
    driver=MESA_VENUS
    [[ $sample != wrong-driver ]] || driver=MESA_LLVMPIPE
    type=INTEGRATED_GPU
    [[ $sample != cpu ]] || type=CPU
    printf 'GPU0:\n deviceType = PHYSICAL_DEVICE_TYPE_%s\n deviceName = %s\n driverID = DRIVER_ID_%s\n' "$type" "$name" "$driver"
    exit 0
fi
[[ $* == 'vkcube --wsi wayland --gpu_number 0 --c 180' && $WAYLAND_DEBUG == client ]]
[[ $MESA_VK_WSI_DEBUG == sw,noshm ]]
[[ $sample != software ]] || name='llvmpipe (LLVM)'
echo "Selected GPU 0: $name, type: IntegratedGpu, apiVersion: 1" >&2
for ((i=0; i<180; i++)); do
    buffer=$((10 + i % 3))
    if [[ $sample != early-close || $i -lt 179 ]]; then
        echo "[00:00:00.000001] {mesa}  -> wl_surface#4.attach(wl_buffer#$buffer, 0, 0)"
    fi
    echo ' -> wl_surface#4.commit()'
    echo ' -> wl_surface#4.commit()' # empty FIFO commit
    [[ $sample != unrelated-release ]] || buffer=99
    echo "{mesa} wl_buffer#$buffer.release()"
done >&2
[[ $sample != timeout ]] || exit 124
STUB
chmod +x "$work/timeout"
marker='Venus: vkcube Wayland scene OK'
sample=ok bash "$scene" >"$work/out"
grep -Fxq 'Venus: Wayland buffer commits=180 releases=180' "$work/out"
grep -Fxq "$marker" "$work/out"
for bad in wrong-driver cpu software early-close unrelated-release timeout; do
    if sample=$bad bash "$scene" >"$work/out" 2>&1 || grep -Fxq "$marker" "$work/out"; then
        echo "Incorrectly accepted $bad" >&2
        exit 1
    fi
done
echo 'Venus scene fixture checks passed'
