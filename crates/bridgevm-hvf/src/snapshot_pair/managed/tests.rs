use super::*;
use crate::snapshot_pair::tests::Scratch;
use crate::snapshot_pair::{create_snapshot, restore_snapshot, verify_snapshot};

fn fixture(tag: &str) -> (Scratch, PathBuf, PathBuf, PathBuf) {
    let s = Scratch::new(tag);
    let disk = s.write("disk", b"old-disk");
    let vars = s.write("vars", b"old-vars");
    let sd = s.write("source-disk", b"new-disk");
    let sv = s.write("source-vars", b"new-vars");
    let snapshot = s.path("snapshot");
    create_snapshot(&sd, &sv, &snapshot, "managed").unwrap();
    (s, disk, vars, snapshot)
}

fn contents(pair: &LockedPair) -> (Vec<u8>, Vec<u8>) {
    let (disk, vars) = pair.paths().unwrap();
    (fs::read(disk).unwrap(), fs::read(vars).unwrap())
}

#[test]
fn selects_both_restored_files() {
    let (_s, disk, vars, snapshot) = fixture("managed-select");
    let mut pair = LockedPair::open(&disk, &vars).unwrap();
    assert_eq!(
        contents(&pair),
        (b"old-disk".to_vec(), b"old-vars".to_vec())
    );
    pair.restore(&snapshot).unwrap();
    assert_eq!(
        contents(&pair),
        (b"new-disk".to_vec(), b"new-vars".to_vec())
    );
    assert_eq!(fs::read(&vars).unwrap(), b"old-vars");
    drop(pair);
    let reopened = LockedPair::open(&disk, &vars).unwrap();
    assert_eq!(
        contents(&reopened),
        (b"new-disk".to_vec(), b"new-vars".to_vec())
    );
}

/// The pre-restore disk stayed whole beside the selected generation, so the changes a
/// restore discards kept their space on the Mac for good.
#[test]
fn restore_gives_back_the_original_disk_blocks_and_keeps_its_size() {
    let s = Scratch::new("managed-release");
    let size = 4 << 20;
    let disk = s.write("disk", &vec![0xA5; size]);
    let vars = s.write("vars", b"old-vars");
    let sd = s.write("source-disk", &vec![0x5A; size]);
    let sv = s.write("source-vars", b"new-vars");
    let snapshot = s.path("snapshot");
    create_snapshot(&sd, &sv, &snapshot, "managed").unwrap();
    let mut pair = LockedPair::open(&disk, &vars).unwrap();
    assert!(fs::metadata(&disk).unwrap().blocks() > 0);

    pair.restore(&snapshot).unwrap();

    let original = fs::metadata(&disk).unwrap();
    assert_eq!(
        original.len(),
        size as u64,
        "launch checks the logical disk's size"
    );
    assert_eq!(original.blocks(), 0, "the discarded disk keeps no space");
    assert!(fs::read(&disk).unwrap().iter().all(|&b| b == 0));
    assert_eq!(contents(&pair).0, vec![0x5A; size]);
    assert_eq!(fs::read(&vars).unwrap(), b"old-vars");
}

#[test]
fn corrupt_source_and_missing_selected_file_fail_closed() {
    let (_s, disk, vars, snapshot) = fixture("managed-corrupt");
    let mut pair = LockedPair::open(&disk, &vars).unwrap();
    pair.restore(&snapshot).unwrap();
    fs::write(snapshot.join("vars.fd"), b"corrupt").unwrap();
    assert!(pair.restore(&snapshot).is_err());
    assert_eq!(
        contents(&pair),
        (b"new-disk".to_vec(), b"new-vars".to_vec())
    );
    fs::remove_file(pair.paths().unwrap().1).unwrap();
    assert!(pair.paths().is_err());
    drop(pair);
    assert!(LockedPair::open(&disk, &vars).is_err());
}

/// One full read: the source is not hashed before its copy, so a same-size corrupt member
/// reaches staging and the staged hash refuses it before share state or selection change.
#[test]
fn restore_hashes_only_its_staged_copy() {
    let (s, disk, vars, snapshot) = fixture("managed-hash-once");
    fs::write(snapshot.join("disk.raw"), b"bad-disk").unwrap();
    let share = s.write("vars.share-sync", b"synced");
    let mut pair = LockedPair::open(&disk, &vars).unwrap();
    let mut copied = Vec::new();
    let result = pair.restore_using(&snapshot, |src, dst| {
        copied.push(src.file_name().unwrap().to_str().unwrap().to_owned());
        copy_and_sync(src, dst)
    });
    assert_eq!(copied, ["disk.raw", "vars.fd", "manifest.json"]);
    assert!(
        matches!(&result, Err(SnapshotError::HashMismatch { file }) if file == "disk.raw"),
        "{result:?}"
    );
    assert_eq!(
        contents(&pair),
        (b"old-disk".to_vec(), b"old-vars".to_vec())
    );
    assert_eq!(fs::read(share).unwrap(), b"synced");
    assert!(!pair.root.join("staging").exists());
}

/// A crash can leave a restore's partial copy, its whole copy or the pair it replaced in staging,
/// and half a setup beside the root. The selected pair stays, and the next restore goes on.
#[test]
fn an_interrupted_restore_leaves_a_whole_pair_and_can_be_repeated() {
    for restored_before in [false, true] {
        let (_s, disk, vars, snapshot) = fixture("managed-interrupted");
        let mut pair = LockedPair::open(&disk, &vars).unwrap();
        if restored_before {
            pair.restore(&snapshot).unwrap();
        }
        let selected = pair.paths().unwrap();
        fs::write(&selected.0, b"guest-disk").unwrap();
        fs::write(&selected.1, b"guest-vars").unwrap();
        for files in [
            &["disk.raw"] as &[&str],
            &["disk.raw", "vars.fd", "manifest.json"],
        ] {
            let result = pair.restore_using(&snapshot, |from, to| {
                assert!(from.ends_with("disk.raw"));
                fs::write(to, b"part").unwrap();
                Err(io::Error::from_raw_os_error(libc::ENOSPC))
            });
            assert!(result.is_err());
            assert!(
                !pair.root.join("staging").exists(),
                "a full drive keeps no partial copy"
            );
            fs::create_dir(pair.root.join("staging")).unwrap();
            for file in files {
                fs::write(pair.root.join("staging").join(file), b"left").unwrap();
            }
            drop(pair);
            pair = LockedPair::open(&disk, &vars).unwrap();
            assert_eq!(contents(&pair).0, b"guest-disk");
        }
        pair.restore(&snapshot).unwrap();
        assert_eq!(
            contents(&pair),
            (b"new-disk".to_vec(), b"new-vars".to_vec())
        );
        assert!(!pair.root.join("staging").exists());
    }
    let (s, disk, vars, snapshot) = fixture("managed-interrupted-setup");
    let mut pair = LockedPair::open(&disk, &vars).unwrap();
    let name = format!(
        ".bridgevm-init-{}",
        pair.root.file_name().unwrap().to_str().unwrap()
    );
    fs::create_dir(s.path(&name)).unwrap();
    fs::write(s.path(&name).join("original"), b"").unwrap();
    pair.restore(&snapshot).unwrap();
    assert_eq!(contents(&pair).0, b"new-disk");
    assert!(!s.path(&name).exists());
}

#[test]
fn selected_directory_symlink_is_not_followed() {
    let (s, disk, vars, _) = fixture("managed-symlink");
    let pair = LockedPair::open(&disk, &vars).unwrap();
    fs::DirBuilder::new()
        .mode(0o700)
        .create(&pair.root)
        .unwrap();
    std::os::unix::fs::symlink(&s.0, pair.root.join("current")).unwrap();
    assert!(pair.paths().is_err());
}

#[test]
fn logical_pair_lease_excludes_competing_readers_and_legacy_restore() {
    let (_s, disk, vars, snapshot) = fixture("managed-lock");
    let pair = LockedPair::open(&disk, &vars).unwrap();
    assert!(LockedPair::open(&disk, &vars).is_err());
    assert!(crate::snapshot_pair::restore_snapshot(&snapshot, &disk, &vars).is_err());
    drop(pair);
    LockedPair::open(&disk, &vars).unwrap();
}

#[test]
fn disk_vars_alias_is_rejected() {
    let (s, disk, _, _) = fixture("managed-alias");
    let alias = s.path("alias");
    fs::hard_link(&disk, &alias).unwrap();
    assert!(LockedPair::open(&disk, &alias).is_err());
}

#[test]
fn separate_disk_and_metadata_directories_use_one_selected_generation() {
    let s = Scratch::new("managed-api-layout");
    fs::create_dir(s.path("disks")).unwrap();
    fs::create_dir(s.path("metadata")).unwrap();
    let disk = s.write("disks/hvf-target.raw", b"disk");
    let vars = s.write("metadata/hvf-vars.fd", b"vars");
    create_snapshot(&disk, &vars, &s.path("snapshot"), "vm").unwrap();
    restore_snapshot(&s.path("snapshot"), &disk, &vars).unwrap();
    let pair = LockedPair::open(&disk, &vars).unwrap();
    let (selected_disk, selected_vars) = pair.paths().unwrap();
    assert_eq!(selected_disk.parent(), selected_vars.parent());
    assert!(MediaLease::acquire([selected_vars.as_path()]).is_err());
    assert_eq!(fs::read(selected_disk).unwrap(), b"disk");
    assert_eq!(fs::read(selected_vars).unwrap(), b"vars");
}

#[test]
fn export_after_restore_reads_selected_generation_not_logical_originals() {
    let s = Scratch::new("managed-export-selected");
    fs::create_dir_all(s.path("vm/disks")).unwrap();
    fs::create_dir_all(s.path("vm/metadata")).unwrap();
    let disk = s.write("vm/disks/disk.raw", b"restored-disk");
    let vars = s.write("vm/metadata/vars.fd", b"restored-vars");
    let source = s.path("source.snapshot");
    create_snapshot(&disk, &vars, &source, "vm").unwrap();

    fs::write(&disk, b"pre-restore-stale-disk").unwrap();
    fs::write(&vars, b"pre-restore-stale-vars").unwrap();
    restore_snapshot(&source, &disk, &vars).unwrap();
    fs::write(&disk, b"logical-original-stale-disk").unwrap();
    fs::write(&vars, b"logical-original-stale-vars").unwrap();

    let exported = s.path("external.snapshot");
    let manifest = create_snapshot(&disk, &vars, &exported, "vm").unwrap();
    assert_eq!(verify_snapshot(&exported).unwrap(), manifest);
    assert_eq!(
        fs::read(exported.join("disk.raw")).unwrap(),
        b"restored-disk"
    );
    assert_eq!(
        fs::read(exported.join("vars.fd")).unwrap(),
        b"restored-vars"
    );
    assert_eq!(fs::read(disk).unwrap(), b"logical-original-stale-disk");
    assert_eq!(fs::read(vars).unwrap(), b"logical-original-stale-vars");
}

#[test]
fn export_refuses_while_another_owner_holds_the_selected_pair() {
    let s = Scratch::new("managed-export-owned");
    let disk = s.write("disk.raw", b"disk");
    let vars = s.write("vars.fd", b"vars");
    let _owner = LockedPair::open(&disk, &vars).unwrap();
    let exported = s.path("external.snapshot");
    assert!(create_snapshot(&disk, &vars, &exported, "vm").is_err());
    assert!(!exported.exists());
}

fn assert_owned(path: &Path) {
    assert_eq!(
        MediaLease::acquire([path]).unwrap_err().kind(),
        io::ErrorKind::WouldBlock
    );
}

fn alias(s: &Scratch, path: &Path, name: &str) -> PathBuf {
    let alias = s.path(name);
    fs::hard_link(path, &alias).unwrap();
    alias
}

#[test]
fn repeated_restore_owns_new_inodes_and_releases_old_generations() {
    let (s, disk, vars, snapshot) = fixture("managed-repeat-ownership");
    let mut pair = LockedPair::open(&disk, &vars).unwrap();
    let mut previous: Option<(PathBuf, PathBuf)> = None;
    for generation in 0..3 {
        pair.restore(&snapshot).unwrap();
        let (selected_disk, selected_vars) = pair.paths().unwrap();
        let disk_alias = alias(&s, &selected_disk, &format!("disk-alias-{generation}"));
        let vars_alias = alias(&s, &selected_vars, &format!("vars-alias-{generation}"));
        for path in [&selected_disk, &selected_vars, &disk_alias, &vars_alias] {
            assert_owned(path);
        }
        assert_owned(&disk);
        assert_owned(&vars);
        if let Some((old_disk, old_vars)) = previous.take() {
            MediaLease::acquire([old_disk.as_path(), old_vars.as_path()]).unwrap();
        }
        previous = Some((disk_alias, vars_alias));
    }
    let selected = pair.paths().unwrap();
    drop(pair);
    let (disk_alias, vars_alias) = previous.unwrap();
    MediaLease::acquire([
        selected.0.as_path(),
        selected.1.as_path(),
        disk_alias.as_path(),
        vars_alias.as_path(),
    ])
    .unwrap();
}

mod identity {
    use super::*;
    use crate::media::{VirtBootMediaConfig, WritableMedia};

    fn fixture(tag: &str) -> (Scratch, PathBuf, PathBuf) {
        let s = Scratch::new(tag);
        fs::create_dir_all(s.path("vm/disks")).unwrap();
        fs::create_dir_all(s.path("vm/metadata")).unwrap();
        let disk = s.write("vm/disks/disk.raw", b"restored-disk");
        let vars = s.write("vm/metadata/vars.fd", b"restored-vars");
        create_snapshot(&disk, &vars, &s.path("snapshot"), "move").unwrap();
        fs::write(&disk, b"stale-disk").unwrap();
        fs::write(&vars, b"stale-vars").unwrap();
        restore_snapshot(&s.path("snapshot"), &disk, &vars).unwrap();
        (
            s,
            fs::canonicalize(disk).unwrap(),
            fs::canonicalize(vars).unwrap(),
        )
    }

    fn moved(s: &Scratch) -> (PathBuf, PathBuf) {
        fs::rename(s.path("vm"), s.path("moved")).unwrap();
        (
            s.path("moved/disks/disk.raw"),
            s.path("moved/metadata/vars.fd"),
        )
    }

    fn assert_current(disk: &Path, vars: &Path) {
        let pair = LockedPair::open(disk, vars).unwrap();
        let (d, v) = pair.paths().unwrap();
        assert_eq!(fs::read(d).unwrap(), b"restored-disk");
        assert_eq!(fs::read(v).unwrap(), b"restored-vars");
    }

    #[test]
    fn whole_bundle_move_preserves_snapshot_and_native_selection() {
        let (s, _, _) = fixture("identity-move");
        let (disk, vars) = moved(&s);
        assert_current(&disk, &vars);
        create_snapshot(&disk, &vars, &s.path("after-move"), "move").unwrap();
        assert_eq!(
            fs::read(s.path("after-move/disk.raw")).unwrap(),
            b"restored-disk"
        );
        assert_eq!(
            fs::read(s.path("after-move/vars.fd")).unwrap(),
            b"restored-vars"
        );
        let mut media = VirtBootMediaConfig::qemu_defaults();
        media.nvme_disk = Some(WritableMedia::new(disk));
        media.flash_vars = WritableMedia::new(vars);
        let _owner = runtime::acquire(&mut media).unwrap();
        assert_eq!(
            fs::read(&media.nvme_disk.as_ref().unwrap().path).unwrap(),
            b"restored-disk"
        );
        assert_eq!(
            media.flash_vars.read_bounded(128).unwrap(),
            b"restored-vars"
        );
    }

    #[test]
    fn legacy_identity_upgrades_before_a_bundle_move() {
        let (s, disk, vars) = fixture("identity-upgrade");
        fs::rename(stable_root(&disk, &vars), legacy_root(&disk, &vars)).unwrap();
        assert_current(&disk, &vars);
        assert!(!legacy_root(&disk, &vars).exists());
        let (disk, vars) = moved(&s);
        assert_current(&disk, &vars);
    }

    #[test]
    fn already_moved_legacy_identity_refuses_instead_of_guessing() {
        let (s, disk, vars) = fixture("identity-orphan");
        fs::rename(stable_root(&disk, &vars), legacy_root(&disk, &vars)).unwrap();
        let (disk, vars) = moved(&s);
        let error = LockedPair::open(&disk, &vars)
            .err()
            .expect("moved legacy root remains unbound");
        assert!(error.to_string().contains("exact original location"));
        assert!(create_snapshot(&disk, &vars, &s.path("wrong"), "move").is_err());
    }

    #[test]
    fn changing_relative_vars_binding_refuses_instead_of_falling_back() {
        let (s, disk, vars) = fixture("identity-rebind");
        let renamed = s.path("vm/metadata/renamed.fd");
        fs::rename(vars, &renamed).unwrap();
        assert!(LockedPair::open(&disk, &renamed).is_err());
    }

    #[test]
    fn simultaneous_old_and_new_roots_are_not_silently_prioritized() {
        let (_s, disk, vars) = fixture("identity-conflict");
        fs::DirBuilder::new()
            .mode(0o700)
            .create(legacy_root(&disk, &vars))
            .unwrap();
        assert!(LockedPair::open(&disk, &vars).is_err());
        assert_eq!(
            fs::read(stable_root(&disk, &vars).join("current/disk.raw")).unwrap(),
            b"restored-disk"
        );
    }
}
