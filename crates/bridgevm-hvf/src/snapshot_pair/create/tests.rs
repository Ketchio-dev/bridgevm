use super::*;
use crate::snapshot_pair::files::COPY_CHUNK;
use crate::snapshot_pair::files::{stop_for_test, stream_and_sync, stream_import, SOURCE_CHANGED};
use crate::snapshot_pair::managed::LockedPair;
use crate::snapshot_pair::tests::Scratch;
use crate::snapshot_pair::{restore_snapshot, verify_snapshot};
use std::os::unix::fs::FileExt;

fn put(dir: &Path, files: &[&str]) {
    fs::create_dir_all(dir).unwrap();
    for file in files {
        fs::write(dir.join(file), b"left").unwrap();
    }
}

/// Every file under `dir` with its bytes.
fn tree(dir: &Path) -> Vec<(PathBuf, Vec<u8>)> {
    let mut found = Vec::new();
    for entry in fs::read_dir(dir).into_iter().flatten().flatten() {
        let path = entry.path();
        if path.is_dir() {
            found.extend(tree(&path));
        } else {
            found.push((path.clone(), fs::read(path).unwrap_or_default()));
        }
    }
    found.sort();
    found
}

#[test]
fn restore_saving_captures_the_selected_pair_and_returns_the_restored_manifest() {
    let s = Scratch::new("restore-saving-selected");
    let (disk, vars) = (s.write("disk", b"then"), s.write("vars", b"boot"));
    let source = s.path("metadata/snapshots/then.snapshot");
    let dest = source.with_file_name("now.snapshot");
    let original = create_snapshot(&disk, &vars, &source, "original").unwrap();
    restore_snapshot(&source, &disk, &vars).unwrap();
    {
        let current = LockedPair::open(&disk, &vars).unwrap();
        let (d, v) = current.paths().unwrap();
        fs::write(d, b"now").unwrap();
        fs::write(v, b"new boot").unwrap();
    }
    fs::create_dir(&dest).unwrap();
    let restored = restore_saving(&source, &disk, &vars, &dest, "duplicate").unwrap();
    assert_eq!(restored, original);
    assert_eq!(verify_snapshot(&dest).unwrap().vm_id, "duplicate");
    assert_eq!(fs::read(dest.join(DISK_NAME)).unwrap(), b"now");
    assert_eq!(fs::read(dest.join(VARS_NAME)).unwrap(), b"new boot");
    let pair = LockedPair::open(&disk, &vars).unwrap();
    let (d, v) = pair.paths().unwrap();
    assert_eq!(fs::read(d).unwrap(), b"then");
    assert_eq!(fs::read(v).unwrap(), b"boot");
}

#[test]
fn restore_saving_never_reuses_a_snapshot_or_restores_after_a_failed_save() {
    let s = Scratch::new("restore-saving-refused");
    let (disk, vars) = (s.write("disk", b"then"), s.write("vars", b"boot"));
    let source = s.path("metadata/snapshots/then.snapshot");
    let old = source.with_file_name("old.snapshot");
    let dest = source.with_file_name("now.snapshot");
    let original = create_snapshot(&disk, &vars, &source, "vm").unwrap();
    create_snapshot(&disk, &vars, &old, "vm").unwrap();
    fs::write(&disk, b"now").unwrap();
    let save = |dest| restore_saving(&source, &disk, &vars, dest, "vm");
    assert!(save(&dest).is_err()); // not reserved
    assert!(save(&old).is_err());
    assert!(save(&source).is_err());
    fs::create_dir(&dest).unwrap();
    let alias = dest.with_file_name("alias.snapshot");
    std::os::unix::fs::symlink(&dest, &alias).unwrap();
    assert!(restore_saving(&alias, &disk, &vars, &dest, "vm").is_err());
    assert!(save(&alias).is_err());
    stop_for_test::set(true);
    let cancelled = save(&dest);
    stop_for_test::set(false);
    assert!(cancelled.is_err());
    let staging = staging_path(&dest);
    assert!(!staging.exists());
    put(&staging, &[DISK_NAME]);
    assert!(save(&dest).is_err());
    assert_eq!(fs::read(staging.join(DISK_NAME)).unwrap(), b"left");
    assert!(fs::read_dir(&dest).unwrap().next().is_none());
    assert_eq!(verify_snapshot(&source).unwrap(), original);
    assert_eq!(verify_snapshot(&old).unwrap(), original);
    let pair = LockedPair::open(&disk, &vars).unwrap();
    assert_eq!(
        pair.paths().unwrap(),
        (disk.canonicalize().unwrap(), vars.canonicalize().unwrap())
    );
}

#[test]
fn a_completed_disk_check_cannot_switch_the_pair_before_the_save_is_published() {
    let s = Scratch::new("restore-unpublished");
    let (disk, vars) = (s.write("disk", b"old"), s.write("vars", b"old firmware"));
    let source = s.path("metadata/snapshots/previous.snapshot");
    create_snapshot(&disk, &vars, &source, "vm").unwrap();
    fs::write(&disk, b"current").unwrap();
    fs::write(&vars, b"current firmware").unwrap();
    let mut pair = LockedPair::open(&disk, &vars).unwrap();
    let (saved, wait) = std::sync::mpsc::channel();
    drop(saved);
    let failed = pair
        .restore_after(&source, copy_and_sync, Some(wait))
        .unwrap_err();
    assert!(failed.to_string().contains("current VM was not saved"));
    let (selected, boot) = pair.paths().unwrap();
    assert_eq!(fs::read(selected).unwrap(), b"current");
    assert_eq!(fs::read(boot).unwrap(), b"current firmware");
    pair.restore(&source).unwrap();
    assert_eq!(fs::read(pair.paths().unwrap().0).unwrap(), b"old");
}

#[test]
fn restore_saving_keeps_a_verified_save_when_restore_fails() {
    let s = Scratch::new("restore-saving-corrupt");
    let (disk, vars) = (s.write("disk", b"then"), s.write("vars", b"boot"));
    let source = s.path("metadata/snapshots/then.snapshot");
    let dest = source.with_file_name("now.snapshot");
    create_snapshot(&disk, &vars, &source, "vm").unwrap();
    fs::write(source.join(VARS_NAME), b"oops").unwrap();
    fs::write(&disk, b"now").unwrap();
    fs::create_dir(&dest).unwrap();
    assert!(matches!(
        restore_saving(&source, &disk, &vars, &dest, "vm"),
        Err(SnapshotError::HashMismatch { .. })
    ));
    verify_snapshot(&dest).unwrap();
    assert_eq!(fs::read(dest.join(DISK_NAME)).unwrap(), b"now");
    let pair = LockedPair::open(&disk, &vars).unwrap();
    assert_eq!(
        pair.paths().unwrap(),
        (disk.canonicalize().unwrap(), vars.canonicalize().unwrap())
    );
}

#[test]
fn save_reserved_does_not_publish_over_or_clear_a_replacement_directory() {
    let s = Scratch::new("restore-saving-replaced");
    let (disk, vars) = (s.write("disk", b"then"), s.write("vars", b"boot"));
    let source = s.path("metadata/snapshots/then.snapshot");
    create_snapshot(&disk, &vars, &source, "vm").unwrap();
    let source = fs::canonicalize(source).unwrap();
    for name in ["empty", "occupied", "staging"] {
        let dest = source.with_file_name(name);
        fs::create_dir(&dest).unwrap();
        let staging = staging_path(&dest);
        let replaced = if name == "staging" { &staging } else { &dest };
        let mut identity = None;
        let result = save_reserved(&source, &dest, |stage| {
            let manifest = fill([&disk, &vars], stage, "vm", copy_and_sync)?;
            if name != "occupied" {
                fs::rename(replaced, s.path(name))?;
                fs::create_dir(replaced)?;
            }
            if name != "empty" {
                fs::write(replaced.join(DISK_NAME), b"keep")?;
            }
            identity = Some(fs::metadata(replaced)?.ino());
            Ok(manifest)
        });
        assert!(result.is_err());
        assert_eq!(identity.unwrap(), fs::metadata(replaced).unwrap().ino());
        if name != "empty" {
            assert_eq!(fs::read(replaced.join(DISK_NAME)).unwrap(), b"keep");
        }
        assert_eq!(staging.exists(), name == "staging");
    }
}

/// A crash can stop a create after any of its steps, and leave the replaced snapshot in staging.
#[test]
fn the_next_create_clears_what_an_interrupted_one_left() {
    for left in [
        &[] as &[&str],
        &[DISK_NAME],
        &[DISK_NAME, VARS_NAME, ".manifest.json.tmp"],
        &[DISK_NAME, "._disk.raw", VARS_NAME, MANIFEST_NAME],
        &[DISK_NAME, ".bridgevm-create-owner"],
    ] {
        let scratch = Scratch::new("create-interrupted");
        let (disk, vars) = (
            scratch.write("disk", b"disk"),
            scratch.write("vars", b"vars"),
        );
        let dest = scratch.path("snapshot");
        create_snapshot(&disk, &vars, &dest, "old").unwrap();
        put(&staging_path(&dest), left);
        fs::write(&disk, b"new!").unwrap();
        let created = create_snapshot(&disk, &vars, &dest, "new").unwrap();
        assert_eq!(verify_snapshot(&dest).unwrap(), created, "{left:?}");
        assert_eq!(fs::read(dest.join(DISK_NAME)).unwrap(), b"new!");
        assert!(!staging_path(&dest).exists(), "{left:?}");
    }
}

#[test]
fn an_export_keeps_everything_in_its_way_that_is_not_a_snapshot() {
    let scratch = Scratch::new("create-in-the-way");
    let (disk, vars) = (
        scratch.write("disk", b"disk"),
        scratch.write("vars", b"vars"),
    );
    let dest = scratch.path("out/snapshot");
    let cases: [&dyn Fn(); 7] = [
        &|| put(&dest, &["notes.txt"]),
        &|| put(&dest, &[DISK_NAME, VARS_NAME]),
        &|| put(&dest, &[DISK_NAME, VARS_NAME, MANIFEST_NAME]), // not a manifest
        &|| {
            create_snapshot(&disk, &vars, &dest, "old").unwrap();
            put(&dest, &["notes.txt"]);
        },
        &|| put(&scratch.path("out"), &["snapshot"]),
        &|| {
            put(&scratch.path("other"), &[]);
            put(&scratch.path("out"), &[]);
            std::os::unix::fs::symlink(scratch.path("other"), &dest).unwrap();
        },
        &|| put(&staging_path(&dest), &[DISK_NAME, "notes.txt"]),
    ];
    for (index, prepare) in cases.into_iter().enumerate() {
        prepare();
        let before = tree(&scratch.0);
        let error = create_snapshot(&disk, &vars, &dest, "new").unwrap_err();
        assert!(
            error.to_string().contains("left intact"),
            "{index}: {error}"
        );
        assert_eq!(tree(&scratch.0), before, "{index}");
        fs::remove_dir_all(scratch.path("out")).unwrap();
    }
    // It is looked at again after the copy.
    let result = create_using(&disk, &vars, &dest, "new", |from, to| {
        put(&dest, &["notes.txt"]);
        copy_and_sync(from, to)
    });
    assert!(result.is_err());
    assert_eq!(fs::read(dest.join("notes.txt")).unwrap(), b"left");
    assert!(!staging_path(&dest).exists());
}

#[test]
fn export_never_clears_a_completed_backup_named_like_its_staging() {
    let s = Scratch::new("export-staging-name");
    let (disk, vars) = (s.write("disk", b"one"), s.write("vars", b"boot"));
    let backup = s.path("backup");
    let hidden = staging_path(&backup);
    let previous = export_snapshot(&disk, &vars, &hidden, "first").unwrap();
    fs::write(&disk, b"two").unwrap();
    assert!(export_snapshot(&disk, &vars, &backup, "second").is_err());
    assert!(!backup.exists());
    assert_eq!(verify_snapshot(&hidden).unwrap(), previous);
}

#[test]
fn export_saved_checks_the_copy_before_replacing_an_earlier_backup() {
    let s = Scratch::new("export-saved");
    let (disk, vars) = (s.write("disk", b"then"), s.write("vars", b"boot"));
    let saved = s.path("saved.snapshot");
    let backup = s.path("backup");
    let original = create_snapshot(&disk, &vars, &saved, "before-duplicate").unwrap();
    fs::write(&disk, b"now!").unwrap();
    let previous = export_snapshot(&disk, &vars, &backup, "copy").unwrap();
    assert!(export_saved_snapshot(&saved, &backup, "another").is_err());
    for (member, bytes) in [(DISK_NAME, b"then"), (VARS_NAME, b"boot")] {
        fs::write(saved.join(member), b"bad!").unwrap();
        assert!(matches!(export_saved_snapshot(&saved, &backup, "copy"),
            Err(SnapshotError::HashMismatch { file }) if file == member));
        assert_eq!(verify_snapshot(&backup).unwrap(), previous);
        assert!(!staging_path(&backup).exists());
        fs::write(saved.join(member), bytes).unwrap();
    }
    let copied = export_saved_snapshot(&saved, &backup, "copy").unwrap();
    assert_eq!(verify_snapshot(&backup).unwrap(), copied);
    assert_eq!(copied.vm_id, "copy");
    assert_eq!(fs::read(backup.join(DISK_NAME)).unwrap(), b"then");
    assert_eq!(fs::read(disk).unwrap(), b"now!");
    assert_eq!(verify_snapshot(&saved).unwrap(), original);
}

#[test]
fn export_checks_the_destination_id_again_after_copying() {
    let s = Scratch::new("export-id-changed");
    let (disk, vars) = (s.write("disk", b"d"), s.write("vars", b"v"));
    let backup = s.path("backup");
    let other = s.path("other");
    let previous = create_snapshot(&disk, &vars, &other, "work").unwrap();
    let result = capture(&disk, &vars, &backup, "home", Some("home"), |from, to| {
        if !backup.exists() {
            fs::rename(&other, &backup)?;
        }
        copy_and_sync(from, to)
    });
    assert!(result.unwrap_err().to_string().contains("different VM ID"));
    assert_eq!(verify_snapshot(&backup).unwrap(), previous);
    assert!(!staging_path(&backup).exists());
}

/// A full drive, or Cancel: the partial copy can be tens of gigabytes.
#[test]
fn a_copy_that_stops_leaves_the_old_snapshot_and_no_partial_copy() {
    let scratch = Scratch::new("create-copy-stops");
    let (disk, vars) = (
        scratch.write("disk", b"disk"),
        scratch.write("vars", b"vars"),
    );
    let dest = scratch.path("snapshot");
    let old = create_snapshot(&disk, &vars, &dest, "old").unwrap();
    let full = create_using(&disk, &vars, &dest, "new", |from, to| {
        stream_and_sync(from, to, |_| {
            Err(io::Error::from_raw_os_error(libc::ENOSPC))
        })
    });
    assert!(full
        .unwrap_err()
        .to_string()
        .starts_with("No space left on device"));
    stop_for_test::set(true);
    let stopped = create_using(&disk, &vars, &dest, "new", |from, to| {
        stream_and_sync(from, to, |_| Ok(()))
    });
    stop_for_test::set(false);
    assert!(stopped.is_err());
    assert_eq!(verify_snapshot(&dest).unwrap(), old);
    assert!(!staging_path(&dest).exists());
}

/// The app's next create uses a new name. One still running and what BridgeVM never wrote stay.
#[test]
fn a_stored_create_clears_the_killed_ones_beside_it() {
    let scratch = Scratch::new("create-store");
    let (disk, vars) = (
        scratch.write("disk", b"disk"),
        scratch.write("vars", b"vars"),
    );
    let store = scratch.path("bundle/metadata/snapshots");
    for name in ["killed", "running", "full", "foreign"] {
        put(&store.join(format!("{name}.snapshot")), &[]);
        put(
            &store.join(format!(".{name}.snapshot.staging")),
            &[DISK_NAME],
        );
    }
    put(&store.join("full.snapshot"), &[MANIFEST_NAME]);
    put(&store.join(".foreign.snapshot.staging"), &["notes.txt"]);
    let running = store.join(".running.snapshot.staging").join(DISK_NAME);
    let _running = MediaLease::acquire([running.as_path()]).unwrap();

    let dest = store.join("new.snapshot");
    fs::create_dir(&dest).unwrap();
    let created = create_snapshot(&disk, &vars, &dest, "new").unwrap();
    assert_eq!(verify_snapshot(&dest).unwrap(), created);
    let mut names: Vec<_> = fs::read_dir(&store)
        .unwrap()
        .map(|entry| entry.unwrap().file_name().into_string().unwrap())
        .collect();
    names.sort();
    assert_eq!(
        names,
        [
            ".foreign.snapshot.staging",
            ".running.snapshot.staging",
            "foreign.snapshot",
            "full.snapshot",
            "new.snapshot",
            "running.snapshot"
        ]
    );
}

/// Also under another spelling of its name, on a drive that ignores case.
#[test]
fn a_snapshot_in_use_is_neither_replaced_nor_made_twice() {
    let scratch = Scratch::new("create-in-use");
    let (disk, vars) = (
        scratch.write("disk", b"disk"),
        scratch.write("vars", b"vars"),
    );
    let dest = scratch.path("snapshot");
    let busy = |result: Result<SnapshotManifest, SnapshotError>| match result {
        Err(SnapshotError::Io(error)) => assert_eq!(error.kind(), io::ErrorKind::WouldBlock),
        other => panic!("{other:?}"),
    };
    let (other_disk, other_vars) = (scratch.write("d2", b"2"), scratch.write("v2", b"2"));
    create_using(&disk, &vars, &dest, "first", |from, to| {
        let alias = scratch.path("SNAPSHOT");
        let same = staging_path(&alias).exists();
        for dest in [Some(&dest), same.then_some(&alias)].into_iter().flatten() {
            busy(create_snapshot(&other_disk, &other_vars, dest, "second"));
        }
        copy_and_sync(from, to)
    })
    .unwrap();
    let member = dest.join(DISK_NAME);
    let reader = MediaLease::acquire([member.as_path()]).unwrap();
    busy(create_snapshot(&disk, &vars, &dest, "third"));
    // Its own members as the source: the export would delete what it copies.
    drop(reader);
    busy(create_snapshot(
        &member,
        &dest.join(VARS_NAME),
        &dest,
        "itself",
    ));
    assert_eq!(verify_snapshot(&dest).unwrap().vm_id, "first");
}

#[test]
fn export_data_copies_only_the_data_disk_beside_a_restored_system_pair() {
    let s = Scratch::new("export-data-restored");
    fs::create_dir(s.path("disks")).unwrap();
    fs::create_dir(s.path("metadata")).unwrap();
    let disk = s.write("disks/disk.raw", b"system");
    let vars = s.write("metadata/vars.fd", b"vars");
    let snapshot = s.path("snapshot");
    create_snapshot(&disk, &vars, &snapshot, "vm").unwrap();
    restore_snapshot(&snapshot, &disk, &vars).unwrap();
    let _system = LockedPair::open(&disk, &vars).unwrap();

    let data = s.write("disks/data-1234.raw", b"data\0\xff");
    let dest = s.path("copy");
    export_data_disk(&data, &dest).unwrap();
    fs::write(&data, b"later").unwrap();
    assert_eq!(
        tree(&dest),
        [(dest.join(DISK_NAME), b"data\0\xff".to_vec())]
    );
}

#[test]
fn export_data_stream_keeps_holes_and_a_partial_last_chunk() {
    let s = Scratch::new("export-data-stream");
    let data = s.path("data");
    let file = fs::File::create_new(&data).unwrap();
    // APFS can fill short gaps itself, even when the copier skips the write.
    file.write_all_at(b"tail", 32 << 20).unwrap();
    let dest = s.path("copy");
    let output = fs::File::create_new(&dest).unwrap();
    stream_data_disk(&file, &output).unwrap();
    assert_eq!(sha256_file(&data).unwrap(), sha256_file(&dest).unwrap());
    let copied = output.metadata().unwrap();
    assert!(copied.blocks() * 512 < copied.len());
}

#[test]
fn export_data_respects_the_runtime_lease_and_existing_output() {
    let s = Scratch::new("export-data-busy");
    fs::create_dir(s.path("disks")).unwrap();
    let data = s.write("disks/data-1.raw", b"data");
    let dest = s.path("copy");
    let mut media = crate::media::VirtBootMediaConfig::qemu_defaults();
    media.data_disks.push(data.clone());
    let runtime = managed::runtime::acquire(&mut media).unwrap();
    let result = export_data_disk(&data, &dest);
    assert!(matches!(result, Err(SnapshotError::Io(e)) if e.kind() == io::ErrorKind::WouldBlock));
    assert!(!dest.exists());
    drop(runtime);
    stop_for_test::set(true);
    let stopped = export_data_disk(&data, &dest);
    stop_for_test::set(false);
    assert!(stopped.is_err() && !dest.exists());
    put(&dest, &[DISK_NAME]);
    assert!(export_data_disk(&data, &dest).is_err());
    assert_eq!(fs::read(dest.join(DISK_NAME)).unwrap(), b"left");
}

#[test]
fn export_data_refuses_non_members_and_links() {
    let s = Scratch::new("export-data-members");
    fs::create_dir(s.path("disks")).unwrap();
    let dest = s.path("copy");
    let link = s.path("disks/data-2.raw");
    std::os::unix::fs::symlink(s.write("disks/data-1.raw", b"data"), &link).unwrap();
    assert!(export_data_disk(&link, &dest).is_err());
    for name in [
        "data-1.raw",
        "disks/disk.raw",
        "disks/data-12345.raw",
        "disks/data-x.raw",
    ] {
        assert!(export_data_disk(&s.write(name, b"other"), &dest).is_err());
    }
    assert!(!dest.exists());
}

#[test]
fn disk_only_import_selects_restored_pair_and_refuses_owner() {
    let root = std::env::temp_dir().join(format!("import-disk-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let disk = root.join("disk.raw");
    let vars = root.join("vars.fd");
    fs::write(&disk, b"old").unwrap();
    fs::write(&vars, b"vars-old").unwrap();
    let snapshot = root.join("snapshot");
    create_snapshot(&disk, &vars, &snapshot, "test").unwrap();
    fs::write(&disk, b"new").unwrap();
    restore_snapshot(&snapshot, &disk, &vars).unwrap();
    let dest = root.join("import");
    assert!(import_disk(&disk, &dest).unwrap());
    assert_eq!(fs::read(dest.join("disk.raw")).unwrap(), b"old");
    assert_eq!(fs::read(dest.join("vars.fd")).unwrap(), b"vars-old");
    assert_eq!(fs::read(&disk).unwrap(), b"new");
    let owner = LockedPair::open(&disk, &vars).unwrap();
    assert!(import_disk(&disk, &root.join("blocked")).is_err());
    assert!(!root.join("blocked").exists());
    drop(owner);
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn unmanaged_disk_copy_takes_native_disk_lease() {
    let root = std::env::temp_dir().join(format!("import-raw-{}", std::process::id()));
    fs::create_dir(&root).unwrap();
    let disk = root.join("disk.raw");
    fs::write(&disk, b"raw").unwrap();
    let owner = MediaLease::acquire([disk.as_path()]).unwrap();
    assert!(import_disk(&disk, &root.join("blocked")).is_err());
    drop(owner);
    let dest = root.join("import");
    assert!(!import_disk(&disk, &dest).unwrap());
    assert_eq!(fs::read(dest.join("disk.raw")).unwrap(), b"raw");
    assert!(!dest.join("vars.fd").exists());
    fs::remove_dir_all(root).unwrap();
}

#[test]
fn managed_pair_kept_in_a_directory_named_metadata_is_one_binding() {
    // Both places searched for the vars file are this one directory when it is named
    // "metadata"; the single pair must not be reported as ambiguous.
    let root = std::env::temp_dir().join(format!("import-metadata-{}", std::process::id()));
    let metadata = root.join("metadata");
    fs::create_dir_all(&metadata).unwrap();
    let disk = metadata.join("disk.raw");
    let vars = metadata.join("vars.fd");
    fs::write(&disk, b"old").unwrap();
    fs::write(&vars, b"vars-old").unwrap();
    let snapshot = root.join("snapshot");
    create_snapshot(&disk, &vars, &snapshot, "test").unwrap();
    fs::write(&disk, b"new").unwrap();
    restore_snapshot(&snapshot, &disk, &vars).unwrap();
    let dest = root.join("import");
    let imported = import_disk(&disk, &dest).map_err(|e| e.to_string());
    assert_eq!(
        imported,
        Ok(true),
        "one managed pair must import with its vars"
    );
    assert_eq!(fs::read(dest.join("disk.raw")).unwrap(), b"old");
    assert_eq!(fs::read(dest.join("vars.fd")).unwrap(), b"vars-old");
    fs::remove_dir_all(root).unwrap();
}

/// The disk and firmware can each copy cleanly but belong to different moments.
#[test]
fn importing_a_pair_rejects_new_boot_settings_between_the_two_copies() {
    let s = Scratch::new("import-pair-changed");
    let disk = s.write("disk", b"original disk");
    let vars = s.write("vars", b"old");
    let dest = s.path("import");
    let replacement = s.write("replacement", b"new");
    // A VM can replace the vars file on shutdown, keeping both length and timestamp.
    let modified = fs::metadata(&vars).unwrap().modified().unwrap();
    fs::File::open(&replacement)
        .unwrap()
        .set_modified(modified)
        .unwrap();
    let result = create_using(&disk, &vars, &dest, IMPORT_ID, |from, to| {
        let bytes = copy_import(from, to)?;
        if to.ends_with(DISK_NAME) {
            fs::rename(&replacement, &vars)?;
        }
        Ok(bytes)
    });
    assert_eq!(result.unwrap_err().to_string(), SOURCE_CHANGED);
    assert!(!dest.exists() && !staging_path(&dest).exists());
    assert_eq!(fs::read(&vars).unwrap(), b"new");
    create_snapshot(&disk, &vars, &dest, IMPORT_ID).unwrap();
    assert_eq!(fs::read(dest.join(VARS_NAME)).unwrap(), b"new");
}

/// A RAW disk on another drive is streamed. Its VM, started in another app during the copy, left
/// an import that mixed old and new blocks.
#[test]
fn an_import_streamed_from_a_source_that_changes_leaves_nothing() {
    let s = Scratch::new("import-source-changed");
    let (disk, vars) = (
        s.write("disk", &vec![7; 2 * COPY_CHUNK]),
        s.write("vars", b"vars"),
    );
    let write = |file: &Path| {
        let file = fs::OpenOptions::new().write(true).open(file).unwrap();
        file.write_all_at(b"new", 0).unwrap();
    };
    let copy = |from: &Path, to: &Path| {
        stream_import(from, to, |_| {
            write(&disk);
            Ok(())
        })
    };
    let dest = s.path("import");
    let before = fs::read_dir(&s.0).unwrap().count();
    let alone = import_using(&disk, &dest, copy).unwrap_err();
    assert_eq!(alone.to_string(), SOURCE_CHANGED);
    let paired = create_using(&disk, &vars, &dest, IMPORT_ID, copy).unwrap_err();
    assert_eq!(paired.to_string(), SOURCE_CHANGED);
    assert_eq!(fs::read_dir(&s.0).unwrap().count(), before);

    // Snapshots do not read a disk another app owns, and keep their copy.
    let snapshot = |from: &Path, to: &Path| {
        stream_and_sync(from, to, |_| {
            write(&disk);
            Ok(())
        })
    };
    create_using(&disk, &vars, &s.path("snapshot"), "vm", snapshot).unwrap();

    let read = |from: &Path, to: &Path| {
        stream_import(from, to, |_| {
            let times = fs::FileTimes::new().set_accessed(std::time::SystemTime::now());
            fs::File::open(from)?.set_times(times)
        })
    };
    assert!(!import_using(&disk, &dest, read).unwrap());
    assert_eq!(
        fs::read(dest.join(DISK_NAME)).unwrap(),
        fs::read(&disk).unwrap()
    );
}

mod runtime_exclusion {
    //! Powered-off create/restore versus the owned runtime's image writer leases.
    use super::*;
    use crate::media::lock::{MediaLease, MediaLockError};
    use crate::snapshot_pair::selected::selected_size;
    use crate::snapshot_pair::{powered_off, writer_refusal};

    const IN_USE: &str = "media is in use by a running VM";

    /// What a runtime's `prepare` would be told for `image` right now.
    fn runtime_refusal(image: &Path) -> Option<String> {
        match MediaLease::acquire(image, "hvf-runner test runtime") {
            Ok(_) => None,
            Err(MediaLockError::Held { holder, .. }) => Some(holder),
            Err(error) => panic!("unexpected lease error: {error}"),
        }
    }

    /// A runtime that ran on `image` before leaves its (unlocked) lease file.
    fn ran_before(image: &Path) {
        drop(MediaLease::acquire(image, "earlier runtime").unwrap());
    }

    fn refused(result: Result<SnapshotManifest, SnapshotError>, holder: &str) {
        match result {
            Err(SnapshotError::Io(error)) => {
                let message = error.to_string();
                assert_eq!(error.kind(), io::ErrorKind::WouldBlock, "{message}");
                assert!(
                    message.contains(IN_USE) && message.contains(holder),
                    "{message}"
                );
            }
            other => panic!("powered-off operation admitted under a runtime: {other:?}"),
        }
    }

    #[test]
    fn either_runtime_writer_lease_refuses_create_and_restore_before_any_change() {
        let scratch = Scratch::new("runtime-exclusion-refusal");
        let disk = scratch.write("disk", b"before-disk");
        let vars = scratch.write("vars", b"before-vars");
        let snapshot = scratch.path("snapshot");
        create_snapshot(&disk, &vars, &snapshot, "vm").unwrap();
        fs::write(&disk, b"later-disk").unwrap();
        for image in [&disk, &vars] {
            let runtime = MediaLease::acquire(image, "hvf-runner held").unwrap();
            let output = scratch.path("output");
            refused(
                create_snapshot(&disk, &vars, &output, "vm"),
                "hvf-runner held",
            );
            assert!(!output.exists() && !scratch.path(".output.staging").exists());
            let size = selected_size(&disk, &vars).expect_err("create sizing admitted");
            assert!(size.to_string().contains(IN_USE), "{size}");
            refused(restore_snapshot(&snapshot, &disk, &vars), "hvf-runner held");
            refused(
                restore_saving(&snapshot, &disk, &vars, &output, "vm"),
                "hvf-runner held",
            );
            let (selected, _) = managed::LockedPair::open(&disk, &vars)
                .unwrap()
                .paths()
                .unwrap();
            assert_eq!(fs::read(selected).unwrap(), b"later-disk");
            drop(runtime);
        }
        restore_snapshot(&snapshot, &disk, &vars).unwrap();
    }

    #[test]
    fn a_runtime_cannot_be_prepared_while_a_powered_off_create_runs() {
        let scratch = Scratch::new("runtime-exclusion-create");
        let disk = scratch.write("disk", b"disk");
        let vars = scratch.write("vars", b"vars");
        ran_before(&disk);
        ran_before(&vars);
        let mut during = Vec::new();
        create_using(&disk, &vars, &scratch.path("snap"), "vm", |from, to| {
            during = vec![runtime_refusal(&disk), runtime_refusal(&vars)];
            copy_and_sync(from, to)
        })
        .unwrap();
        assert_eq!(during.len(), 2);
        for holder in during {
            let holder = holder.expect("runtime admitted during a powered-off create");
            assert!(
                holder.starts_with("powered-off snapshot create (pid"),
                "{holder}"
            );
        }
        assert_eq!(
            (runtime_refusal(&disk), runtime_refusal(&vars)),
            (None, None)
        );
    }

    #[test]
    fn a_runtime_cannot_be_prepared_while_a_powered_off_restore_owns_the_pair() {
        let scratch = Scratch::new("runtime-exclusion-restore");
        let disk = scratch.write("disk", b"disk");
        let vars = scratch.write("vars", b"vars");
        let snapshot = scratch.path("snap");
        create_snapshot(&disk, &vars, &snapshot, "vm").unwrap();
        ran_before(&disk);
        ran_before(&vars);
        let mut owner = powered_off(&disk, &vars, "restore").unwrap();
        for image in [&disk, &vars] {
            let holder = runtime_refusal(image).expect("runtime admitted during a restore");
            assert!(
                holder.starts_with("powered-off snapshot restore (pid"),
                "{holder}"
            );
        }
        owner.pair.restore(&snapshot).unwrap();
        drop(owner);
        assert_eq!(
            (runtime_refusal(&disk), runtime_refusal(&vars)),
            (None, None)
        );
    }

    #[test]
    fn never_run_media_gets_no_lease_file_and_a_generation_still_cannot_start() {
        let scratch = Scratch::new("runtime-exclusion-never-run");
        let disk = scratch.write("disk", b"disk");
        let vars = scratch.write("vars", b"vars");
        let mut generation = None;
        create_using(&disk, &vars, &scratch.path("snap"), "vm", |from, to| {
            generation = Some(managed::LockedPair::open(&disk, &vars).map(|_| ()));
            copy_and_sync(from, to)
        })
        .unwrap();
        let refusal = generation
            .unwrap()
            .expect_err("a generation opened a pair being copied");
        assert_eq!(refusal.kind(), io::ErrorKind::WouldBlock);
        let snapshot = scratch.path("snap");
        restore_snapshot(&snapshot, &disk, &vars).unwrap();
        for entry in fs::read_dir(&scratch.0).unwrap() {
            let name = entry.unwrap().file_name();
            assert!(
                !name.to_string_lossy().ends_with(".bridgevm-writer.lock"),
                "{name:?}"
            );
        }
    }

    #[test]
    fn read_only_volume_lease_errors_are_not_refusals_but_other_errors_are() {
        let io_error = |errno| MediaLockError::Io {
            path: "/ro/disk.raw.bridgevm-writer.lock".into(),
            source: io::Error::from_raw_os_error(errno),
        };
        assert!(matches!(writer_refusal(io_error(libc::EROFS)), Ok(None)));
        let denied = writer_refusal(io_error(libc::EACCES)).unwrap_err();
        assert_eq!(denied.kind(), io::ErrorKind::PermissionDenied);
        let held = MediaLockError::Held {
            path: "/m/disk.raw".into(),
            holder: "hvf-runner".into(),
        };
        let held = writer_refusal(held).unwrap_err();
        assert_eq!(held.kind(), io::ErrorKind::WouldBlock);
        assert!(held.to_string().contains(IN_USE), "{held}");
    }
}
