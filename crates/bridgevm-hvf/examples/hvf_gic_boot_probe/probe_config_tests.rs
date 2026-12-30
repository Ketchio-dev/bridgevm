use super::*;

fn config(set: &[(&str, &str)]) -> ProbeConfig {
    ProbeConfig::parse(&|name| {
        let name = name.strip_prefix("BRIDGEVM_")?;
        let (_, value) = set.iter().find(|(key, _)| *key == name)?;
        Some(value.into())
    })
}

fn devices(set: &[(&str, &str)]) -> VirtPlatformDeviceConfig {
    config(set).platform_cfg.devices
}

#[test]
fn an_empty_environment_is_the_plain_vm() {
    let plain = config(&[]);
    assert!(plain.nvme_unlocked_io && plain.stop_on_linux);
    assert_eq!(plain.watchdog_ms, Some(WATCHDOG_MS));
    assert_eq!(plain.max_exits, u64::MAX);
    let max_reboots = DEFAULT_MAX_REBOOTS;
    assert_eq!(plain.reboot_plan, RebootPlan::InProcess { max_reboots });
    let expected = VirtPlatformDeviceConfig {
        virtio_boot_media_present: false,
        host_power: plain.platform_cfg.devices.host_power,
        ..Default::default()
    };
    assert_eq!(plain.platform_cfg.devices, expected);
}

#[test]
fn el2_requires_a_fresh_linux_boot() {
    let mut options = vec![("NESTED_VIRTUALIZATION", "1"), ("VIRTIO_CONSOLE", "1")];
    assert!(!config(&options).platform_cfg.fdt.nested_virtualization);
    options.push(("QEMU_GUEST_AGENT", "1"));
    assert!(config(&options).platform_cfg.fdt.nested_virtualization);
    options.push(("SUSPEND_STATE", env!("CARGO_MANIFEST_DIR")));
    assert!(!config(&options).platform_cfg.fdt.nested_virtualization);
}

#[test]
fn the_runtimes_variables_set_the_vm_up() {
    let vm = config(&[
        ("NVME_DISK", "/vm/disk.raw"),
        ("NVME_DISK_WRITABLE", "1"),
        ("AARCH64_UEFI_VARS", "/vm/vars.fd"),
        ("DATA_DISKS", "/a.raw\n/b.raw"),
        ("BOOT_PROBE_WATCHDOG_DISABLED", "1"),
        ("EXIT_ON_RESET", "1"),
        ("NVME_UNLOCKED_IO", "0"),
        ("SUSPEND_STATE", ""),
    ]);
    let disk = vm.media.nvme_disk.unwrap();
    assert!(disk.write_back && disk.path == Path::new("/vm/disk.raw"));
    assert!(!vm.media.flash_vars.write_back);
    assert_eq!(vm.media.data_disks.len(), 2);
    assert_eq!((vm.watchdog_ms, vm.reboot_plan), (None, RebootPlan::Recreate));
    assert!(!vm.nvme_unlocked_io && vm.suspend_state.is_none());
}

#[test]
fn devices_that_depend_on_another_setting() {
    // No installer slot without an ISO: Windows can't start an empty one.
    assert!(devices(&[("INSTALLER_ISO", "/i.iso")]).virtio_boot_media_present);
    let second = [("VIRTIO_GPU", "yes"), ("SECOND_DISPLAY", "on")];
    assert!(devices(&second).second_display_present);
    assert!(!devices(&[second[0], second[1], ("VIRTIO_GPU_3D", "1")]).second_display_present);
    let bind = ("VIRTIO_GPU_3D_BIND_ID", "1");
    assert_eq!(devices(&[bind]).virtio_gpu_pci_device_id, 0x10f7);
    let id = ("VIRTIO_GPU_PCI_DEVICE_ID", "0x1050");
    assert_eq!(devices(&[bind, id]).virtio_gpu_pci_device_id, 0x1050);
    assert!(devices(&[("DISABLE_XHCI", "0")]).xhci_present);
    assert!(!devices(&[("DISABLE_XHCI", "true")]).xhci_present);
}
