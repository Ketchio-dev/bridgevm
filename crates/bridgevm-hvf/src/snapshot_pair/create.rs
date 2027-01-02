//! Create a snapshot from the pair the VM boots.
//!
//! The copy is made in `.NAME.staging` beside the destination, then renamed into place whole. An
//! interrupted create leaves only that staging, which the next one clears.

use super::files::{
    copy_and_sync, copy_import, open_regular, sha256_file, stop_requested, SourceState,
    SOURCE_CHANGED,
};
use super::{
    managed, powered_off, publish, read_manifest, staging_path, sync_dir, write_file_atomically,
    writer_lease, SnapshotError, SnapshotManifest, DISK_NAME, MANIFEST_NAME,
    SNAPSHOT_FORMAT_VERSION, VARS_NAME,
};
use crate::media_lease::MediaLease;
use std::fs;
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

/// The VM ID the app and `import_disk` give a pair captured for an import.
const IMPORT_ID: &str = "import";

/// Capture `disk` and `vars` into `dest` as one atomic pair.
///
/// A running VM's writer leases refuse the capture: between guest generations
/// nothing else shows that it owns the media.
pub fn create_snapshot(
    disk: &Path,
    vars: &Path,
    dest: &Path,
    vm_id: &str,
) -> Result<SnapshotManifest, SnapshotError> {
    if vm_id == IMPORT_ID {
        return create_using(disk, vars, dest, vm_id, copy_import);
    }
    create_using(disk, vars, dest, vm_id, copy_and_sync)
}

/// Save the pair that would boot now, then restore without releasing its writer or pair leases.
/// The app reserves a new, empty sibling of the snapshot it selected.
pub fn restore_saving(
    source: &Path,
    disk: &Path,
    vars: &Path,
    dest: &Path,
    vm_id: &str,
) -> Result<SnapshotManifest, SnapshotError> {
    let mut owner = powered_off(disk, vars, "restore")?;
    let (disk, vars) = owner.pair.paths()?;
    let source = fs::canonicalize(source)?;
    let source = source.as_path();
    let pair = &mut owner.pair;
    // Give the save first use of the drive. Once both members are copied,
    // check the other disk in parallel. A verified restore still needs the
    // saved pair's durable publication before it can become current.
    let (saved, restored) = std::thread::scope(|scope| {
        let (publish, wait) = std::sync::mpsc::channel();
        let mut job = None;
        let saved = save_reserved(source, dest, |staging| {
            let sizes = copy_members([&disk, &vars], staging, copy_and_sync)?;
            job = std::thread::Builder::new()
                .spawn_scoped(scope, move || {
                    pair.restore_after(source, copy_and_sync, Some(wait))
                })
                .ok();
            seal(staging, sizes, vm_id)
        });
        if saved.is_ok() {
            let _ = publish.send(());
        }
        drop(publish); // A failed save wakes the other thread to discard its staging.
        (
            saved,
            job.map(|handle| handle.join().expect("restore worker")),
        )
    });
    saved?;
    match restored {
        Some(result) => result,
        None => {
            // No worker available: keep the serial path.
            stop_requested()?;
            owner.pair.restore(source)
        }
    }
}

fn save_reserved(
    source: &Path,
    dest: &Path,
    stage: impl FnOnce(&Path) -> Result<SnapshotManifest, SnapshotError>,
) -> Result<(), SnapshotError> {
    let mut directory = fs::File::options();
    directory
        .read(true)
        .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW);
    let same_directory = |path: &Path, opened: &fs::File| -> io::Result<bool> {
        let before = opened.metadata()?;
        let now = fs::symlink_metadata(path)?;
        Ok((before.dev(), before.ino()) == (now.dev(), now.ino()))
    };
    let reserved = directory.open(dest)?;
    let dest = fs::canonicalize(dest)?;
    let parent = dest
        .parent()
        .filter(|dir| dir.ends_with("metadata/snapshots") && source.parent() == Some(*dir))
        .ok_or_else(|| {
            io::Error::other("Save beside the selected snapshot in metadata/snapshots.")
        })?;
    if same_directory(source, &reserved)? || fs::read_dir(&dest)?.next().is_some() {
        return Err(io::Error::other("Save Current requires a new, empty snapshot folder.").into());
    }

    // Never reuse staging. Only clean it up once we own its members, and while it is still ours.
    let staging = staging_path(&dest);
    let mut lease = MediaLease::acquire([])?;
    own_members(&mut lease, &dest)?;
    fs::create_dir(&staging)?;
    let scratch = directory.open(&staging)?;
    own_members(&mut lease, &staging)?;
    let result = stage(&staging).and_then(|_| {
        scratch.sync_all()?;
        if !same_directory(&staging, &scratch)? || !same_directory(&dest, &reserved)? {
            return Err(io::Error::other("The snapshot folder changed. Try again.").into());
        }
        // Plain rename refuses a nonempty destination; publish() would swap it out instead.
        fs::rename(&staging, &dest)?;
        Ok(())
    });
    if result.is_err() && same_directory(&staging, &scratch).unwrap_or(false) {
        let _ = clear(&staging).and_then(|()| fs::remove_dir(&staging));
    }
    result?;
    Ok(sync_dir(parent)?)
}

/// A user-selected backup folder can be reused for that VM ID, not for another one.
pub fn export_snapshot(
    disk: &Path,
    vars: &Path,
    dest: &Path,
    vm_id: &str,
) -> Result<SnapshotManifest, SnapshotError> {
    capture(disk, vars, dest, vm_id, Some(vm_id), copy_and_sync)
}

/// `copy` stages one file; tests stop it partway.
fn create_using(
    disk: &Path,
    vars: &Path,
    dest: &Path,
    vm_id: &str,
    copy: impl FnMut(&Path, &Path) -> io::Result<u64>,
) -> Result<SnapshotManifest, SnapshotError> {
    capture(disk, vars, dest, vm_id, None, copy)
}

fn capture(
    disk: &Path,
    vars: &Path,
    dest: &Path,
    vm_id: &str,
    replacing: Option<&str>,
    copy: impl FnMut(&Path, &Path) -> io::Result<u64>,
) -> Result<SnapshotManifest, SnapshotError> {
    // Refused before anything is written, also while a runtime owns the media.
    let owner = powered_off(disk, vars, "create")?;
    let (disk, vars) = owner.pair.paths()?;
    write_snapshot(dest, replacing, |staging| {
        // An external VM can also swap its firmware file between two individually clean copies.
        // Observe both selected names, including inode changes, across the whole capture.
        let state = || -> io::Result<_> { Ok((SourceState::at(&disk)?, SourceState::at(&vars)?)) };
        let before = (replacing.is_none() && vm_id == IMPORT_ID)
            .then(state)
            .transpose()?;
        let manifest = fill([&disk, &vars], staging, vm_id, copy)?;
        if let Some(before) = before {
            if state().ok() != Some(before) {
                return Err(io::Error::other(SOURCE_CHANGED).into());
            }
        }
        Ok(manifest)
    })
}

/// Export the disk and boot variables of a saved snapshot, not the VM's active pair.
/// Duplicates inherit snapshots, so the export belongs to the current VM even if
/// the source manifest names its original VM. Check both staged members before publication.
pub fn export_saved_snapshot(
    source: &Path,
    dest: &Path,
    vm_id: &str,
) -> Result<SnapshotManifest, SnapshotError> {
    let disk = source.join(DISK_NAME);
    let vars = source.join(VARS_NAME);
    let _source = MediaLease::acquire([disk.as_path(), vars.as_path()])?;
    let original = super::inspect_snapshot(source, false)?;
    write_snapshot(dest, Some(vm_id), |staging| {
        let copy_member = if vm_id == IMPORT_ID {
            copy_import
        } else {
            copy_and_sync
        };
        let copy = fill([&disk, &vars], staging, vm_id, copy_member)?;
        if copy.disk_bytes != original.disk_bytes || copy.disk_sha256 != original.disk_sha256 {
            return Err(SnapshotError::HashMismatch {
                file: DISK_NAME.into(),
            });
        }
        if copy.vars_bytes != original.vars_bytes || copy.vars_sha256 != original.vars_sha256 {
            return Err(SnapshotError::HashMismatch {
                file: VARS_NAME.into(),
            });
        }
        Ok(copy)
    })
}

fn write_snapshot(
    dest: &Path,
    replacing: Option<&str>,
    stage: impl FnOnce(&Path) -> Result<SnapshotManifest, SnapshotError>,
) -> Result<SnapshotManifest, SnapshotError> {
    let name = dest
        .file_name()
        .ok_or_else(|| io::Error::other("snapshot destination needs a directory name"))?;
    let parent = dest.parent().filter(|path| !path.as_os_str().is_empty());
    let parent = parent.unwrap_or(Path::new("."));
    fs::create_dir_all(parent)?;
    let parent = fs::canonicalize(parent)?;
    let dest = parent.join(name);
    admit_destination(&dest, replacing)?;

    // The media in both directories is owned while they change: another VM may be reading an
    // older export, and another create of this destination stops here.
    let staging = staging_path(&dest);
    let mut lease = MediaLease::acquire([])?;
    if dest.exists() {
        own_members(&mut lease, &dest)?;
    }
    match fs::create_dir(&staging) {
        Err(error) if error.kind() != io::ErrorKind::AlreadyExists => return Err(error.into()),
        _ => own_members(&mut lease, &staging)?,
    }
    // An export to `.backup.staging` is a valid backup in its own right. A later export
    // to `backup` must not clear it as an interrupted copy, even for the same VM.
    if replacing.is_some() && staging.join(MANIFEST_NAME).try_exists()? {
        return Err(io::Error::new(
            io::ErrorKind::AlreadyExists,
            "The temporary folder for this export already holds a backup. Choose a different output name.",
        ).into());
    }
    clear(&staging)?;
    if replacing.is_none() && parent.ends_with("metadata/snapshots") {
        clear_interrupted(&parent, &staging);
    }
    let result = stage(&staging).and_then(|manifest| {
        // Again: the copy can take minutes, and what is there now is deleted.
        admit_destination(&dest, replacing)?;
        publish(&staging, &dest)?;
        Ok(manifest)
    });
    if result.is_ok() {
        sync_dir(&parent)?;
    }
    // This attempt's copy after a failure, or the snapshot it replaced.
    if staging.exists() {
        let _ = clear(&staging).and_then(|()| fs::remove_dir(&staging));
    }
    result
}

fn fill(
    pair: [&Path; 2],
    staging: &Path,
    vm_id: &str,
    copy: impl FnMut(&Path, &Path) -> io::Result<u64>,
) -> Result<SnapshotManifest, SnapshotError> {
    seal(staging, copy_members(pair, staging, copy)?, vm_id)
}

fn copy_members(
    [disk, vars]: [&Path; 2],
    staging: &Path,
    mut copy: impl FnMut(&Path, &Path) -> io::Result<u64>,
) -> io::Result<[u64; 2]> {
    Ok([
        copy(disk, &staging.join(DISK_NAME))?,
        copy(vars, &staging.join(VARS_NAME))?,
    ])
}

fn seal(
    staging: &Path,
    [disk_bytes, vars_bytes]: [u64; 2],
    vm_id: &str,
) -> Result<SnapshotManifest, SnapshotError> {
    let manifest = SnapshotManifest {
        format_version: SNAPSHOT_FORMAT_VERSION,
        vm_id: vm_id.to_string(),
        disk_bytes,
        vars_bytes,
        disk_sha256: sha256_file(&staging.join(DISK_NAME))?,
        vars_sha256: sha256_file(&staging.join(VARS_NAME))?,
    };
    write_file_atomically(&staging.join(MANIFEST_NAME), manifest.to_json().as_bytes())?;
    Ok(manifest)
}

fn own_members(lease: &mut MediaLease, directory: &Path) -> io::Result<()> {
    lease.extend([
        directory.join(DISK_NAME).as_path(),
        directory.join(VARS_NAME).as_path(),
    ])
}

/// The user chooses where an export goes, and what is there is deleted: only an earlier snapshot
/// or an empty folder is replaced. A snapshot whose bytes went bad is, too.
fn admit_destination(destination: &Path, replacing: Option<&str>) -> io::Result<()> {
    let refuse = |why: String| {
        let path = destination.display();
        let text = format!("snapshot destination {path} {why}. The destination was left intact. Choose a new output path or move it aside.");
        io::Error::new(io::ErrorKind::AlreadyExists, text)
    };
    match fs::symlink_metadata(destination) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error),
        Ok(found) if !found.is_dir() => return Err(refuse("is not a directory".into())),
        Ok(_) => {}
    }
    let mut names = Vec::new();
    for entry in fs::read_dir(destination)? {
        names.push(entry?.file_name());
    }
    names.sort();
    if names.is_empty() {
        return Ok(());
    }
    if names != [DISK_NAME, MANIFEST_NAME, VARS_NAME] {
        return Err(refuse("is not a BridgeVM snapshot".into()));
    }
    let previous = read_manifest(&destination.join(MANIFEST_NAME))
        .map_err(|error| refuse(format!("has an unusable manifest ({error})")))?;
    if replacing.is_some_and(|id| previous.vm_id != id) {
        return Err(refuse("holds a backup with a different VM ID".into()));
    }
    Ok(())
}

/// Remove a create's own files from its staging. Anything else there is kept and refused.
fn clear(staging: &Path) -> io::Result<()> {
    // The last two are write_file_atomically's temporary and what earlier versions wrote.
    let own = [
        DISK_NAME,
        VARS_NAME,
        MANIFEST_NAME,
        ".manifest.json.tmp",
        ".bridgevm-create-owner",
    ];
    let mut files = Vec::new();
    for entry in fs::read_dir(staging)? {
        let entry = entry?;
        let name = entry.file_name();
        // exFAT keeps a file's attributes in a "._" companion, which goes with it.
        let file = name.as_bytes();
        let file = file.strip_prefix(b"._").unwrap_or(file);
        if !own.iter().any(|own| own.as_bytes() == file) || !entry.file_type()?.is_file() {
            return Err(io::Error::new(
                io::ErrorKind::AlreadyExists,
                format!(
                    "{} holds {name:?}, which is not a snapshot file. It was left intact. Move it aside.",
                    staging.display()
                ),
            ));
        }
        files.push(entry.path());
    }
    for file in files {
        match fs::remove_file(file) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => return Err(error),
            _ => {}
        }
    }
    Ok(())
}

/// The app gives every snapshot a new name in the VM's store, after reserving it as an empty
/// folder. Clear what killed creates left there; one still running owns its files.
fn clear_interrupted(store: &Path, own: &Path) {
    for entry in fs::read_dir(store).into_iter().flatten().flatten() {
        let (staging, name) = (entry.path(), entry.file_name());
        let reserved = name.to_str().and_then(|name| {
            let name = name.strip_prefix('.')?.strip_suffix(".staging")?;
            name.ends_with(".snapshot").then(|| store.join(name))
        });
        let (Some(reserved), true) = (reserved, staging != own) else {
            continue;
        };
        let Ok(mut lease) = MediaLease::acquire([]) else {
            return;
        };
        if own_members(&mut lease, &staging).is_ok()
            && clear(&staging).is_ok()
            && fs::remove_dir(&staging).is_ok()
        {
            let _ = fs::remove_dir(reserved); // only while it is empty
        }
    }
}

/// A data disk is never part of a restored system pair, even in the same `disks` folder.
/// The app moves the finished RAW out of this fresh workspace directory.
pub fn export_data_disk(disk: &Path, destination: &Path) -> Result<(), SnapshotError> {
    let number = disk
        .file_name()
        .and_then(|name| name.to_str())
        .and_then(|name| name.strip_prefix("data-")?.strip_suffix(".raw"));
    if !disk.is_absolute()
        || !disk.parent().is_some_and(|dir| dir.ends_with("disks"))
        || !number
            .is_some_and(|n| (1..=4).contains(&n.len()) && n.bytes().all(|b| b.is_ascii_digit()))
    {
        return Err(io::Error::other("Choose a data disk in the VM’s disks folder.").into());
    }
    let source = open_regular(disk)?;
    let _lease = MediaLease::acquire([disk])?;
    let opened = source.metadata()?;
    let leased = fs::symlink_metadata(disk)?;
    if (opened.dev(), opened.ino()) != (leased.dev(), leased.ino()) {
        return Err(io::Error::other("The data disk changed. Try exporting it again.").into());
    }
    fs::create_dir(destination)?;
    let output = destination.join(DISK_NAME);
    copy_data_disk(&source, &output).inspect_err(|_| {
        let _ = fs::remove_dir(destination);
    })?;
    Ok(())
}

/// Unlike a snapshot member, the source must not be reopened by name after the no-follow open.
fn copy_data_disk(source: &fs::File, output: &Path) -> io::Result<()> {
    stop_requested()?;
    let cleanup = |_: &io::Error| {
        let _ = fs::remove_file(output);
    };
    #[cfg(target_os = "macos")]
    {
        use std::os::fd::AsRawFd;
        let path = std::ffi::CString::new(output.as_os_str().as_bytes())?;
        // SAFETY: the descriptor and NUL-terminated destination live through the call.
        let rc =
            unsafe { libc::fclonefileat(source.as_raw_fd(), libc::AT_FDCWD, path.as_ptr(), 0) };
        if rc == 0 {
            return open_regular(output)
                .and_then(|file| file.sync_all())
                .inspect_err(cleanup);
        }
    }
    let file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(output)?;
    stream_data_disk(source, &file).inspect_err(cleanup)
}

fn stream_data_disk(source: &fs::File, file: &fs::File) -> io::Result<()> {
    super::files::copy_contents(source, file, |_, _| Ok(()))?;
    file.sync_all()
}

/// Disk-only import: reuse selected pair capture, or own an unmanaged RAW copy.
///
/// A managed disk brings its selected vars; only an unmanaged disk needs a seed.
/// Returns true when vars.fd was captured with the disk.
pub fn import_disk(disk: &Path, destination: &Path) -> Result<bool, SnapshotError> {
    import_using(disk, destination, copy_import)
}

/// `copy` copies an unmanaged disk; tests change the source partway.
fn import_using(
    disk: &Path,
    destination: &Path,
    copy: impl FnOnce(&Path, &Path) -> io::Result<u64>,
) -> Result<bool, SnapshotError> {
    let disk: PathBuf = fs::canonicalize(disk)?;
    if let Some(vars) = managed::vars_for_disk(&disk)? {
        create_snapshot(&disk, &vars, destination, IMPORT_ID)?;
        return Ok(true);
    }
    let _writer = writer_lease(&disk, "powered-off snapshot create")?;
    let _lease = MediaLease::acquire([disk.as_path()])?;
    fs::create_dir(destination)?;
    copy(&disk, &destination.join(DISK_NAME)).inspect_err(|_| {
        let _ = fs::remove_dir_all(destination);
    })?;
    Ok(false)
}

#[cfg(test)]
mod tests;
