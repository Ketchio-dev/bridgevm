#!/bin/bash
# Fedora aarch64: run as the logged-in user in a Wayland session.
# Needs mesa-vulkan-drivers, vulkan-loader, vulkan-tools, coreutils and awk.
# Buffer releases prove compositor interaction, not the contents of the display.
set -euo pipefail
: "${XDG_RUNTIME_DIR:?Run inside the Wayland session}"
: "${WAYLAND_DISPLAY:?Run inside the Wayland session}"
export LC_ALL=C NO_COLOR=1
unset DISPLAY VK_ICD_FILENAMES
export VK_DRIVER_FILES=/usr/share/vulkan/icd.d/virtio_icd.aarch64.json
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Pin both processes to GPU 0. Check its driver ID, not just the marketing name.
timeout -k 2 15 vulkaninfo --summary >"$work/info" || {
    status=$?
    echo "vulkaninfo failed (status $status)" >&2
    exit "$status"
}
if ! gpu=$(awk '
    $1 ~ /^GPU[0-9]+:$/ { gpu0 = ($1 == "GPU0:") }
    gpu0 && $1 == "driverID"   { venus = ($3 == "DRIVER_ID_MESA_VENUS") }
    gpu0 && $1 == "deviceType" { hw = ($3 ~ /^PHYSICAL_DEVICE_TYPE_(INTEGRATED|DISCRETE|VIRTUAL)_GPU$/) }
    gpu0 && $1 == "deviceName" { sub(/^[^=]*= */, ""); name = $0 }
    END {
        if (!venus || !hw || name !~ /Apple/ || tolower(name) ~ /llvmpipe|lavapipe|swiftshader|softpipe/) exit 1
        print name
    }
' "$work/info"); then
    echo 'Expected GPU 0 to be Mesa Venus on an Apple GPU' >&2
    grep -E 'GPU[0-9]+:|driverID|deviceType|deviceName' "$work/info" >&2 || :
    exit 1
fi

echo "Venus: GPU 0 DRIVER_ID_MESA_VENUS: $gpu"
# The Mac CGL renderer cannot import the client's dma-buf into GNOME's
# VirGL context. Keep Vulkan on Venus, but present via a CPU copy to wl_shm.
# Give the host scanout sampler time to see more than one orientation.
frames=180
MESA_VK_WSI_DEBUG=sw,noshm WAYLAND_DEBUG=client timeout -k 2 45 vkcube --wsi wayland --gpu_number 0 --c "$frames" \
        >"$work/cube" 2>&1 || {
    status=$?
    echo "Wayland vkcube failed (status $status)" >&2
    tail -20 "$work/cube" >&2
    exit "$status"
}

# vkcube can exit cleanly on window close. Count only commits with a fresh
# buffer attachment (not initial configure or empty FIFO commits), and match
# incoming releases to those buffers. Wayland uses # or @ before object IDs.
awk -v gpu="$gpu" -v frames="$frames" '
    /^Selected GPU / {
        print
        selected = index($0, "Selected GPU 0: " gpu ", type: ") == 1 && /type: (Integrated|Discrete|Virtual)Gpu(,|$)/
    }
    match($0, /wl_(surface|buffer)[#@][0-9]+\./) {
        split(substr($0, RSTART), a, /[.(,]/)
        obj = a[1]
        if (a[2] == "attach") pending[obj] = a[3]
        if (a[2] == "commit" && pending[obj] ~ /^wl_buffer[#@][0-9]+$/) {
            busy[pending[obj]] = 1
            delete pending[obj]
            commits++
        }
        if (a[2] == "release" && busy[obj]) {
            delete busy[obj]
            releases++
        }
    }
    END {
        printf "Venus: Wayland buffer commits=%d releases=%d\n", commits, releases
        if (!selected || commits < frames || releases < 2) {
            print "Expected the selected Venus GPU and a complete Wayland buffer exchange" > "/dev/stderr"
            exit 1
        }
    }
' "$work/cube"
echo 'Venus: vkcube Wayland scene OK'
