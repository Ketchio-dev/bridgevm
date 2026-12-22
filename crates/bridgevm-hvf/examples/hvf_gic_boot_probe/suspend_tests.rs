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
