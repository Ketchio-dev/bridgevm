use super::*;
use crate::probe_config::ProbeConfig;

pub(crate) unsafe fn prepare_platform(
    config: &ProbeConfig,
    tpm_backend: Option<Box<dyn Tpm2Backend>>,
) -> (VirtPlatform, Vec<u8>) {
    let (media, devices) = (&config.media, config.platform_cfg.devices);
    map_file(
        &media.firmware_code_path,
        machine::FLASH_CODE.base,
        machine::FLASH_CODE.size as usize,
        HV_MEMORY_READ | HV_MEMORY_EXEC,
    );
    let mut platform = VirtPlatform::new_with_config_and_tpm_backend(config.platform_cfg, tpm_backend);
    if config.qemu_guest_agent {
        platform.use_qemu_guest_agent_port();
        platform.add_wake_button(config.smp_cpus);
    }
    // Straight into the flash bank: a separate 64 MiB buffer stays resident after it is freed.
    read_file_into(&media.flash_vars.path, platform.flash_vars_mut())
        .unwrap_or_else(|e| panic!("read UEFI vars {}: {e}", media.flash_vars.path.display()));
    if config.hda_coreaudio {
        if !devices.hda_present {
            eprintln!("BRIDGEVM_HDA_COREAUDIO ignored because BRIDGEVM_HDA is not enabled");
        } else {
            // A Mac output that cannot start turns sound off; the VM still runs.
            #[cfg(target_os = "macos")]
            match hda_coreaudio::start_output(hda_coreaudio::CoreAudioPcmSink::new, |sink| {
                platform.set_hda_pcm_sink(Some(Box::new(sink)))
            }) {
                Ok(()) => println!("{}", hda_coreaudio::ENABLED),
                Err(line) => eprintln!("{line}"),
            }
            #[cfg(not(target_os = "macos"))]
            panic!("BRIDGEVM_HDA_COREAUDIO is only supported on macOS");
        }
    }
    hda_capture_setup::install_hda_capture(&mut platform, devices.hda_present);
    if devices.ramfb_present {
        println!("ramfb fw_cfg: enabled");
    } else {
        println!("ramfb fw_cfg: disabled");
    }
    if !devices.xhci_present {
        println!("qemu-xhci: disabled by BRIDGEVM_DISABLE_XHCI");
    }
    if !devices.virtio_boot_media_present {
        println!("virtio installer ISO PCI slot: absent (no installer ISO)");
    }
    let interval = Duration::from_millis(XHCI_REPORT_INTERVAL_DEFAULT_MS);
    platform.set_xhci_report_interval(interval);
    // Only named keys need the wider gap; pointer reports follow host events.
    platform.set_xhci_text_report_interval(XHCI_TEXT_REPORT_INTERVAL);
    platform.set_xhci_pointer_report_interval(XHCI_POINTER_REPORT_INTERVAL);

    let boot_dtb = platform.dtb().to_vec();
    (platform, boot_dtb)
}
