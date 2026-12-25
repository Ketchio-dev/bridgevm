use super::*;
use bridgevm_hvf::tpm_tis::TpmBackendError;
use bridgevm_hvf::media::WritableMedia;

#[test]
fn a_running_vms_copies_match_the_state_and_a_failure_leaves_nothing() {
    let root = std::env::temp_dir().join(format!("bridgevm-save-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.nvme_disk = Some(WritableMedia::new(root.join("disk")).with_write_back(true));
    media.flash_vars = WritableMedia::new(root.join("vars"));
    std::fs::write(root.join("disk"), b"windows").unwrap();
    std::fs::write(root.join("vars"), b"boot order").unwrap();
    let live = root.join("live");
    let tpm = root.join("tpm2-00.volatilestate");
    let save = || {
        std::fs::write(&tpm, b"pcrs")?;
        std::fs::write(live.join("suspend.state"), b"state")
    };

    copy_disks(&media, Some(&root), &live, save).unwrap();
    // Before Windows runs on: it must not find this moment's TPM state.
    assert_eq!(std::fs::read(live.join("tpm")).unwrap(), b"pcrs");
    assert!(!tpm.exists());
    // The state names its disk by this stamp.
    assert_eq!(
        DiskStamp::of(&root.join("disk")).unwrap(),
        DiskStamp::of(&live.join("disk.raw")).unwrap()
    );
    assert_eq!(std::fs::read(live.join("vars.fd")).unwrap(), b"boot order");
    std::fs::remove_dir_all(&live).unwrap();

    std::fs::remove_file(root.join("vars")).unwrap();
    assert!(copy_disks(&media, Some(&root), &live, save).is_err());
    assert_eq!(std::fs::read_dir(&live).unwrap().count(), 0);

    media.data_disks = vec![root.join("data")];
    let never = || panic!("a VM with data disks is refused before it is saved");
    assert!(copy_disks(&media, None, &live, never).is_err());
    std::fs::remove_dir_all(&root).unwrap();
}

/// A new field in the device config changes the text `load` compares, and then
/// refuses every VM suspended, or snapshotted while running, before it.
#[test]
fn a_vm_suspended_by_an_earlier_version_still_loads() {
    const SHAPE: &str = "cpus=1 ram=134217728 battery=false data_disks=0 \
        VirtPlatformDeviceConfig { xhci_present: true, hda_present: false, \
        virtio_boot_media_present: false, virtio_net_present: false, \
        virtio_gpu_present: false, second_display_present: false, \
        virtio_console_present: false, virtio_gpu_pci_device_id: 4176, \
        virtio_net_backend: Nat, legacy_virtio_mmio_present: true, \
        ramfb_present: false, tpm_tis_present: false, host_power: None }";
    let root = std::env::temp_dir().join(format!("bridgevm-shape-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&root);
    std::fs::create_dir_all(&root).unwrap();
    let mut config = ProbeConfig::from_env();
    config.smp_cpus = 1;
    config.ram_size = 128 << 20;
    config.media.nvme_disk = None;
    config.media.flash_vars = WritableMedia::new(root.join("vars"));
    std::fs::write(root.join("vars"), b"boot order").unwrap();
    config.platform_cfg.devices = bridgevm_hvf::platform_virt::VirtPlatformDeviceConfig {
        virtio_boot_media_present: false,
        ..Default::default()
    };
    let mut platform = VirtPlatform::new_with_config(config.platform_cfg);
    let mut ram = vec![0u8; config.ram_size];
    ram[4096] = 7;
    let state = root.join("suspend.state");
    let saved = SavedVm {
        shape: SHAPE.into(),
        disks: Vec::new(),
        disc: None,
        vars: checkpoint::file_digest(&root.join("vars")).unwrap(),
        guest_count: 1,
        vcpus: Vec::new(),
        gic: Vec::new(),
        devices: platform.snapshot_state(),
    };
    saved.save(&state, &ram).unwrap();
    // A Linux VM saved before it had its agent's port continues without it.
    let linux = |suspended: Option<&Path>| {
        let vm = ProbeConfig::parse(&|name| match name {
            "BRIDGEVM_VIRTIO_CONSOLE" | "BRIDGEVM_QEMU_GUEST_AGENT" => Some("1".into()),
            "BRIDGEVM_SUSPEND_STATE" => suspended.map(Into::into),
            _ => None,
        });
        (vm.platform_cfg.devices.virtio_console_present, vm.qemu_guest_agent)
    };
    assert_eq!(linux(Some(&state)), (false, false));
    assert_eq!(linux(None), (true, true));
    ram[4096] = 0;

    config.suspend_state = Some(state);
    let loaded = load(&config, &mut platform, &mut ram);
    std::fs::remove_dir_all(&root).unwrap();
    assert!(loaded.unwrap().is_some());
    assert_eq!(ram[4096], 7);
}

/// A TPM that says when its saved state is removed.
#[derive(Debug)]
struct SavedTpm(std::sync::Arc<std::sync::atomic::AtomicBool>);

impl Tpm2Backend for SavedTpm {
    fn execute(&mut self, _: u8, _: &[u8]) -> Result<Vec<u8>, TpmBackendError> {
        unreachable!("the guest has not run")
    }
    fn drop_saved_volatile(&mut self) -> Result<(), TpmBackendError> {
        self.0.store(true, std::sync::atomic::Ordering::Relaxed);
        Ok(())
    }
}

/// While the suspend file is there, so is the TPM's part of it.
#[test]
fn the_tpms_saved_state_goes_only_after_the_suspend_file() {
    let root = std::env::temp_dir().join(format!("bv-resume-{}", std::process::id()));
    let state = root.join("suspend.state");
    // In the way of the rename that discards the suspend file.
    let obstacle = root.join("suspend.saving");
    std::fs::create_dir_all(&obstacle).unwrap();
    std::fs::write(&state, b"state").unwrap();
    let mut config = ProbeConfig::from_env().platform_cfg;
    config.devices.tpm_tis_present = true;
    let dropped = std::sync::Arc::default();
    let tpm = Box::new(SavedTpm(std::sync::Arc::clone(&dropped)));
    let mut platform = VirtPlatform::new_with_config_and_tpm_backend(config, Some(tpm));
    let gone = || dropped.load(std::sync::atomic::Ordering::Relaxed);

    assert!(commit(&state, &mut platform).is_err());
    assert!(state.exists() && !gone());
    std::fs::remove_dir(&obstacle).unwrap();
    commit(&state, &mut platform).unwrap();
    assert!(!state.exists() && gone());
    std::fs::remove_dir_all(&root).unwrap();
}
