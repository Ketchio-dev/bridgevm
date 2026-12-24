use super::*;
use bridgevm_hvf::snapshot_pair::managed::runtime::acquire;
use std::fs;
use std::sync::atomic::{AtomicU64, Ordering};

struct Scratch(PathBuf);

impl Scratch {
    fn new() -> Self {
        static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);
        let sequence = NEXT_TEMP.fetch_add(1, Ordering::Relaxed);
        let unique = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let path = std::env::temp_dir().join(format!(
            "bridgevm-stop-media-{}-{unique}-{sequence}",
            std::process::id()
        ));
        fs::create_dir(&path).unwrap();
        Self(path)
    }

    fn media(&self, name: &str) -> WritableMedia {
        let path = self.0.join(name);
        fs::write(&path, [0; 512]).unwrap();
        WritableMedia::new(path).with_write_back(true)
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// The media a run was started with, owned, and the platform it left.
fn stopped_vm(media: &mut VirtBootMediaConfig) -> (RuntimeLease, VirtPlatform) {
    let owner = acquire(media).unwrap();
    let mut platform = VirtPlatform::new(VirtFdtConfig::default());
    platform.load_flash_vars(b"vars changed by the guest");
    if let Some(disk) = &media.nvme_disk {
        platform.attach_nvme_raw_file(&disk.path, true).unwrap();
    }
    (owner, platform)
}

#[test]
fn stop_records_are_the_completed_writes_in_order() {
    let scratch = Scratch::new();
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.flash_vars = scratch.media("vars");
    media.nvme_disk = Some(scratch.media("primary"));
    media.nvme_target = Some(scratch.media("target"));
    let (mut owner, mut platform) = stopped_vm(&mut media);
    let target = &media.nvme_target.as_ref().unwrap().path;
    platform.attach_nvme_second_namespace_raw_file(target, true).unwrap();

    let records = persist_stop_media(&mut platform, &media, &mut owner);

    let vars = platform.flash_vars_image();
    assert_eq!(fs::read(&media.flash_vars.path).unwrap(), vars);
    let primary = &media.nvme_disk.as_ref().unwrap().path;
    let expected = [
        ("UEFI vars", &media.flash_vars.path, vars.len()),
        ("NVMe disk", primary, 512),
        ("NVMe target namespace (NSID 2)", target, 512),
    ];
    let expected = expected.map(|(subject, path, bytes)| {
        format!("host media: {subject} written back: {} ({bytes} bytes)", path.display())
    });
    assert_eq!(records, expected);
}

/// The vars folder takes no new file and the target was never attached; the
/// healthy disk between them is still flushed, and the app hears of it once.
#[test]
fn a_failed_save_still_flushes_the_other_disks_and_is_reported_once() {
    use std::os::unix::fs::PermissionsExt;
    const CHILD: &str = "BRIDGEVM_TEST_FINAL_SAVE_RECORD";
    if std::env::var_os(CHILD).is_some() {
        let scratch = Scratch::new();
        let folder = scratch.0.join("vars-folder");
        fs::create_dir(&folder).unwrap();
        let mut media = VirtBootMediaConfig::qemu_defaults();
        media.flash_vars = scratch.media("vars-folder/vars");
        media.nvme_disk = Some(scratch.media("primary"));
        media.nvme_target = Some(scratch.media("target"));
        let (mut owner, mut platform) = stopped_vm(&mut media);
        fs::set_permissions(&folder, fs::Permissions::from_mode(0o555)).unwrap();
        let stop = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            persist_stop_media(&mut platform, &media, &mut owner)
        }));
        fs::set_permissions(&folder, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(stop.is_err());
        return;
    }
    let output = std::process::Command::new(std::env::current_exe().unwrap())
        .args(["--exact", "stop_media::tests::a_failed_save_still_flushes_the_other_disks_and_is_reported_once", "--nocapture"])
        .env(CHILD, "1").output().unwrap();
    assert!(output.status.success(), "{output:?}");
    let out = String::from_utf8(output.stdout).unwrap();
    assert_eq!(out.matches("written back: ").count(), 1, "{out}");
    assert!(out.contains("NVMe disk written back: "), "{out}");
    assert_eq!(out.matches("BVSTORAGE final-save-failed").count(), 1, "{out}");
    let error = String::from_utf8(output.stderr).unwrap();
    assert!(error.contains("save UEFI vars ") && error.contains("save NVMe target"), "{error}");
}

#[test]
fn sigterm_ends_the_run_through_stop_persistence() {
    install_host_term_handler();
    // Without the handler TERM's default action ends this test process.
    // SAFETY: Category 8 - raise only delivers the signal to this thread.
    assert_eq!(unsafe { libc::raise(libc::SIGTERM) }, 0);
    assert!(HOST_TERM_REQUESTED.load(Ordering::SeqCst));

    // The run loop's next canceled exit is terminal and names the signal...
    let unset = AtomicBool::new(false);
    assert_eq!(
        cancel_stop_reason(&unset, None, &HOST_TERM_REQUESTED),
        Some("host stop requested (SIGTERM)")
    );

    // ...and a terminal stop persists the vars and writes the disk back.
    let scratch = Scratch::new();
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.flash_vars = scratch.media("vars");
    media.nvme_disk = Some(scratch.media("primary"));
    let (mut owner, mut platform) = stopped_vm(&mut media);

    let records = persist_stop_media(&mut platform, &media, &mut owner);

    assert!(records[0].starts_with("host media: UEFI vars written back: "));
    assert!(records[1].starts_with("host media: NVMe disk written back: "));
    let vars = fs::read(&media.flash_vars.path).unwrap();
    assert!(vars.starts_with(b"vars changed by the guest"));
}

#[test]
fn a_record_keeps_its_host_path_on_one_ascii_line() {
    let odd = "/tmp/a\nstop: PSCI 0x84000008 (system off)/\u{d55c}.raw";
    assert_eq!(
        record("NVMe disk", Path::new(odd), 4096),
        "host media: NVMe disk written back: \
             /tmp/a\\x0astop: PSCI 0x84000008 (system off)/\\xed\\x95\\x9c.raw (4096 bytes)"
    );
}
