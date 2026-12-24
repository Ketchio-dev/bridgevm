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

/// `present`'s text, or the line that says the device is off.
fn or_disabled(present: bool, name: &str, text: impl FnOnce() -> String) -> String {
    if present {
        text()
    } else {
        format!("{name}: disabled")
    }
}

/// How a PCI function identifies itself to the guest.
fn pci_id((bus, dev, func): (u8, u8, u8), kind: &str, ids: (u16, u16), class: u32) -> String {
    let (vendor, device) = ids;
    format!("{bus:02x}:{dev:02x}.{func} {kind}vendor={vendor:#06x} device={device:#06x} class={class:#08x}")
}

/// The app reads the `virtio-gpu-pci:` row (HvfDeviceShape.swift) and the vTPM
/// evidence verifier the `tpm2-tis:` one: keep their text.
fn device_shape_lines(
    devices: VirtPlatformDeviceConfig,
    pci_installer_iso_attached: bool,
    legacy_mmio_installer_iso_attached: bool,
    nvme_namespace_bytes: u64,
) -> Vec<String> {
    vec![
        pci_id(
            (0, 0, 0),
            "pci-host-ecam-generic ",
            (pcie::HOST_BRIDGE_VENDOR_ID, pcie::HOST_BRIDGE_DEVICE_ID),
            pcie::HOST_BRIDGE_CLASS_CODE,
        ),
        pci_id(
            pcie::NVME_BDF,
            "nvme ",
            (pcie::NVME_VENDOR_ID, pcie::NVME_DEVICE_ID),
            pcie::NVME_CLASS_CODE,
        ),
        format!("boot-media nvme namespace bytes={nvme_namespace_bytes}"),
        or_disabled(devices.xhci_present, "qemu-xhci", || {
            let ids = (pcie::XHCI_VENDOR_ID, pcie::XHCI_DEVICE_ID);
            let id = pci_id(pcie::XHCI_BDF, "", ids, pcie::XHCI_CLASS_CODE);
            format!("qemu-xhci: {id} bar0_mmio64_size={:#x}", pcie::XHCI_BAR0_SIZE)
        }),
        or_disabled(devices.hda_present, "intel-hda", || {
            let ids = (pcie::HDA_VENDOR_ID, pcie::HDA_DEVICE_ID);
            let id = pci_id(pcie::HDA_BDF, "", ids, pcie::HDA_CLASS_CODE);
            format!("intel-hda: {id} bar0_mmio32_size={:#x}", pcie::HDA_BAR0_SIZE)
        }),
        or_disabled(devices.virtio_boot_media_present, "boot-media installer ISO", || {
            let ids = (pcie::VIRTIO_BLK_VENDOR_ID, pcie::VIRTIO_BLK_DEVICE_ID);
            let id = pci_id(pcie::VIRTIO_BLK_BDF, "virtio-blk-pci ", ids, pcie::VIRTIO_BLK_CLASS_CODE);
            format!("boot-media installer ISO: {id} attached={pci_installer_iso_attached}")
        }),
        or_disabled(devices.legacy_virtio_mmio_present, "boot-media installer ISO fallback", || {
            let base = machine::virtio_mmio_slot(INSTALLER_ISO_SLOT).base;
            format!(
                "boot-media installer ISO fallback: virtio-mmio slot {INSTALLER_ISO_SLOT} base={base:#x} attached={legacy_mmio_installer_iso_attached}"
            )
        }),
        or_disabled(devices.virtio_net_present, "virtio-net-pci", || {
            let ids = (pcie::VIRTIO_NET_VENDOR_ID, pcie::VIRTIO_NET_DEVICE_ID);
            let id = pci_id(pcie::VIRTIO_NET_BDF, "", ids, pcie::VIRTIO_NET_CLASS_CODE);
            format!("virtio-net-pci: {id}")
        }),
        or_disabled(devices.virtio_gpu_present, "virtio-gpu-pci", || {
            let ids = (pcie::VIRTIO_GPU_VENDOR_ID, devices.virtio_gpu_pci_device_id);
            let id = pci_id(pcie::VIRTIO_GPU_BDF, "", ids, pcie::VIRTIO_GPU_CLASS_CODE);
            format!(
                "virtio-gpu-pci: {id} bar1_msix_size={:#x} bar4_modern_mmio_size={:#x}",
                pcie::VIRTIO_GPU_BAR1_SIZE,
                pcie::VIRTIO_GPU_BAR4_SIZE
            )
        }),
        or_disabled(devices.tpm_tis_present, "tpm2-tis", || {
            format!(
                "tpm2-tis: base={:#x} size={:#x} ACPI=TPM0/MSFT0101+TPM2-log backend=swtpm ppi=shared-memory+dsm-1.3",
                machine::TPM_TIS.base,
                machine::TPM_TIS.size
            )
        }),
        match devices.host_power {
            Some(power) => format!("acpi battery: {}", crate::host_power::describe(&power)),
            None => "acpi battery: disabled (no Mac battery)".to_string(),
        },
    ]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_rows_that_have_readers_keep_their_text() {
        let lines = |devices| device_shape_lines(devices, true, false, 1 << 24);
        let off = lines(VirtPlatformDeviceConfig::default());
        for row in ["virtio-gpu-pci: disabled", "tpm2-tis: disabled"] {
            assert!(off.iter().any(|line| line == row), "{off:?}");
        }
        let on = lines(VirtPlatformDeviceConfig {
            virtio_gpu_present: true,
            virtio_gpu_pci_device_id: 0x10f7,
            tpm_tis_present: true,
            ..VirtPlatformDeviceConfig::default()
        });
        for row in [
            "virtio-gpu-pci: 00:05.0 vendor=0x1af4 device=0x10f7 class=0x038000 bar1_msix_size=0x1000 bar4_modern_mmio_size=0x4000",
            "tpm2-tis: base=0xc000000 size=0x5000 ACPI=TPM0/MSFT0101+TPM2-log backend=swtpm ppi=shared-memory+dsm-1.3",
        ] {
            assert!(on.iter().any(|line| line == row), "{on:?}");
        }
    }
}
