use super::*;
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
    let save = || std::fs::write(live.join("suspend.state"), b"state");

    copy_disks(&media, &live, save).unwrap();
    // The state names its disk by this stamp.
    assert_eq!(
        DiskStamp::of(&root.join("disk")).unwrap(),
        DiskStamp::of(&live.join("disk.raw")).unwrap()
    );
    assert_eq!(std::fs::read(live.join("vars.fd")).unwrap(), b"boot order");
    std::fs::remove_dir_all(&live).unwrap();

    std::fs::remove_file(root.join("vars")).unwrap();
    assert!(copy_disks(&media, &live, save).is_err());
    assert_eq!(std::fs::read_dir(&live).unwrap().count(), 0);

    media.data_disks = vec![root.join("data")];
    let never = || panic!("a VM with data disks is refused before it is saved");
    assert!(copy_disks(&media, &live, never).is_err());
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

/// swtpm answers the CMD_INIT that loads the saved TPM state and, when it
/// `fails`, is gone before the one that drops it: the guest has not run, so
/// the suspended session has to be there for the next start.
#[test]
fn a_tpm_that_fails_before_the_guest_runs_keeps_the_suspended_vm() {
    use std::io::{Read, Write};
    use std::os::unix::net::UnixListener;
    for fails in [true, false] {
        let root = std::env::temp_dir().join(format!("bv-resume-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&root);
        std::fs::create_dir_all(&root).unwrap();
        let state = root.join("suspend.state");
        std::fs::write(&state, b"state").unwrap();
        let data = UnixListener::bind(root.join("data")).unwrap();
        let control = UnixListener::bind(root.join("control")).unwrap();
        let swtpm = std::thread::spawn(move || {
            let (mut stream, _) = control.accept().unwrap();
            for _ in 0..if fails { 1 } else { 2 } {
                stream.read_exact(&mut [0; 8]).unwrap();
                stream.write_all(&[0; 4]).unwrap();
            }
        });
        let tpm = SwtpmUnixBackend::connect_for_resume(root.join("data"), Some(root.join("control")));
        let mut config = ProbeConfig::from_env().platform_cfg;
        config.devices.tpm_tis_present = true;
        let mut platform =
            VirtPlatform::new_with_config_and_tpm_backend(config, Some(Box::new(tpm.unwrap())));
        let ready = commit(&state, &mut platform);
        swtpm.join().unwrap();
        drop(data);
        assert_eq!((ready.is_err(), state.exists()), (fails, fails));
        assert_eq!(std::fs::read_dir(&root).unwrap().count(), if fails { 3 } else { 2 });
        std::fs::remove_dir_all(&root).unwrap();
    }
}
