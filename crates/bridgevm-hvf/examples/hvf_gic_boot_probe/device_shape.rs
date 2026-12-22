use bridgevm_hvf::{
    machine, pcie, platform_virt::VirtPlatformDeviceConfig, virtio_blk::INSTALLER_ISO_SLOT,
};

pub(super) fn print_device_shape(
    devices: VirtPlatformDeviceConfig,
    pci_installer_iso_attached: bool,
    legacy_mmio_installer_iso_attached: bool,
    nvme_namespace_bytes: u64,
) {
    println!("BridgeVM device shape:");
    for line in device_shape_lines(
        devices,
        pci_installer_iso_attached,
        legacy_mmio_installer_iso_attached,
        nvme_namespace_bytes,
    ) {
        println!("  {line}");
    }
}

fn device_shape_lines(
    devices: VirtPlatformDeviceConfig,
    pci_installer_iso_attached: bool,
    legacy_mmio_installer_iso_attached: bool,
    nvme_namespace_bytes: u64,
) -> Vec<String> {
    let (nvme_bus, nvme_dev, nvme_func) = pcie::NVME_BDF;
    let iso_base = machine::virtio_mmio_slot(INSTALLER_ISO_SLOT).base;
    let iso_slot = match u32::try_from(INSTALLER_ISO_SLOT) {
        Ok(slot) => slot,
        Err(_) => panic!("installer ISO slot does not fit a virtio-mmio SPI index"),
    };
    let iso_spi = machine::virtio_mmio_spi(iso_slot);
    let iso_intid = machine::spi_to_intid(iso_spi);

    let xhci = if devices.xhci_present {
        format!(
            "qemu-xhci: {bus:02x}:{dev:02x}.{func} vendor={vendor:#06x} device={device:#06x} class={class:#08x} bar0_mmio64_size={bar0:#x}",
            bus = pcie::XHCI_BDF.0,
            dev = pcie::XHCI_BDF.1,
            func = pcie::XHCI_BDF.2,
            vendor = pcie::XHCI_VENDOR_ID,
            device = pcie::XHCI_DEVICE_ID,
            class = pcie::XHCI_CLASS_CODE,
            bar0 = pcie::XHCI_BAR0_SIZE,
        )
    } else {
        "qemu-xhci: disabled".to_string()
    };
    let hda = if devices.hda_present {
        format!(
            "intel-hda: {bus:02x}:{dev:02x}.{func} vendor={vendor:#06x} device={device:#06x} class={class:#08x} bar0_mmio32_size={bar0:#x} interrupt=INTA",
            bus = pcie::HDA_BDF.0,
            dev = pcie::HDA_BDF.1,
            func = pcie::HDA_BDF.2,
            vendor = pcie::HDA_VENDOR_ID,
            device = pcie::HDA_DEVICE_ID,
            class = pcie::HDA_CLASS_CODE,
            bar0 = pcie::HDA_BAR0_SIZE,
        )
    } else {
        "intel-hda: disabled".to_string()
    };
    let legacy_virtio = if devices.legacy_virtio_mmio_present {
        format!(
            "boot-media installer ISO fallback: virtio-mmio slot {INSTALLER_ISO_SLOT} base={iso_base:#x} spi={iso_spi} intid={iso_intid} attached={legacy_mmio_installer_iso_attached}"
        )
    } else {
        "boot-media installer ISO fallback: legacy virtio-mmio disabled".to_string()
    };
    let pci_virtio = if devices.virtio_boot_media_present {
        format!(
            "boot-media installer ISO: {bus:02x}:{dev:02x}.{func} virtio-blk-pci vendor={vendor:#06x} device={device:#06x} class={class:#08x} bar0_io_size={bar0:#x} bar1_msix_size={bar1:#x} bar4_modern_mmio_size={bar4:#x} attached={pci_installer_iso_attached}",
            bus = pcie::VIRTIO_BLK_BDF.0,
            dev = pcie::VIRTIO_BLK_BDF.1,
            func = pcie::VIRTIO_BLK_BDF.2,
            vendor = pcie::VIRTIO_BLK_VENDOR_ID,
            device = pcie::VIRTIO_BLK_DEVICE_ID,
            class = pcie::VIRTIO_BLK_CLASS_CODE,
            bar0 = pcie::VIRTIO_BLK_BAR0_SIZE,
            bar1 = pcie::VIRTIO_BLK_BAR1_SIZE,
            bar4 = pcie::VIRTIO_BLK_BAR4_SIZE,
        )
    } else {
        "boot-media installer ISO: virtio-blk-pci disabled".to_string()
    };
    let virtio_net = if devices.virtio_net_present {
        format!(
            "virtio-net-pci: {bus:02x}:{dev:02x}.{func} vendor={vendor:#06x} device={device:#06x} class={class:#08x} bar1_msix_size={bar1:#x} bar4_modern_mmio_size={bar4:#x}",
            bus = pcie::VIRTIO_NET_BDF.0,
            dev = pcie::VIRTIO_NET_BDF.1,
            func = pcie::VIRTIO_NET_BDF.2,
            vendor = pcie::VIRTIO_NET_VENDOR_ID,
            device = pcie::VIRTIO_NET_DEVICE_ID,
            class = pcie::VIRTIO_NET_CLASS_CODE,
            bar1 = pcie::VIRTIO_NET_BAR1_SIZE,
            bar4 = pcie::VIRTIO_NET_BAR4_SIZE,
        )
    } else {
        "virtio-net-pci: disabled".to_string()
    };
    let virtio_gpu = if devices.virtio_gpu_present {
        format!(
            "virtio-gpu-pci: {bus:02x}:{dev:02x}.{func} vendor={vendor:#06x} device={device:#06x} class={class:#08x} bar1_msix_size={bar1:#x} bar4_modern_mmio_size={bar4:#x}",
            bus = pcie::VIRTIO_GPU_BDF.0,
            dev = pcie::VIRTIO_GPU_BDF.1,
            func = pcie::VIRTIO_GPU_BDF.2,
            vendor = pcie::VIRTIO_GPU_VENDOR_ID,
            device = devices.virtio_gpu_pci_device_id,
            class = pcie::VIRTIO_GPU_CLASS_CODE,
            bar1 = pcie::VIRTIO_GPU_BAR1_SIZE,
            bar4 = pcie::VIRTIO_GPU_BAR4_SIZE,
        )
    } else {
        "virtio-gpu-pci: disabled".to_string()
    };
    let legacy_slot = if devices.legacy_virtio_mmio_present {
        "legacy virtio-mmio slot 31 kept as installer ISO fallback"
    } else {
        "legacy virtio-mmio slot 31 omitted by disable switch"
    };
    let tpm = if devices.tpm_tis_present {
        format!(
            "tpm2-tis: base={:#x} size={:#x} ACPI=TPM0/MSFT0101+TPM2-log backend=swtpm ppi=shared-memory+dsm-1.3",
            machine::TPM_TIS.base,
            machine::TPM_TIS.size
        )
    } else {
        "tpm2-tis: disabled".to_string()
    };
    let host_power = match devices.host_power {
        Some(power) => format!(
            "acpi battery: ADP0/ACPI0003 + BAT0/PNP0C0A page={:#x} ged_intid={} reading={}",
            machine::HOST_POWER.base,
            machine::spi_to_intid(machine::SPI_ACPI_GED),
            crate::host_power::describe(&power)
        ),
        None => "acpi battery: disabled (no Mac battery)".to_string(),
    };

    vec![
        format!(
            "00:00.0 pci-host-ecam-generic vendor={:#06x} device={:#06x} class={:#08x}",
            pcie::HOST_BRIDGE_VENDOR_ID,
            pcie::HOST_BRIDGE_DEVICE_ID,
            pcie::HOST_BRIDGE_CLASS_CODE
        ),
        format!(
            "{nvme_bus:02x}:{nvme_dev:02x}.{nvme_func} nvme vendor={:#06x} device={:#06x} class={:#08x}",
            pcie::NVME_VENDOR_ID,
            pcie::NVME_DEVICE_ID,
            pcie::NVME_CLASS_CODE
        ),
        format!("boot-media nvme namespace bytes={nvme_namespace_bytes}"),
        xhci,
        hda,
        legacy_virtio,
        pci_virtio,
        virtio_net,
        virtio_gpu,
        tpm,
        host_power,
        legacy_slot.to_string(),
    ]
}

#[cfg(test)]
mod tests {
    use bridgevm_hvf::platform_virt::VirtPlatformDeviceConfig;

    #[test]
    fn summary_names_pci_boot_media_and_legacy_mmio_fallback() {
        let lines = super::device_shape_lines(
            VirtPlatformDeviceConfig::default(),
            true,
            false,
            16 * 1024 * 1024,
        );

        assert!(lines
            .iter()
            .any(|line| line.contains("00:00.0 pci-host-ecam-generic")));
        assert!(lines.iter().any(|line| line.contains("00:01.0 nvme")));
        assert!(lines.iter().any(|line| line
            .contains("qemu-xhci: 00:02.0 vendor=0x1b36 device=0x000d class=0x0c0330")
            && line.contains("bar0_mmio64_size=0x4000")));
        assert!(lines
            .iter()
            .any(|line| line.contains("virtio-mmio slot 31")));
        assert!(lines
            .iter()
            .any(|line| line.contains("virtio-mmio slot 31") && line.contains("attached=false")));
        assert!(lines.iter().any(|line| line.contains("legacy virtio-mmio")));
        assert!(lines.iter().any(|line| line
            .contains("00:03.0 virtio-blk-pci vendor=0x1af4 device=0x1001 class=0x010000")
            && line.contains("bar0_io_size=0x80")
            && line.contains("bar4_modern_mmio_size=0x4000")
            && line.contains("attached=true")));
        let fallback_lines = super::device_shape_lines(
            VirtPlatformDeviceConfig::default(),
            false,
            true,
            16 * 1024 * 1024,
        );
        assert!(fallback_lines
            .iter()
            .any(|line| line.contains("virtio-mmio slot 31") && line.contains("attached=true")));
        assert!(
            fallback_lines
                .iter()
                .any(|line| line.contains("00:03.0 virtio-blk-pci")
                    && line.contains("attached=false"))
        );
        assert!(lines.iter().any(|line| line == "virtio-net-pci: disabled"));
        assert!(lines.iter().any(|line| line == "virtio-gpu-pci: disabled"));
        assert!(lines.iter().any(|line| line == "tpm2-tis: disabled"));
        assert!(lines
            .iter()
            .any(|line| line == "acpi battery: disabled (no Mac battery)"));
        let battery_lines = super::device_shape_lines(
            VirtPlatformDeviceConfig {
                host_power: crate::host_power::parse_fake("80,0,0"),
                ..VirtPlatformDeviceConfig::default()
            },
            false,
            false,
            16 * 1024 * 1024,
        );
        assert!(battery_lines.iter().any(|line| line
            == "acpi battery: ADP0/ACPI0003 + BAT0/PNP0C0A page=0x90c0000 ged_intid=41 reading=80% not charging on battery to_empty=? to_full=?"));
        let net_lines = super::device_shape_lines(
            VirtPlatformDeviceConfig {
                virtio_net_present: true,
                ..VirtPlatformDeviceConfig::default()
            },
            false,
            false,
            16 * 1024 * 1024,
        );
        assert!(net_lines.iter().any(|line| line
            .contains("virtio-net-pci: 00:04.0 vendor=0x1af4 device=0x1041 class=0x020000")
            && line.contains("bar1_msix_size=0x1000")
            && line.contains("bar4_modern_mmio_size=0x4000")));
        let gpu_lines = super::device_shape_lines(
            VirtPlatformDeviceConfig {
                virtio_gpu_present: true,
                ..VirtPlatformDeviceConfig::default()
            },
            false,
            false,
            16 * 1024 * 1024,
        );
        assert!(gpu_lines.iter().any(|line| line
            .contains("virtio-gpu-pci: 00:05.0 vendor=0x1af4 device=0x1050 class=0x038000")
            && line.contains("bar1_msix_size=0x1000")
            && line.contains("bar4_modern_mmio_size=0x4000")));
        let gpu_override_lines = super::device_shape_lines(
            VirtPlatformDeviceConfig {
                virtio_gpu_present: true,
                virtio_gpu_pci_device_id: 0x10f7,
                ..VirtPlatformDeviceConfig::default()
            },
            false,
            false,
            16 * 1024 * 1024,
        );
        assert!(gpu_override_lines.iter().any(|line| line
            .contains("virtio-gpu-pci: 00:05.0 vendor=0x1af4 device=0x10f7 class=0x038000")));
    }

    #[test]
    fn summary_marks_disabled_devices_absent() {
        let lines = super::device_shape_lines(
            VirtPlatformDeviceConfig {
                xhci_present: false,
                hda_present: false,
                virtio_boot_media_present: false,
                virtio_net_present: false,
                virtio_gpu_present: false,
                second_display_present: false,
                virtio_console_present: false,
                virtio_gpu_pci_device_id: bridgevm_hvf::pcie::VIRTIO_GPU_DEVICE_ID,
                virtio_net_backend: bridgevm_hvf::platform_virt::VirtioNetBackendKind::Nat,
                legacy_virtio_mmio_present: false,
                ramfb_present: false,
                tpm_tis_present: false,
                host_power: None,
            },
            true,
            true,
            16 * 1024 * 1024,
        );

        assert!(lines.iter().any(|line| line == "qemu-xhci: disabled"));
        assert!(lines
            .iter()
            .any(|line| line == "boot-media installer ISO fallback: legacy virtio-mmio disabled"));
        assert!(lines
            .iter()
            .any(|line| line == "boot-media installer ISO: virtio-blk-pci disabled"));
        assert!(lines.iter().any(|line| line == "virtio-net-pci: disabled"));
        assert!(lines.iter().any(|line| line == "virtio-gpu-pci: disabled"));
    }
}
