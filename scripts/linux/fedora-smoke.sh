#!/bin/bash
# Apple Silicon developer smoke, not an installer. Use a trusted, unbooted
# Fedora Cloud Base Generic aarch64 raw image and a signed HVF probe. Example:
#   qemu-img convert -f qcow2 -O raw Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2 fedora.raw
#   scripts/linux/fedora-smoke.sh fedora.raw target/release/examples/hvf_gic_boot_probe scratch
# For Vulkan, pass the scripts/build-3d-host-stack.sh prefix as argument four
# and build the probe with --features venus. Only the guest clone installs RPMs.
# BRIDGEVM_LINUX_VENUS_DEPTH=1 adds D16 and D32 occlusion checks (host glslangValidator).
# Prepend --desktop for Fedora 45 GNOME/Wayland (host Python 3, guest RPM
# downloads). Check second.serial and desktop.log. The GTK pattern proves
# scanout, not acceleration. With a prefix, also verify offscreen Zink shader
# pixels and look for the moving Venus cube in the exported desktop.
# Set BRIDGEVM_LINUX_ZINK_DEPTH=1 with --desktop and a prefix to also test
# overlapping GL draws with depth testing off and on. BRIDGEVM_LINUX_ZINK_UNIFORM=1
# tests six frames moved by one vertex uniform. These are opt-in diagnostics:
# the stock pinned MoltenVK can fail both, even where the default shader passes.
# Add --devices after --desktop to also check xHCI key/button events, a live
# host resize and HDA playback in the guest (devices.log). Playback goes to a
# file: no Mac speaker or microphone is opened. Add --app-input after --devices
# to require Right and a primary click to repaint the focused Wayland client.
set -euo pipefail
desktop=0
devices=0
app_input=0
if [[ ${1:-} == --desktop ]]; then
    desktop=1
    shift
    if [[ ${1:-} == --devices ]]; then
        devices=1
        shift
        if [[ ${1:-} == --app-input ]]; then
            app_input=1
            shift
        fi
    fi
fi
if (( $# < 3 || $# > 4 )) || [[ ${1:-} == --app-input ]]; then
    echo 'usage: fedora-smoke.sh [--desktop [--devices [--app-input]]] FEDORA_RAW PROBE SCRATCH_DIR [VENUS_PREFIX]' >&2
    exit 2
fi
depth=${BRIDGEVM_LINUX_VENUS_DEPTH:-0}
if [[ $depth == 1 && -z ${4:-} ]]; then
    echo 'BRIDGEVM_LINUX_VENUS_DEPTH=1 requires VENUS_PREFIX' >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "$3/fedora.XXXXXXXX")
work=$(cd "$work" && pwd)
media=$work/media
mkdir "$media"
trap 'rm -rf "$media"' EXIT
echo "Logs: $work"
if [[ $depth == 1 ]]; then
    for shader in vert frag; do
        glslangValidator -V --vn "$shader" -o "$media/$shader.h" "$here/venus-depth.$shader"
    done
fi
cp -c "$1" "$media/disk.raw"
cp /opt/homebrew/share/qemu/edk2-arm-vars.fd "$media/vars.fd"
# The source image can be read-only. Only the private copies need writes.
chmod u+rw "$media/disk.raw" "$media/vars.fd"
probe=$2
gpu=()
prefix=${4:-}
scene=
if (( desktop )); then
    # Let Cloud's growpart/resizefs make room for GNOME on the clone only.
    truncate -s +5G "$media/disk.raw"
    if [[ -n $prefix && -f $here/venus-scene.sh ]]; then
        scene=$here/venus-scene.sh
    fi
fi
if [[ -n $prefix ]]; then
    prefix=$(cd "$prefix" && pwd)
    gpu=(BRIDGEVM_LINUX_VENUS=1 BRIDGEVM_VIRTIO_GPU_3D=1 BRIDGEVM_VIRTIO_GPU_3D_PROTOCOL=venus
         BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB=512
         "DYLD_FALLBACK_LIBRARY_PATH=$prefix/lib"
         "VK_ICD_FILENAMES=$prefix/share/vulkan/icd.d/MoltenVK_icd.json"
         "RENDER_SERVER_EXEC_PATH=$prefix/libexec/virgl_render_server")
fi

# A new NoCloud instance ID runs a different check on the same disk after a
# cold restart. Reopen ttyAMA0 for each message: getty can hang up the first fd.
boot() {
    local stage=$1 seed=$media/$1 log=$work/$1.log serial=$work/$1.serial
    local watchdog=310000 install_timeout=240 packages=() runner=()
    mkdir "$seed"
    printf 'instance-id: %s-%s\n' "${work##*/}" "$stage" > "$seed/meta-data"
    cat > "$seed/user-data" <<'GUEST'
#!/bin/bash
set -eu
# Let cloud-init finish writing its state and close its logging pipe first.
trap 'systemd-run --no-block --property=After=cloud-final.service /usr/bin/systemctl poweroff' EXIT
report() { printf '\n%s\n' "$*" >/dev/ttyAMA0; }
. /etc/os-release
[[ $ID == fedora && $(uname -m) == aarch64 ]]
report "Fedora $VERSION_ID $(uname -m)"
[[ $(runuser -l fedora -c 'id -un') == fedora ]]
ip -4 route show default | grep -q '^default via '
getent ahostsv4 fedoraproject.org >/dev/null
report 'Fedora user and network OK'
GUEST
    if [[ $stage == first ]]; then
        echo 'cat /proc/sys/kernel/random/boot_id >/var/tmp/bridgevm-boot' >> "$seed/user-data"
        if [[ -n $prefix ]]; then
            packages+=(mesa-vulkan-drivers gcc vulkan-loader-devel vulkan-headers)
        fi
        if (( desktop )); then
            watchdog=1320000
            install_timeout=1200
            packages+=(gdm gnome-session-wayland-session gnome-shell gnome-backgrounds
                       mesa-dri-drivers mesa-libEGL libglvnd-gles adwaita-sans-fonts gtk4 python3-gobject)
            if [[ -n $scene ]]; then packages+=(vulkan-tools vulkan-loader gawk libglvnd-devel); fi
            # Cloud images omit kernel-modules, which has snd-hda-intel. The
            # guest expands uname to match its running kernel.
            if (( devices )); then packages+=(alsa-utils "kernel-modules-\$(uname -r)"); fi
        fi
        if (( ${#packages[@]} )); then
            printf 'install_timeout=%s\npackages=(%s)\n' "$install_timeout" "${packages[*]}" >> "$seed/user-data"
            cat >> "$seed/user-data" <<'GUEST'
if ! timeout "$install_timeout" dnf -y --disablerepo=updates --setopt=install_weak_deps=False --setopt=tsflags=nodocs install \
    "${packages[@]}" >/tmp/install.log 2>&1; then
    tail -20 /tmp/install.log >/dev/ttyAMA0
    exit 1
fi
GUEST
        fi
        if (( desktop )); then
            # Start GDM ourselves after the second boot's existing checks.
            echo 'systemctl disable gdm.service' >> "$seed/user-data"
        fi
    else
        cat >> "$seed/user-data" <<'GUEST'
previous=$(cat /var/tmp/bridgevm-boot)
[[ -n $previous && $previous != "$(cat /proc/sys/kernel/random/boot_id)" ]]
report 'Fedora persistent disk OK'
GUEST
        if [[ -n $prefix ]]; then
            {
                echo "cat >/tmp/readback.c <<'SOURCE'"
                cat "$here/venus-readback.c"
                cat <<'GUEST'
SOURCE
gcc -Wall -Wextra -Werror /tmp/readback.c -lvulkan -o /tmp/readback 2>/dev/ttyAMA0
export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
timeout 30 /tmp/readback >/dev/ttyAMA0 2>&1
GUEST
                if [[ $depth == 1 ]]; then
                    for source in "$media/vert.h" "$media/frag.h" "$here/venus-depth.c"; do
                        echo "cat >/tmp/${source##*/} <<'SOURCE'"
                        cat "$source"
                        printf '\nSOURCE\n'
                    done
                    cat <<'GUEST'
gcc -std=c11 -Wall -Wextra -Werror /tmp/venus-depth.c -lvulkan -o /tmp/venus-depth 2>/dev/ttyAMA0
timeout 30 /tmp/venus-depth d16 >/dev/ttyAMA0 2>&1
timeout 30 /tmp/venus-depth d32 >/dev/ttyAMA0 2>&1
GUEST
                fi
            } >> "$seed/user-data"
        fi
        if (( desktop )); then
            watchdog=480000
            runner=(python3 "$here/fedora-desktop.py" "$media/desktop.ppm" "$work/desktop.log")
            local interval=250
            if [[ -n $scene ]]; then
                runner+=(--scene)
                interval=100  # PPM exports fall back to 500 ms below 100.
            fi
            gpu+=("BRIDGEVM_DISPLAY_EXPORT_PPM=$media/desktop.ppm" "BRIDGEVM_DISPLAY_EXPORT_MS=$interval")
            {
                echo 'umask 022; mkdir -p /usr/local/share/bridgevm'
                echo "cat >/usr/local/share/bridgevm/desktop.py <<'WINDOW'"
                cat "$here/fedora-desktop.py"
                echo WINDOW
                if [[ -n $scene ]]; then
                    if [[ ${BRIDGEVM_LINUX_ZINK_DEPTH:-} == 1 ]]; then
                        echo 'export BRIDGEVM_LINUX_ZINK_DEPTH=1'
                    fi
                    if [[ ${BRIDGEVM_LINUX_ZINK_UNIFORM:-} == 1 ]]; then
                        echo 'export BRIDGEVM_LINUX_ZINK_UNIFORM=1'
                    fi
                    echo "cat >/tmp/zink-shader.c <<'SHADER'"
                    cat "$here/zink-shader.c"
                    cat <<'GUEST'
SHADER
gcc -Wall -Wextra -Werror /tmp/zink-shader.c -lEGL -lGL -o /tmp/zink-shader 2>/dev/ttyAMA0
timeout 30 env EGL_PLATFORM=surfaceless MESA_LOADER_DRIVER_OVERRIDE=zink /tmp/zink-shader >/dev/ttyAMA0 2>&1
GUEST
                    echo "cat >/usr/local/share/bridgevm/venus-scene.sh <<'SCENE'"
                    cat "$scene"
                    printf '\nSCENE\n'
                fi
                if (( devices )); then
                    echo "cat >/usr/local/share/bridgevm/devices.py <<'DEVICES'"
                    cat "$here/fedora-devices.py"
                    echo DEVICES
                    echo "app_input=$app_input"
                fi
                cat "$here/fedora-desktop-guest.sh"
            } >> "$seed/user-data"
            if (( devices )); then
                watchdog=600000
                : > "$media/input"
                gpu+=(BRIDGEVM_DISABLE_XHCI=0 "BRIDGEVM_INPUT_CONTROL=$media/input"
                      BRIDGEVM_HDA=1 "BRIDGEVM_HDA_PCM_OUT=$media/playback.pcm")
                runner+=(python3 "$here/fedora-devices.py" "$media" "$work/devices.log" "$log")
                if (( app_input )); then
                    # A separate firmware framebuffer splits GNOME's absolute pointer coordinates.
                    gpu+=(BRIDGEVM_RAMFB=0)
                    runner+=(--app-input)
                else
                    gpu+=(BRIDGEVM_XHCI_SETUP_INPUT_ACTIONS=text:a
                          "BRIDGEVM_XHCI_SETUP_INPUT_SERIAL_MARKER=Fedora devices ready for input")
                    cat >> "$seed/user-data" <<'GUEST'
# The GNOME session is still running. PID 1 starts the check outside cloud-init's SELinux domain.
if ! systemd-run --wait --pipe --quiet --collect --property=RuntimeMaxSec=120 \
    python3 /usr/local/share/bridgevm/devices.py --guest >/run/devices.log 2>&1; then
    { cat /run/devices.log; dmesg | grep -Ei 'snd|hda|virtio_gpu|xhci|input:' | tail -30; } >/dev/ttyAMA0
    exit 1
fi
GUEST
                fi
            fi
        fi
    fi
    echo "report 'Fedora $stage OK'" >> "$seed/user-data"
    hdiutil makehybrid -iso -joliet -default-volume-name CIDATA -o "$seed.iso" "$seed"
    ${runner[@]+"${runner[@]}"} env -i PATH="$PATH" HOME="$HOME" BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX=0 \
        BRIDGEVM_RAM_MIB=3072 BRIDGEVM_SMP_CPUS=2 BRIDGEVM_DISABLE_XHCI=1 \
        BRIDGEVM_NVME_DISK="$media/disk.raw" BRIDGEVM_NVME_DISK_WRITABLE=1 \
        BRIDGEVM_NVME_DISK2="$seed.iso" BRIDGEVM_AARCH64_UEFI_VARS="$media/vars.fd" \
        BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE=1 BRIDGEVM_BOOT_PROBE_MAX_REBOOTS=0 \
        BRIDGEVM_BOOT_PROBE_WATCHDOG_MS=$watchdog BRIDGEVM_BOOT_PROBE_SERIAL_OUT="$serial" \
        BRIDGEVM_VIRTIO_NET=1 BRIDGEVM_VIRTIO_NET_BACKEND=nat BRIDGEVM_RAMFB=1 \
        BRIDGEVM_VIRTIO_GPU=1 ${gpu[@]+"${gpu[@]}"} "$probe" > "$log" 2>&1
    "$here/../hvf-terminal-report.sh" --require-system-off "$log"
    if [[ $depth == 1 && $stage == second ]]; then
        for format in d16 d32; do
            tr -d '\r' < "$serial" | grep -aFx "Venus: verified $format depth occlusion and controls (32768 RGBA8 pixels)"
        done
    fi
    if (( desktop )) && [[ $stage == second ]]; then
        cat "$work/desktop.log"
        tr -d '\r' < "$serial" | grep -aFx 'Fedora GNOME Wayland user session OK'
        if [[ -n $scene ]]; then
            tr -d '\r' < "$serial" | grep -aFx 'Zink: verified two offscreen GL shader frames'
            if [[ ${BRIDGEVM_LINUX_ZINK_DEPTH:-} == 1 ]]; then
                tr -d '\r' < "$serial" | grep -aFx 'Zink: verified depth occlusion and disabled control'
            fi
            if [[ ${BRIDGEVM_LINUX_ZINK_UNIFORM:-} == 1 ]]; then
                tr -d '\r' < "$serial" | grep -aFx 'Zink: verified six uniform-driven GL frames (24576 pixels)'
            fi
            tr -d '\r' < "$serial" | grep -aFx 'Venus: vkcube Wayland scene OK'
        fi
        if (( devices )); then
            cat "$work/devices.log"
            tr -d '\r' < "$serial" | grep -a '^Fedora devices'
            if (( app_input )); then
                for receipt in 'Shell ready' 'GTK Right OK' 'GTK click OK'; do
                    tr -d '\r' < "$serial" | grep -aFx "Fedora devices: $receipt" >/dev/null
                done
            fi
            grep -Fxq 'Fedora devices host OK' "$work/devices.log"
            tr -d '\r' < "$serial" | grep -aFx 'Fedora devices guest OK' >/dev/null
        fi
    fi
    tr -d '\r' < "$serial" | grep -aFx "Fedora $stage OK"
}
boot first
boot second
