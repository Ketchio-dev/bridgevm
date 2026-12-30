//! Explicit device-surface environment for a typed helper generation.
use super::DeviceSurfaces;

/// The ramfb export thread's period, the app's `--ramfb-display-export-ms`:
/// without virtio-gpu it fills display.fb at ~30 fps. `display_export_ms`
/// still paces the virtio-gpu readback and is unchanged by it.
const RAMFB_DISPLAY_EXPORT_MS: u64 = 33;

pub(super) fn env(surfaces: &DeviceSurfaces) -> Vec<(&'static str, String)> {
    let mut env = Vec::new();
    let evidence = |name: &str| surfaces.evidence_dir.join(name).display().to_string();
    // Serial output is guest data. Only a diagnostic boot probe may stop on it.
    env.push(("BRIDGEVM_BOOT_PROBE_STOP_ON_LINUX", "0".to_string()));
    if surfaces.linux_guest {
        // Linux keeps ramfb as a second monitor the window can't show, so the
        // firmware uses the virtio-gpu too (as scripts/linux/run-desktop.py).
        env.push(("BRIDGEVM_LINUX_KEYBOARD", "1".to_string()));
        if surfaces.nested_virtualization {
            env.push(("BRIDGEVM_NESTED_VIRTUALIZATION", "1".to_string()));
        }
        // Linux reads the hardware clock as UTC, Windows as local time.
        env.push(("BRIDGEVM_RTC_UTC", "1".to_string()));
    } else {
        env.push(("BRIDGEVM_RAMFB", "1".to_string()));
        env.push(("BRIDGEVM_RAMFB_DUMP_DIR", evidence("ramfb")));
    }
    // No PPM feed: the app reads display.fb, and the PPM path costs a full
    // frame checksum and file rewrite per interval for a file nobody opens.
    env.push(("BRIDGEVM_DISPLAY_EXPORT_FB", evidence("display.fb")));
    let export_ms = surfaces.display_export_ms.to_string();
    env.push(("BRIDGEVM_DISPLAY_EXPORT_MS", export_ms.clone()));
    env.push(("BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS", export_ms));
    let ramfb_ms = RAMFB_DISPLAY_EXPORT_MS.to_string();
    env.push(("BRIDGEVM_RAMFB_DISPLAY_EXPORT_MS", ramfb_ms));
    match &surfaces.input_control {
        Some(control) => {
            env.push(("BRIDGEVM_INPUT_CONTROL", control.display().to_string()));
        }
        None => {
            env.push(("BRIDGEVM_DISABLE_XHCI", "1".to_string()));
        }
    }
    if surfaces.clipboard_sync {
        env.push(("BRIDGEVM_VIRTIO_CONSOLE_CLIPSYNC", "1".to_string()));
    }
    // Windows print jobs for the Mac land here; the app prints and deletes them.
    env.push(("BRIDGEVM_VIRTIO_CONSOLE_PRINT_DIR", evidence("print")));
    if let (Some(share), true) = (&surfaces.share, surfaces.linux_guest) {
        // Linux mounts it itself (virtio_fs); no copies go through an agent.
        env.push(("BRIDGEVM_LINUX_SHARE", share.host_dir.display().to_string()));
    } else if let Some(share) = &surfaces.share {
        // A Mac name can contain "::". A copy-only path must never reach an
        // older helper as the writable host directory of a two-way share.
        env.push((
            if share.to_windows_only {
                "BRIDGEVM_VIRTIO_CONSOLE_SHARE_TO_WINDOWS"
            } else {
                "BRIDGEVM_VIRTIO_CONSOLE_SHARE_HOST"
            },
            share.host_dir.display().to_string(),
        ));
        env.push((
            "BRIDGEVM_VIRTIO_CONSOLE_SHARE_GUEST",
            share.guest_dir.clone(),
        ));
        env.push((
            "BRIDGEVM_VIRTIO_CONSOLE_SHARE_MS",
            share.interval_ms.to_string(),
        ));
        env.push((
            "BRIDGEVM_VIRTIO_CONSOLE_SHARE_MAX_KB",
            share.max_kb.to_string(),
        ));
        if !share.extra_copies.is_empty() {
            env.push((
                "BRIDGEVM_VIRTIO_CONSOLE_COPY_FOLDERS",
                serde_json::to_string(&share.extra_copies).expect("string pairs"),
            ));
        }
    }
    // Checked at each start: the user may delete the ISO, or unplug its drive,
    // once Linux is installed. The helper can't start without a named ISO.
    if let Some(iso) = &surfaces.installer_iso {
        if std::fs::File::open(iso).is_ok() {
            env.push(("BRIDGEVM_INSTALLER_ISO", iso.display().to_string()));
            env.push(("BRIDGEVM_DISK_BOOTS_FIRST", "1".to_string()));
        }
    }
    if let Some(tools) = &surfaces.guest_tools {
        env.push(("BRIDGEVM_GUEST_TOOLS", tools.display().to_string()));
    }
    if !surfaces.data_disks.is_empty() {
        let paths = surfaces.data_disks.iter().map(|p| p.display().to_string());
        env.push(("BRIDGEVM_DATA_DISKS", paths.collect::<Vec<_>>().join("\n")));
    }
    if let Some(state) = &surfaces.suspend_state {
        env.push(("BRIDGEVM_SUSPEND_STATE", state.display().to_string()));
    }
    if let Some(directory) = &surfaces.rollback_dir {
        env.push(("BRIDGEVM_ROLLBACK_DIR", directory.display().to_string()));
    }
    if surfaces.second_display {
        env.push(("BRIDGEVM_SECOND_DISPLAY", "1".to_string()));
    }
    if let Some(update) = &surfaces.agent_update {
        let marker = update.marker.display().to_string();
        env.push((
            "BRIDGEVM_VIRTIO_CONSOLE_AGENT_UPDATE",
            update.dir.display().to_string(),
        ));
        env.push(("BRIDGEVM_VIRTIO_CONSOLE_AGENT_UPDATE_MARKER", marker));
        env.push((
            "BRIDGEVM_VIRTIO_CONSOLE_AGENT_UPDATE_SESSION",
            update.session.clone(),
        ));
    }
    if surfaces.virtio_net {
        env.push(("BRIDGEVM_VIRTIO_NET", "1".to_string()));
        if !surfaces.net_forwards.is_empty() {
            let pairs = surfaces
                .net_forwards
                .iter()
                .map(|(host, guest)| format!("{host}:{guest}"));
            env.push(("BRIDGEVM_NET_FORWARD", pairs.collect::<Vec<_>>().join(",")));
        }
    }
    if surfaces.gamepad {
        env.push(("BRIDGEVM_USB_GAMEPAD", "1".to_string()));
    }
    if let Some(pid) = surfaces.camera_app_pid {
        env.push(("BRIDGEVM_USB_CAMERA_APP_PID", pid.to_string()));
    }
    if surfaces.hda_audio {
        env.push(("BRIDGEVM_HDA", "1".to_string()));
        env.push(("BRIDGEVM_HDA_COREAUDIO", "1".to_string()));
        if surfaces.hda_microphone {
            env.push(("BRIDGEVM_HDA_MICROPHONE", "1".to_string()));
        }
    }
    if surfaces.nvme_buffered_io {
        env.push(("BRIDGEVM_NVME_BUFFERED_IO", "1".to_string()));
    }
    if surfaces.nvme_durable_flush {
        env.push(("BRIDGEVM_NVME_FLUSH", "durable".to_string()));
    }
    if let Some(resolution) = &surfaces.guest_resolution {
        env.push(("BRIDGEVM_GUEST_RESOLUTION", resolution.clone()));
    }
    if let Some(hz) = surfaces.display_refresh_hz {
        env.push(("BRIDGEVM_DISPLAY_REFRESH_HZ", hz.to_string()));
    }
    if let Some(gpu) = &surfaces.virtio_gpu_3d {
        // Venus with the threaded renderer, as the signed viogpu3d driver was
        // proven on, and a BAR2 EDK2 can assign. The render server inherits
        // this environment: MoltenVK through the ICD file, DXMT for Direct3D.
        let path = |path: &std::path::Path| path.display().to_string();
        let stack = &gpu.stack;
        env.push(("BRIDGEVM_VIRTIO_GPU", "1".to_string()));
        env.push(("BRIDGEVM_VIRTIO_GPU_3D", "1".to_string()));
        env.push(("BRIDGEVM_VIRTIO_GPU_HOSTMEM_MIB", "512".to_string()));
        env.push(("RENDER_SERVER_EXEC_PATH", path(&stack.render_server)));
        env.push(("VK_ICD_FILENAMES", path(&stack.icd)));
        if surfaces.linux_guest {
            // Vulkan for Mesa's own Venus driver; there is no Direct3D to forward.
            env.push(("BRIDGEVM_LINUX_VENUS", "1".to_string()));
        } else {
            env.push(("NPT_BACKEND", "dxmt".to_string()));
            env.push(("NPT_D3D11_LIBRARY_PATH", path(&stack.dxmt)));
            env.push(("NPT_DXGI_LIBRARY_PATH", path(&stack.dxmt)));
        }
        // DXMT otherwise writes _dxmt.log into the working directory, which for
        // the app is its own Contents/Resources: the file breaks the bundle's
        // seal and every later start is refused. Its messages still reach
        // run.log through stderr.
        env.push(("DXMT_LOG_PATH", "none".to_string()));
        match &gpu.device_id {
            Some(device_id) => env.push((
                "BRIDGEVM_VIRTIO_GPU_PCI_DEVICE_ID",
                format!("0x{device_id}"),
            )),
            None => env.push(("BRIDGEVM_VIRTIO_GPU_3D_BIND_ID", "1".to_string())),
        }
    } else if surfaces.virtio_gpu_2d {
        // The device alone, at its default 1AF4:1050 identity: no 3D backend,
        // bind alias or trace. ramfb above stays for firmware and driverless boots.
        env.push(("BRIDGEVM_VIRTIO_GPU", "1".to_string()));
    }
    if surfaces.host_diagnostic_stop {
        env.push((
            "BRIDGEVM_HOST_DIAGNOSTIC_STOP_REQUEST",
            evidence("diagnostic-stop.request"),
        ));
    }
    env
}

#[cfg(test)]
#[path = "vm_process_surfaces_tests.rs"]
pub(super) mod tests;
