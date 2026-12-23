#!/bin/bash
# Apple Silicon developer smoke, not an installer. Use a trusted, unbooted
# Fedora Cloud Base Generic aarch64 raw image and a signed HVF probe. Example:
#   qemu-img convert -f qcow2 -O raw Fedora-Cloud-Base-Generic-45-1.4.aarch64.qcow2 fedora.raw
#   scripts/linux/fedora-smoke.sh fedora.raw target/release/examples/hvf_gic_boot_probe scratch
# For Vulkan, pass the scripts/build-3d-host-stack.sh prefix as argument four
# and build the probe with --features venus. Only the guest clone installs RPMs.
set -euo pipefail
if (( $# < 3 || $# > 4 )); then
    echo 'usage: fedora-smoke.sh FEDORA_RAW PROBE SCRATCH_DIR [VENUS_PREFIX]' >&2
    exit 2
fi
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "$3/fedora.XXXXXXXX")
work=$(cd "$work" && pwd)
media=$work/media
mkdir "$media"
trap 'rm -rf "$media"' EXIT
echo "Logs: $work"
cp -c "$1" "$media/disk.raw"
cp /opt/homebrew/share/qemu/edk2-arm-vars.fd "$media/vars.fd"
probe=$2
gpu=()
prefix=${4:-}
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
            cat >> "$seed/user-data" <<'GUEST'
if ! timeout 240 dnf -y --disablerepo=updates --setopt=install_weak_deps=False --setopt=tsflags=nodocs install \
    mesa-vulkan-drivers gcc vulkan-loader-devel vulkan-headers >/tmp/install.log 2>&1; then
    tail -20 /tmp/install.log >/dev/ttyAMA0
    exit 1
fi
GUEST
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
            } >> "$seed/user-data"
        fi
    fi
    echo "report 'Fedora $stage OK'" >> "$seed/user-data"
    hdiutil makehybrid -iso -joliet -default-volume-name CIDATA -o "$seed.iso" "$seed"
    env -i PATH="$PATH" HOME="$HOME" BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX=0 \
        BRIDGEVM_RAM_MIB=3072 BRIDGEVM_SMP_CPUS=2 BRIDGEVM_DISABLE_XHCI=1 \
        BRIDGEVM_NVME_DISK="$media/disk.raw" BRIDGEVM_NVME_DISK_WRITABLE=1 \
        BRIDGEVM_NVME_DISK2="$seed.iso" BRIDGEVM_AARCH64_UEFI_VARS="$media/vars.fd" \
        BRIDGEVM_AARCH64_UEFI_VARS_WRITABLE=1 BRIDGEVM_BOOT_PROBE_MAX_REBOOTS=0 \
        BRIDGEVM_BOOT_PROBE_WATCHDOG_MS=310000 BRIDGEVM_BOOT_PROBE_SERIAL_OUT="$serial" \
        BRIDGEVM_VIRTIO_NET=1 BRIDGEVM_VIRTIO_NET_BACKEND=nat BRIDGEVM_RAMFB=1 \
        BRIDGEVM_VIRTIO_GPU=1 ${gpu[@]+"${gpu[@]}"} "$probe" > "$log" 2>&1
    "$here/../hvf-terminal-report.sh" --require-system-off "$log"
    tr -d '\r' < "$serial" | grep -aFx "Fedora $stage OK"
}
boot first
boot second
