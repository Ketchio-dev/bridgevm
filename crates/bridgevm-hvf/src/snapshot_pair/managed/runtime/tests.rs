use super::*;
use crate::media::WritableMedia;
use crate::snapshot_pair::managed::stable_root;
use crate::snapshot_pair::tests::Scratch;
use crate::snapshot_pair::{create_snapshot, restore_snapshot};
use std::os::unix::fs::DirBuilderExt;
use std::process::Command;

fn fixture(tag: &str) -> (Scratch, VirtBootMediaConfig, PathBuf) {
    let s = Scratch::new(tag);
    let disk = s.write("disk", b"old-disk");
    let vars = s.write("vars", b"old-vars");
    let sd = s.write("source-disk", b"new-disk");
    let sv = s.write("source-vars", b"new-vars");
    let snapshot = s.path("snapshot");
    create_snapshot(&sd, &sv, &snapshot, "runtime").unwrap();
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.nvme_disk = Some(WritableMedia::new(disk).with_write_back(true));
    media.flash_vars = WritableMedia::new(vars).with_write_back(true);
    (s, media, snapshot)
}

#[test]
fn second_namespace_alone_uses_the_same_pair_selection() {
    let (_s, mut media, snapshot) = fixture("managed-runtime-second");
    media.nvme_target = media.nvme_disk.take();
    LockedPair::open(
        &media.nvme_target.as_ref().unwrap().path,
        &media.flash_vars.path,
    )
    .unwrap()
    .restore(&snapshot)
    .unwrap();
    let _guard = acquire(&mut media).unwrap();
    assert!(media.nvme_disk.is_none());
    assert_eq!(
        fs::read(&media.nvme_target.as_ref().unwrap().path).unwrap(),
        b"new-disk"
    );
}

#[test]
fn unmanaged_multi_disk_works_but_managed_shared_vars_are_rejected() {
    let (s, mut media, snapshot) = fixture("managed-runtime-multi");
    media.nvme_target = Some(WritableMedia::new(s.write("target", b"target")));
    drop(acquire(&mut media).unwrap());
    LockedPair::open(
        &media.nvme_disk.as_ref().unwrap().path,
        &media.flash_vars.path,
    )
    .unwrap()
    .restore(&snapshot)
    .unwrap();
    let original = media.clone();
    assert!(acquire(&mut media).is_err());
    assert_eq!(media, original);
}

#[test]
fn deleted_selected_directory_does_not_fall_back_to_originals() {
    let (_s, mut media, snapshot) = fixture("managed-runtime-missing");
    let mut pair = LockedPair::open(
        &media.nvme_disk.as_ref().unwrap().path,
        &media.flash_vars.path,
    )
    .unwrap();
    pair.restore(&snapshot).unwrap();
    let selected = pair.paths().unwrap().0;
    fs::remove_dir_all(selected.parent().unwrap()).unwrap();
    assert!(pair.paths().is_err());
    drop(pair);
    assert!(acquire(&mut media).is_err());
}

#[test]
fn incomplete_store_initialization_fails_closed() {
    let (_s, mut media, _) = fixture("managed-runtime-incomplete");
    let disk = fs::canonicalize(&media.nvme_disk.as_ref().unwrap().path).unwrap();
    let vars = fs::canonicalize(&media.flash_vars.path).unwrap();
    fs::DirBuilder::new()
        .mode(0o700)
        .create(stable_root(&disk, &vars))
        .unwrap();
    assert!(acquire(&mut media).is_err());
}

#[test]
fn firmware_only_probe_does_not_require_default_vars_file() {
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.flash_vars.path = PathBuf::from("/no-such-vars-fixture");
    acquire(&mut media).unwrap();
}

fn assert_owned(path: &Path) {
    assert_eq!(
        MediaLease::acquire([path]).unwrap_err().kind(),
        io::ErrorKind::WouldBlock
    );
}

fn vars_case(tag: &str, managed: bool, second: bool) {
    let (s, mut media, snapshot) = fixture(tag);
    let logical_vars = media.flash_vars.path.clone();
    if managed {
        LockedPair::open(&media.nvme_disk.as_ref().unwrap().path, &logical_vars)
            .unwrap()
            .restore(&snapshot)
            .unwrap();
    }
    if second {
        media.nvme_target = Some(WritableMedia::new(s.write("second", b"second")));
    }
    let mut guard = acquire(&mut media).unwrap();
    assert_owned(&media.flash_vars.path);
    guard.persist_vars(b"persisted-vars").unwrap();
    let alias = s.path("persisted-alias");
    fs::hard_link(&media.flash_vars.path, &alias).unwrap();
    assert_owned(&media.flash_vars.path);
    assert_owned(&alias);
    assert_owned(&media.nvme_disk.as_ref().unwrap().path);
    if let Some(second) = &media.nvme_target {
        assert_owned(&second.path);
    }
    if managed {
        assert_eq!(fs::read(logical_vars).unwrap(), b"old-vars");
    }
    drop(guard);
    MediaLease::acquire([alias.as_path(), media.flash_vars.path.as_path()]).unwrap();
}

#[test]
fn unmanaged_vars_persistence_retains_the_new_inode() {
    vars_case("runtime-persist-unmanaged", false, false);
}

#[test]
fn managed_vars_persistence_retains_the_new_inode() {
    vars_case("runtime-persist-managed", true, false);
}

#[test]
fn restore_after_runtime_vars_write_interruption() {
    const CHILD: &str = "BRIDGEVM_TEST_INTERRUPTED_RUNTIME_VARS";
    const EXIT: i32 = 81;
    if let Some(root) = std::env::var_os(CHILD) {
        let root = PathBuf::from(root);
        let mut media = VirtBootMediaConfig::qemu_defaults();
        media.nvme_disk = Some(WritableMedia::new(root.join("disk")).with_write_back(true));
        media.flash_vars = WritableMedia::new(root.join("vars")).with_write_back(true);
        let mut runtime = acquire(&mut media).unwrap();
        runtime
            .persist_vars_using(b"interrupted vars write", |staged, _| {
                assert_eq!(fs::read(staged).unwrap(), b"interrupted vars write");
                std::process::exit(EXIT);
            })
            .unwrap();
        panic!("the child did not enter the real runtime write path");
    }

    let (_scratch, media, snapshot) = fixture("managed-runtime-vars-abrupt-exit");
    let disk = &media.nvme_disk.as_ref().unwrap().path;
    let vars = &media.flash_vars.path;
    restore_snapshot(&snapshot, disk, vars).unwrap();
    let current = LockedPair::open(disk, vars).unwrap().paths().unwrap().1;
    let status = Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "snapshot_pair::managed::runtime::tests::restore_after_runtime_vars_write_interruption",
        ])
        .env(CHILD, disk.parent().unwrap())
        .status()
        .unwrap();
    assert_eq!(status.code(), Some(EXIT));
    assert_eq!(fs::read(&current).unwrap(), b"new-vars");
    let debris: Vec<_> = fs::read_dir(current.parent().unwrap())
        .unwrap()
        .map(|item| item.unwrap().path())
        .filter(|path| {
            path.file_name()
                .unwrap()
                .to_string_lossy()
                .starts_with(".bridgevm-write-")
        })
        .collect();
    assert_eq!(debris.len(), 1);
    assert_eq!(fs::read(&debris[0]).unwrap(), b"interrupted vars write");
    let restored = restore_snapshot(&snapshot, disk, vars);
    assert!(
        restored.is_ok(),
        "restore should succeed after a runtime vars write interruption: {restored:?}"
    );
    assert_eq!(fs::read(current).unwrap(), b"new-vars");
}

#[test]
fn two_disk_vars_persistence_retains_the_new_inode() {
    vars_case("runtime-persist-two-disks", false, true);
}

#[test]
fn two_disks_and_the_vars_must_be_distinct_files() {
    let (s, mut media, _) = fixture("runtime-two-disks-shared");
    let alias = s.path("vars-alias");
    fs::hard_link(&media.flash_vars.path, &alias).unwrap();
    media.nvme_target = Some(WritableMedia::new(alias).with_write_back(true));
    assert!(acquire(&mut media).is_err());
}

#[test]
fn vars_kept_in_memory_need_no_file() {
    let s = Scratch::new("runtime-persist-no-disk");
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.flash_vars.path = s.path("absent-parent/absent-vars");
    acquire(&mut media)
        .unwrap()
        .persist_vars(b"unused")
        .unwrap();
    assert!(!s.path("absent-parent").exists());
}

#[test]
fn runtime_selects_restored_pair_and_persists_vars_there() {
    let (_s, mut media, snapshot) = fixture("managed-runtime-selected");
    let disk = media.nvme_disk.as_ref().unwrap().path.clone();
    let vars = media.flash_vars.path.clone();
    LockedPair::open(&disk, &vars)
        .unwrap()
        .restore(&snapshot)
        .unwrap();
    let mut guard = acquire(&mut media).unwrap();
    assert_eq!(
        fs::read(&media.nvme_disk.as_ref().unwrap().path).unwrap(),
        b"new-disk"
    );
    assert_eq!(media.flash_vars.read_bounded(128).unwrap(), b"new-vars");
    guard.persist_vars(b"guest-vars").unwrap();
    assert_eq!(fs::read(&vars).unwrap(), b"old-vars");
    assert!(LockedPair::open(&disk, &vars).is_err());
    assert!(MediaLease::acquire([media.nvme_disk.as_ref().unwrap().path.as_path()]).is_err());
    drop(guard);
    assert_eq!(
        fs::read(LockedPair::open(&disk, &vars).unwrap().paths().unwrap().1).unwrap(),
        b"guest-vars"
    );
}

/// Rollback mode: the VM's own disk and variables, here a restored pair, stay
/// as they were; a Windows restart finds the session's copies again.
#[test]
fn a_rollback_session_writes_only_its_clones() {
    let (s, mut media, snapshot) = fixture("managed-runtime-rollback");
    let mut restarted = media.clone();
    let disk = media.nvme_disk.as_ref().unwrap().path.clone();
    let vars = media.flash_vars.path.clone();
    LockedPair::open(&disk, &vars)
        .unwrap()
        .restore(&snapshot)
        .unwrap();
    let own_state = s.write("vars.share-sync", b"as the disk was");
    media.rollback_dir = Some(s.path("rollback"));
    restarted.rollback_dir = media.rollback_dir.clone();

    let mut guard = acquire(&mut media).unwrap();
    let session_disk = &media.nvme_disk.as_ref().unwrap().path;
    assert_eq!(fs::read(session_disk).unwrap(), b"new-disk");
    fs::write(session_disk, b"changed!").unwrap();
    // The shared folder's state goes with the disk it describes (share_sync_file.rs).
    let session_state = s.path("rollback").join("vars.fd.share-sync");
    assert_eq!(fs::read(&session_state).unwrap(), b"as the disk was");
    fs::write(&session_state, b"changed!").unwrap();
    guard.persist_vars(b"changed!").unwrap();
    assert!(LockedPair::open(&disk, &vars).is_err(), "the VM is in use");
    drop(guard);

    let guard = acquire(&mut restarted).unwrap();
    let session_disk = &restarted.nvme_disk.as_ref().unwrap().path;
    assert_eq!(fs::read(session_disk).unwrap(), b"changed!");
    assert_eq!(restarted.flash_vars.read_bounded(128).unwrap(), b"changed!");
    assert_eq!(fs::read(&session_state).unwrap(), b"changed!");
    assert_eq!(fs::read(&own_state).unwrap(), b"as the disk was");
    drop(guard);

    let (disk, vars) = LockedPair::open(&disk, &vars).unwrap().paths().unwrap();
    assert_eq!(fs::read(disk).unwrap(), b"new-disk");
    assert_eq!(fs::read(vars).unwrap(), b"new-vars");
}

#[test]
fn public_api_and_native_runtime_share_the_selected_pair() {
    let s = Scratch::new("managed-api-runtime");
    let disk = s.write("disk", b"original disk");
    let vars = s.write("vars", b"original vars");
    let original = create_snapshot(&disk, &vars, &s.path("snap"), "vm").unwrap();
    fs::write(&disk, b"clobbered disk").unwrap();
    fs::write(&vars, b"clobbered vars").unwrap();
    assert_eq!(
        restore_snapshot(&s.path("snap"), &disk, &vars).unwrap(),
        original
    );
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.nvme_disk = Some(WritableMedia::new(&disk).with_write_back(true));
    media.flash_vars = WritableMedia::new(&vars).with_write_back(true);
    let mut runtime = acquire(&mut media).unwrap();
    assert_eq!(
        fs::read(&media.nvme_disk.as_ref().unwrap().path).unwrap(),
        b"original disk"
    );
    assert_eq!(
        media.flash_vars.read_bounded(128).unwrap(),
        b"original vars"
    );
    assert!(create_snapshot(&disk, &vars, &s.path("busy"), "vm").is_err());
    fs::write(&media.nvme_disk.as_ref().unwrap().path, b"guest disk").unwrap();
    runtime.persist_vars(b"guest vars").unwrap();
    drop(runtime);
    let changed = create_snapshot(&disk, &vars, &s.path("changed"), "vm").unwrap();
    assert_eq!(fs::read(s.path("changed/disk.raw")).unwrap(), b"guest disk");
    assert_eq!(fs::read(s.path("changed/vars.fd")).unwrap(), b"guest vars");
    assert_ne!(changed.disk_sha256, original.disk_sha256);
    assert_eq!(
        restore_snapshot(&s.path("snap"), &disk, &vars).unwrap(),
        original
    );
    assert_eq!(
        create_snapshot(&disk, &vars, &s.path("again"), "vm").unwrap(),
        original
    );
    assert_eq!(fs::read(disk).unwrap(), b"clobbered disk");
    assert_eq!(fs::read(vars).unwrap(), b"clobbered vars");
}

#[test]
fn atomic_publication_owns_both_inodes_and_recovers_from_uncertain_errors() {
    for managed in [false, true] {
        for after_rename in [false, true] {
            let (s, mut media, snapshot) = fixture("runtime-persist-atomic-errors");
            if managed {
                LockedPair::open(
                    &media.nvme_disk.as_ref().unwrap().path,
                    &media.flash_vars.path,
                )
                .unwrap()
                .restore(&snapshot)
                .unwrap();
            }
            let mut guard = acquire(&mut media).unwrap();
            let destination = media.flash_vars.path.clone();
            let old_bytes = fs::read(&destination).unwrap();
            let old_alias = s.path("old-alias");
            let new_alias = s.path("new-alias");
            fs::hard_link(&destination, &old_alias).unwrap();
            let result = guard.persist_vars_using(b"next-vars", |staged, dest| {
                fs::hard_link(staged, &new_alias)?;
                for path in [staged, dest, old_alias.as_path(), new_alias.as_path()] {
                    assert_owned(path);
                }
                if after_rename {
                    fs::rename(staged, dest)?;
                    assert_owned(dest);
                    assert_owned(&new_alias);
                }
                Err(io::Error::other("injected publication error"))
            });
            assert!(result.is_err());
            assert_owned(&old_alias);
            assert_owned(&new_alias);
            assert_eq!(
                fs::read(&destination).unwrap(),
                if after_rename {
                    b"next-vars".to_vec()
                } else {
                    old_bytes
                }
            );
            guard.persist_vars(b"recovered-vars").unwrap();
            MediaLease::acquire([old_alias.as_path(), new_alias.as_path()]).unwrap();
            assert_owned(&destination);
            drop(guard);
            MediaLease::acquire([destination.as_path()]).unwrap();
        }
    }
}

#[test]
fn owned_staging_never_truncates_preexisting_temp_aliases() {
    let (s, mut media, _) = fixture("runtime-persist-temp-alias");
    let original = s.write("unrelated", b"preserve");
    fs::hard_link(&original, s.path(".vars.tmp")).unwrap();
    let mut guard = acquire(&mut media).unwrap();
    guard.persist_vars(b"saved-vars").unwrap();
    assert_eq!(fs::read(original).unwrap(), b"preserve");
    assert_eq!(fs::read(s.path(".vars.tmp")).unwrap(), b"preserve");
}

#[test]
fn staging_cleanup_does_not_remove_a_replacement_at_the_old_name() {
    let (_s, mut media, _) = fixture("runtime-persist-temp-replacement");
    let mut guard = acquire(&mut media).unwrap();
    let mut replacement = None;
    guard
        .persist_vars_using(b"saved", |staged, destination| {
            fs::rename(staged, destination)?;
            fs::write(staged, b"replacement")?;
            replacement = Some(staged.to_path_buf());
            Ok(())
        })
        .unwrap();
    assert_eq!(fs::read(replacement.unwrap()).unwrap(), b"replacement");
}

#[test]
fn a_data_disk_that_cannot_be_used_is_left_out_and_a_leased_one_is_held() {
    let (s, mut media, _snapshot) = fixture("runtime-data-disks");
    let data = s.write("data", b"data");
    let main = media.nvme_disk.as_ref().unwrap().path.clone();
    // Missing, and the VM's own disk again: neither may stop the start.
    media.data_disks = vec![s.path("absent"), data.clone(), main];
    let owner = acquire(&mut media).unwrap();
    assert_eq!(media.data_disks, std::slice::from_ref(&data));
    assert!(MediaLease::acquire([data.as_path()]).is_err(), "not held");
    drop(owner);
    MediaLease::acquire([data.as_path()]).unwrap();
}

/// Each save cut short by a crash or Force Stop left 64 MiB beside the vars.
#[test]
fn a_save_removes_what_an_interrupted_run_left() {
    let s = Scratch::new("runtime-staging-debris");
    let mut child = Command::new("/usr/bin/true").spawn().unwrap();
    let dead = child.id();
    child.wait().unwrap();
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.flash_vars = WritableMedia::new(s.write("vars", b"old")).with_write_back(true);
    let left = s.write(&format!(".bridgevm-write-{dead}-3.tmp"), b"cut short");
    // launchd's process ID stands for another VM that is still running.
    let running = s.write(".bridgevm-write-1-0.tmp", b"another VM");
    let other = s.write(&format!(".bridgevm-write-{dead}-notes.tmp"), b"not ours");
    let mut guard = acquire(&mut media).unwrap();
    guard.persist_vars(b"new").unwrap();
    assert_eq!(fs::read(s.path("vars")).unwrap(), b"new");
    assert!(!left.exists());
    assert!(running.exists() && other.exists());
}

/// The firmware's vars image is 64 MiB, nearly all of it zeros.
#[test]
#[cfg(target_os = "macos")]
fn saved_vars_take_only_the_space_of_their_contents() {
    let s = Scratch::new("runtime-sparse-vars");
    let mut media = VirtBootMediaConfig::qemu_defaults();
    media.flash_vars = WritableMedia::new(s.write("vars", b"old")).with_write_back(true);
    let mut vars = vec![0u8; 64 << 20];
    vars[5000] = 7;
    vars[700_000] = 9;
    let mut guard = acquire(&mut media).unwrap();
    guard.persist_vars(&vars).unwrap();
    assert!(fs::read(s.path("vars")).unwrap() == vars);
    let allocated = fs::metadata(s.path("vars")).unwrap().blocks() * 512;
    assert!(allocated < 8 << 20, "{allocated} bytes");
}
