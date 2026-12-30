use super::files::COPY_CHUNK;
use super::*;

/// A scratch directory that removes itself.
pub(super) struct Scratch(pub(super) PathBuf);

impl Scratch {
    pub(super) fn new(tag: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("bv-snap-{}-{}", tag, std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("scratch dir");
        Self(dir)
    }
    pub(super) fn path(&self, name: &str) -> PathBuf {
        self.0.join(name)
    }
    pub(super) fn write(&self, name: &str, bytes: &[u8]) -> PathBuf {
        let p = self.path(name);
        fs::write(&p, bytes).expect("write");
        p
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

#[test]
fn a_snapshot_records_the_hash_of_both_files() {
    let s = Scratch::new("hashes");
    let disk = s.write("disk-src", b"disk contents");
    let vars = s.write("vars-src", b"vars contents");
    let m = create_snapshot(&disk, &vars, &s.path("snap"), "vm-1").expect("create");

    assert_eq!(m.disk_bytes, 13);
    assert_eq!(m.vars_bytes, 13);
    assert_eq!(m.disk_sha256.len(), 64);
    assert_ne!(m.disk_sha256, m.vars_sha256);
    assert_eq!(m.vm_id, "vm-1");
    assert_eq!(m.format_version, SNAPSHOT_FORMAT_VERSION);
}

#[test]
fn verify_accepts_a_snapshot_it_just_created() {
    let s = Scratch::new("verify-ok");
    let disk = s.write("disk-src", b"alpha");
    let vars = s.write("vars-src", b"beta");
    let created = create_snapshot(&disk, &vars, &s.path("snap"), "vm").unwrap();
    let verified = verify_snapshot(&s.path("snap")).expect("verify");
    assert_eq!(created, verified);
}

#[test]
fn restore_puts_back_exactly_what_was_captured() {
    let s = Scratch::new("restore");
    let disk = s.write("disk", b"original disk");
    let vars = s.write("vars", b"original vars");
    create_snapshot(&disk, &vars, &s.path("snap"), "vm").unwrap();
    fs::write(&disk, b"changed since").unwrap();
    fs::write(&vars, b"also changed").unwrap();
    restore_snapshot(&s.path("snap"), &disk, &vars).expect("restore");
    let pair = managed::LockedPair::open(&disk, &vars).unwrap();
    let (disk, vars) = pair.paths().unwrap();
    assert_eq!(fs::read(&disk).unwrap(), b"original disk");
    assert_eq!(fs::read(&vars).unwrap(), b"original vars");
}

#[test]
fn restore_refuses_a_tampered_snapshot_without_touching_the_live_pair() {
    let s = Scratch::new("restore-guard");
    let disk = s.write("disk", b"live disk");
    let vars = s.write("vars", b"live vars");
    create_snapshot(&disk, &vars, &s.path("snap"), "vm").unwrap();
    fs::write(s.path("snap").join(VARS_NAME), b"tampered").unwrap();

    assert!(restore_snapshot(&s.path("snap"), &disk, &vars).is_err());
    // This is the point of verifying first: the user still has what they had.
    assert_eq!(fs::read(&disk).unwrap(), b"live disk");
    assert_eq!(fs::read(&vars).unwrap(), b"live vars");
}

#[test]
fn a_snapshot_missing_a_member_reads_as_damaged() {
    let s = Scratch::new("restore-missing");
    let disk = s.write("disk", b"live disk");
    let vars = s.write("vars", b"live vars");
    create_snapshot(&disk, &vars, &s.path("snap"), "vm").unwrap();
    fs::remove_file(s.path("snap").join(DISK_NAME)).unwrap();

    let err = restore_snapshot(&s.path("snap"), &disk, &vars).unwrap_err();
    // The app reads this prefix as a damaged snapshot instead of offering a retry.
    assert_eq!(
        err.to_string(),
        "unusable snapshot manifest: disk.raw is missing"
    );
    assert_eq!(fs::read(&disk).unwrap(), b"live disk");
}

fn share_state(vars: &Path, suffix: &str) -> PathBuf {
    let mut path = vars.as_os_str().to_owned();
    path.push(suffix);
    PathBuf::from(path)
}

#[test]
fn restore_removes_the_share_state_beside_the_vars() {
    let s = Scratch::new("restore-share-state");
    let disk = s.write("disk", b"original disk");
    let vars = s.write("vars", b"original vars");
    create_snapshot(&disk, &vars, &s.path("snap"), "vm").unwrap();
    for suffix in SHARE_STATE_SUFFIXES {
        fs::write(share_state(&vars, suffix), b"synced since the snapshot").unwrap();
    }
    restore_snapshot(&s.path("snap"), &disk, &vars).expect("restore");
    for suffix in SHARE_STATE_SUFFIXES {
        assert!(
            !share_state(&vars, suffix).exists(),
            "{suffix} outlived the restore"
        );
    }
}

#[test]
fn a_share_state_that_cannot_be_removed_fails_the_restore_before_the_pair_changes() {
    let s = Scratch::new("restore-share-state-stuck");
    let disk = s.write("disk", b"original disk");
    let vars = s.write("vars", b"original vars");
    create_snapshot(&disk, &vars, &s.path("snap"), "vm").unwrap();
    fs::write(&disk, b"changed since").unwrap();
    fs::write(&vars, b"also changed").unwrap();
    fs::create_dir(share_state(&vars, SHARE_STATE_SUFFIXES[1])).unwrap();

    assert!(restore_snapshot(&s.path("snap"), &disk, &vars).is_err());
    let pair = managed::LockedPair::open(&disk, &vars).unwrap();
    let (disk, vars) = pair.paths().unwrap();
    assert_eq!(fs::read(&disk).unwrap(), b"changed since");
    assert_eq!(fs::read(&vars).unwrap(), b"also changed");
}

#[test]
fn a_snapshot_directory_without_a_manifest_is_not_mistaken_for_one() {
    let s = Scratch::new("no-manifest");
    let dir = s.path("snap");
    fs::create_dir_all(&dir).unwrap();
    fs::write(dir.join(DISK_NAME), b"d").unwrap();
    fs::write(dir.join(VARS_NAME), b"v").unwrap();

    assert!(matches!(
        verify_snapshot(&dir),
        Err(SnapshotError::BadManifest(_))
    ));
}

#[test]
fn a_manifest_from_a_future_format_is_refused_rather_than_guessed_at() {
    let s = Scratch::new("future");
    let dir = s.path("snap");
    fs::create_dir_all(&dir).unwrap();
    let future = SnapshotManifest {
        format_version: SNAPSHOT_FORMAT_VERSION + 1,
        vm_id: "vm".into(),
        disk_bytes: 1,
        disk_sha256: "00".into(),
        vars_bytes: 1,
        vars_sha256: "00".into(),
    };
    fs::write(dir.join(MANIFEST_NAME), future.to_json()).unwrap();

    match verify_snapshot(&dir) {
        Err(SnapshotError::BadManifest(why)) => assert!(why.contains("format version")),
        other => panic!("expected a version refusal, got {other:?}"),
    }
}

// Snapshot copy independence and refusal cleanup.

#[test]
fn a_clone_reproduces_the_bytes_and_an_independent_write_does_not_disturb_it() {
    // Copy-on-write is only safe here because the clone stops sharing the
    // moment either side is written. If it did not, restoring a snapshot and
    // then booting the VM would rewrite the snapshot too.
    let s = Scratch::new("clone");
    let src = s.write("src", b"original bytes");
    let dst = s.path("dst");
    if files::clone_file(&src, &dst).is_none() {
        return; // not APFS; the copy path covers this case
    }
    assert_eq!(fs::read(&dst).unwrap(), b"original bytes");
    fs::write(&dst, b"rewritten!!!!!").unwrap();
    assert_eq!(fs::read(&src).unwrap(), b"original bytes");
}

#[test]
fn cloning_refuses_rather_than_overwriting_an_existing_file() {
    let s = Scratch::new("clone-exists");
    let src = s.write("src", b"source");
    let dst = s.write("dst", b"must survive");
    assert!(files::clone_file(&src, &dst).is_none());
    assert_eq!(fs::read(&dst).unwrap(), b"must survive");
}

#[test]
fn incorrect_declared_sizes_do_not_verify_or_replace_the_live_pair() {
    for (field, bytes) in [
        ("disk_bytes", 0),
        ("disk_bytes", 99),
        ("vars_bytes", 0),
        ("vars_bytes", 99),
    ] {
        let s = Scratch::new(&format!("declared-{field}-{bytes}"));
        let disk = s.write("disk", b"disk");
        let vars = s.write("vars", b"vars");
        let snapshot = s.path("snapshot");
        let manifest = create_snapshot(&disk, &vars, &snapshot, "vm").unwrap();
        let changed = manifest
            .to_json()
            .replace(&format!("\"{field}\": 4"), &format!("\"{field}\": {bytes}"));
        assert_ne!(changed, manifest.to_json());
        fs::write(snapshot.join(MANIFEST_NAME), changed).unwrap();
        fs::write(&disk, b"live disk").unwrap();
        fs::write(&vars, b"live vars").unwrap();

        assert!(
            matches!(
                verify_snapshot(&snapshot),
                Err(SnapshotError::BadManifest(_))
            ),
            "{field}={bytes} was accepted"
        );
        assert!(matches!(
            restore_snapshot(&snapshot, &disk, &vars),
            Err(SnapshotError::BadManifest(_))
        ));
        let pair = managed::LockedPair::open(&disk, &vars).unwrap();
        assert_eq!(
            pair.paths().unwrap(),
            (disk.canonicalize().unwrap(), vars.canonicalize().unwrap())
        );
        assert_eq!(fs::read(disk).unwrap(), b"live disk");
        assert_eq!(fs::read(vars).unwrap(), b"live vars");
    }
}

/// Import, export and restore stream across volumes, where no clone is possible. That copy
/// wrote every zero, so a 256 GiB disk holding 40 GB of data took 256 GiB on the other drive.
#[test]
fn streaming_a_sparse_disk_does_not_expand_each_small_write_to_a_whole_buffer() {
    use std::os::unix::fs::{FileExt, MetadataExt};
    let s = Scratch::new("scattered");
    let src = s.path("disk");
    let file = fs::File::create(&src).unwrap();
    let chunk = COPY_CHUNK as u64;
    // APFS can fill gaps of 16 MiB or less on sync, even in the source.
    // Compare two synced files with the same spacing as the cross-drive test.
    let spacing = 24 * 1024 * 1024;
    file.set_len(6 * spacing + 39).unwrap();
    for i in 0..6 {
        file.write_all_at(b"saved", i * spacing + 1_234).unwrap();
    }
    file.sync_all().unwrap();
    let saved = file.metadata().unwrap();
    let dst = s.path("copy");
    files::stream_import(&src, &dst, |_| Ok(())).unwrap();
    let copied = fs::metadata(&dst).unwrap();
    assert_eq!(saved.len(), copied.len());
    assert_eq!(saved.modified().unwrap(), copied.modified().unwrap());
    assert_eq!(
        files::sha256_file(&dst).unwrap(),
        files::sha256_file(&src).unwrap()
    );
    if saved.blocks() * 512 < chunk {
        assert!(
            copied.blocks() * 512 < chunk,
            "each short run became a full copy buffer"
        );
    }
}

#[test]
fn a_streamed_copy_keeps_zero_chunks_as_holes_and_the_same_bytes() {
    use std::os::unix::fs::{FileExt, MetadataExt};
    let s = Scratch::new("sparse-stream");
    let chunk = COPY_CHUNK as u64;
    let logical = 24 * chunk;
    let src = s.path("src");
    let file = fs::File::create(&src).unwrap();
    file.set_len(logical).unwrap();
    // Data in chunk 0, across the boundary of chunks 9 and 10, and in chunk 19; the last
    // chunks are a trailing hole. The gaps are 32 MiB: APFS fills a gap shorter than
    // 16 MiB before a write with zeros itself (measured on macOS 27).
    for offset in [0, 10 * chunk - 2, 19 * chunk + 12345] {
        file.write_all_at(b"data", offset).unwrap();
    }
    drop(file);

    let dst = s.path("dst");
    assert_eq!(
        files::stream_and_sync(&src, &dst, |_| Ok(())).unwrap(),
        logical
    );
    let copied = fs::metadata(&dst).unwrap();
    assert_eq!(copied.len(), logical, "the trailing hole lost the size");
    assert_eq!(
        files::sha256_file(&dst).unwrap(),
        files::sha256_file(&src).unwrap()
    );
    let allocated = copied.blocks() * 512;
    assert!(
        allocated <= 4 * chunk + 1024 * 1024,
        "the copy allocated {allocated} bytes for 4 data chunks of a {logical}-byte disk"
    );
}

#[test]
fn copy_out_of_space_has_one_plain_sentence() {
    let error = SnapshotError::from(std::io::Error::from_raw_os_error(libc::ENOSPC));
    assert_eq!(
        error.to_string(),
        "No space left on device. Free space on the destination volume and try again."
    );
}
