use super::*;
use crate::probe_config::ProbeConfig;

/// What the app reads about the disc drive.
pub(crate) fn report_disc(path: Option<&Path>, changed: std::io::Result<()>) {
    match (path, changed) {
        (Some(path), Ok(())) => println!("BVDISC inserted: {}", path.display()),
        (Some(path), Err(error)) => println!("BVDISC failed: {}: {error}", path.display()),
        (None, _) => println!("BVDISC ejected"),
    }
}

pub(crate) fn attach_boot_media(platform: &mut VirtPlatform, config: &ProbeConfig) {
    let (media, devices) = (&config.media, config.platform_cfg.devices);
    // Persisted with the vars at exit, like a choice made in the firmware setup.
    let chosen = config.guest_resolution.as_deref();
    let ramfb_desktop = !devices.virtio_gpu_present;
    let desktop = guest_resolution(chosen, platform.flash_vars_mut(), ramfb_desktop);
    if let Some(mode) = desktop {
        agent_console::request_desktop_mode(mode);
    }
    if let Some(nvme) = media.nvme_disk.as_ref() {
        platform
            .attach_nvme_raw_file(&nvme.path, nvme.write_back)
            .unwrap_or_else(|e| panic!("attach NVMe disk {}: {e}", nvme.path.display()));
        println!(
            "NVMe raw disk attached: {} ({} bytes, write_back={})",
            nvme.path.display(),
            platform.nvme_disk_len(),
            nvme.write_back
        );
        println!(
            "NVMe data path: {}",
            if platform.nvme_direct_dma_enabled() {
                "direct-dma"
            } else {
                "buffered (BRIDGEVM_NVME_BUFFERED_IO=1)"
            }
        );
    }
    if let Some(target) = media.nvme_target.as_ref() {
        platform
            .attach_nvme_second_namespace_raw_file(&target.path, target.write_back)
            .unwrap_or_else(|e| {
                panic!("attach NVMe target (NSID 2) {}: {e}", target.path.display())
            });
        println!(
            "NVMe target namespace (NSID 2) attached: {} (write_back={})",
            target.path.display(),
            target.write_back
        );
    }
    if media.nvme_disk.is_some() || media.nvme_target.is_some() {
        // FLUSH syncs on a worker thread instead of under the platform lock.
        platform.set_nvme_async_flush(true);
        println!(
            "NVMe flush: worker thread, host sync {}",
            bridgevm_hvf::nvme::host_sync_label()
        );
        // On per-vCPU workers that a vCPU waits at most 1 ms for: under host disk
        // pressure this avoids the VM-freeze tail without delaying the audio
        // service the way vCPU-run transfers do.
        platform.set_nvme_unlocked_io(config.nvme_unlocked_io);
        println!(
            "NVMe I/O: {}",
            if config.nvme_unlocked_io {
                "unlocked (reads, writes and TRIM run on per-vCPU workers without the platform lock; a vCPU waits at most 1 ms; BRIDGEVM_NVME_UNLOCKED_IO=0 opts out)"
            } else {
                "under the platform lock (BRIDGEVM_NVME_UNLOCKED_IO=0)"
            }
        );
    }
    if media.nvme_target.is_none() {
        if let Some(path) = &config.guest_tools {
            attach_guest_tools(platform, path);
        }
    }
    for path in &media.data_disks {
        match platform.attach_nvme_data_disk(path) {
            Ok(nsid) => println!("BVDATADISK attached: {} (NSID {nsid})", path.display()),
            Err(error) => println!("BVDATADISK off: {}: {error}", path.display()),
        }
    }
    if let Some(path) = media.installer_iso_path.as_ref() {
        platform
            .attach_pci_boot_media(path)
            .unwrap_or_else(|e| panic!("attach PCI installer ISO {}: {e}", path.display()));
        if config.disk_boots_first {
            platform.boot_disk_before_media();
        }
        println!(
            "Installer ISO attached on PCI boot media 00:03.0: {}",
            path.display()
        );
    }
    device_shape::print_device_shape(devices, platform.nvme_disk_len());
}

fn attach_guest_tools(platform: &mut VirtPlatform, path: &std::path::Path) -> bool {
    match platform.attach_nvme_second_namespace_raw_file(path, false) {
        Ok(()) => {
            println!("BVGUESTTOOLS attached");
            true
        }
        Err(error) => {
            eprintln!("BVGUESTTOOLS failed: {error}");
            false
        }
    }
}

/// The vars with the firmware's preferred resolution for `chosen`
/// (`BRIDGEVM_GUEST_RESOLUTION`), `None` when they stay as they are, and the
/// mode the agent switches the Windows desktop to once its service starts.
///
/// Windows keeps the desktop mode it saved, whatever the firmware's mode, so
/// the boot that changes the mode switches it (Windows saves the switch). On
/// the ramfb desktop a chosen mode is switched to in every boot: vars that
/// already ask for it do not show that Windows has it (it was set in the
/// firmware setup, or the boot that set it stopped before the switch ran). A
/// virtio-gpu display's desktop follows the window instead. The default is
/// switched to only in the boot that adds it, so a mode set in Windows stays.
fn guest_resolution(
    chosen: Option<&str>,
    vars: &mut [u8],
    ramfb_desktop: bool,
) -> Option<(u32, u32)> {
    use bridgevm_hvf::uefi_resolution as res;
    let report = |mode: (u32, u32), how| {
        println!("UEFI vars: preferred resolution {}x{} {how} (PlatformConfig)", mode.0, mode.1);
    };
    match chosen.map(|text| (text, res::parse_resolution(text))) {
        Some((_, Some(mode))) => {
            let set = res::set_resolution(vars, mode);
            if set {
                report(mode, "set");
            }
            (set || ramfb_desktop).then_some(mode)
        }
        Some((text, None)) => {
            println!("UEFI vars: guest resolution {text:?} is not a firmware mode; kept");
            None
        }
        None => {
            let added = res::set_default_resolution(vars);
            if added {
                report(res::DEFAULT_RESOLUTION, "added");
            }
            added.then_some(res::DEFAULT_RESOLUTION)
        }
    }
}

#[cfg(test)]
#[path = "boot_media_setup_tests.rs"]
mod tests;
