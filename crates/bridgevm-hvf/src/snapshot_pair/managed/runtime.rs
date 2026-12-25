//! Selection occurs before VM creation and every media read in the native probe.
//!
//! One runtime owner holds the run's media. The only file it replaces is the
//! UEFI variables: a staged copy is owned before it is published, and an
//! uncertain write stays owned until the owner is dropped.

use super::{resolve_root, LockedPair};
use crate::media::VirtBootMediaConfig;
use crate::media_lease::MediaLease;
use crate::snapshot_pair::files::clone_file;
use crate::snapshot_pair::{DISK_NAME, SHARE_STATE_SUFFIXES, VARS_NAME};
use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write};
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};

/// Point `[disk, vars]` at their clones in `directory`. Clones that are there
/// belong to this session: Windows restarted, or continues from a suspend.
/// The shared folder's state beside `own_vars` describes the disk, so the
/// session goes on with a copy of it too: left beside the VM's own files, it
/// would take the disk's old files for new Windows edits at the next start.
fn run_on_clones(directory: &Path, own_vars: &Path, paths: [&mut PathBuf; 2]) -> io::Result<()> {
    fs::create_dir_all(directory)?;
    if !directory.join(VARS_NAME).try_exists()? {
        for suffix in SHARE_STATE_SUFFIXES {
            let beside = |vars: &Path| PathBuf::from(format!("{}{suffix}", vars.display()));
            let clone = beside(&directory.join(VARS_NAME));
            let _ = fs::remove_file(&clone);
            // Without one every file is compared anew.
            clone_file(&beside(own_vars), &clone);
        }
    }
    for (path, name) in paths.into_iter().zip([DISK_NAME, VARS_NAME]) {
        let clone = directory.join(name);
        if !clone.try_exists()? {
            clone_file(path, &clone)
                .ok_or_else(|| io::Error::other("the VM's drive can't clone files"))?;
        }
        *path = clone;
    }
    Ok(())
}

/// The run's media, owned until this is dropped.
pub struct RuntimeLease {
    _pair: Option<LockedPair>,
    _logical: MediaLease,
    /// Where the guest's UEFI variables are written back to, if they are.
    vars: Option<PathBuf>,
    /// The media files, still owned after the variables file is replaced.
    retained: BTreeSet<PathBuf>,
    /// Held for their Drop: one VM at a time writes a data disk.
    _data_disks: Vec<MediaLease>,
}

/// Select the run's media and own it.
///
/// A data disk that is missing or in use leaves `media.data_disks`, with a
/// `BVDATADISK off` line the app shows: Windows starts without it.
pub fn acquire(media: &mut VirtBootMediaConfig) -> io::Result<RuntimeLease> {
    let mut lease = acquire_boot_media(media)?;
    media.data_disks.retain(|path| match lease_data_disk(path) {
        Ok(held) => {
            lease._data_disks.push(held);
            true
        }
        Err(error) => {
            println!("BVDATADISK off: {}: {error}", path.display());
            false
        }
    });
    Ok(lease)
}

fn lease_data_disk(path: &Path) -> io::Result<MediaLease> {
    if !fs::metadata(path)?.is_file() {
        return Err(io::Error::other("not a disk image file"));
    }
    MediaLease::acquire([path])
}

fn acquire_boot_media(media: &mut VirtBootMediaConfig) -> io::Result<RuntimeLease> {
    let (mut pair, mut logical) = (None, MediaLease::acquire([])?);
    let mut retained = BTreeSet::new();
    let vars = &mut media.flash_vars.path;
    match (&mut media.nvme_disk, &mut media.nvme_target) {
        // Firmware only: the variables file need not exist.
        (None, None) => {}
        (Some(disk), None) | (None, Some(disk)) => {
            let owned = LockedPair::open(&disk.path, vars)?;
            retained.extend([owned.disk.clone(), owned.vars.clone()]);
            let own_vars = vars.clone();
            (disk.path, *vars) = owned.paths()?;
            if let Some(directory) = &media.rollback_dir {
                // Refused rather than run on the real disk, which would keep
                // what the user asked to discard.
                run_on_clones(directory, &own_vars, [&mut disk.path, vars])
                    .inspect_err(|error| println!("BVROLLBACK failed: {error}"))?;
            }
            retained.extend([fs::canonicalize(&disk.path)?, fs::canonicalize(&*vars)?]);
            pair = Some(owned);
        }
        (Some(disk), Some(target)) => {
            logical = MediaLease::acquire([&*disk.path, &*target.path, &**vars])?;
            for path in [&disk.path, &target.path, &*vars] {
                retained.insert(fs::canonicalize(path)?);
            }
            refuse_shared_or_restored(&disk.path, &target.path, vars)?;
        }
    }
    Ok(RuntimeLease {
        _pair: pair,
        _logical: logical,
        vars: media.flash_vars.write_back.then(|| vars.clone()),
        retained,
        _data_disks: Vec::new(),
    })
}

/// Two disks run only on their own files: a restored pair would be chosen for
/// one disk but share its variables with the other.
fn refuse_shared_or_restored(disk: &Path, target: &Path, vars: &Path) -> io::Result<()> {
    let mut files = BTreeSet::new();
    for path in [disk, target, vars] {
        let metadata = fs::metadata(path)?;
        if !files.insert((metadata.dev(), metadata.ino())) {
            return Err(io::Error::other("disks and vars must be distinct files"));
        }
    }
    let vars = fs::canonicalize(vars)?;
    for disk in [disk, target] {
        match fs::symlink_metadata(resolve_root(&fs::canonicalize(disk)?, &vars)?) {
            Err(error) if error.kind() == io::ErrorKind::NotFound => {}
            Err(error) => return Err(error),
            Ok(_) => {
                return Err(io::Error::other(
                    "managed shared-vars selection is ambiguous with two disks",
                ))
            }
        }
    }
    Ok(())
}

impl RuntimeLease {
    /// Atomically replace the UEFI variables file, unless this run keeps the
    /// guest's changes in memory only.
    pub fn persist_vars(&mut self, bytes: &[u8]) -> io::Result<()> {
        self.persist_vars_using(bytes, |staged, destination| {
            fs::rename(staged, destination)?;
            File::open(destination.parent().unwrap())?.sync_all()
        })
    }

    fn persist_vars_using(
        &mut self,
        bytes: &[u8],
        publish: impl FnOnce(&Path, &Path) -> io::Result<()>,
    ) -> io::Result<()> {
        let Some(vars) = &self.vars else {
            return Ok(());
        };
        let parent = vars.parent().filter(|p| !p.as_os_str().is_empty());
        let name = vars
            .file_name()
            .ok_or_else(|| io::Error::other("the UEFI variables path has no filename"))?;
        let destination = fs::canonicalize(parent.unwrap_or(Path::new(".")))?.join(name);
        let owner = match &mut self._pair {
            Some(pair) => &mut pair._lease,
            None => &mut self._logical,
        };
        let mut staged = StagedFile::create(&destination)?;
        // Both stay owned if publication fails: either may then be the file.
        owner.extend([&*destination, &*staged.path])?;
        write_without_tail(&mut staged.file, bytes)?;
        staged.file.sync_all()?;
        publish(&staged.path, &destination)?;
        self.retained.insert(destination);
        owner.replace(self.retained.iter().map(PathBuf::as_path))
    }
}

/// Write `bytes` to the new, empty `file`, leaving its zero tail as a hole: a
/// vars image is 64 MiB, under 1 MiB of it in use, and is saved whole each time.
fn write_without_tail(file: &mut File, bytes: &[u8]) -> io::Result<()> {
    let used = bytes.iter().rposition(|&byte| byte != 0);
    file.write_all(&bytes[..used.map_or(0, |last| last + 1)])?;
    file.set_len(bytes.len() as u64)
}

/// Remove the staging files in `directory` of processes that no longer run: a
/// crash, a Force Stop or a power loss during a save leaves one behind.
fn remove_abandoned_staging(directory: &Path) {
    for entry in fs::read_dir(directory).into_iter().flatten().flatten() {
        let name = entry.file_name();
        let Some((pid, sequence)) = name
            .to_str()
            .and_then(|name| name.strip_prefix(".bridgevm-write-"))
            .and_then(|name| name.strip_suffix(".tmp"))
            .and_then(|name| name.split_once('-'))
        else {
            continue;
        };
        let (Ok(pid @ 1..), Ok(_)) = (pid.parse::<libc::pid_t>(), sequence.parse::<u64>()) else {
            continue;
        };
        // SAFETY: signal 0 only asks whether the process exists.
        let gone = unsafe { libc::kill(pid, 0) } != 0
            && io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH);
        if gone && entry.file_type().is_ok_and(|kind| kind.is_file()) {
            let _ = fs::remove_file(entry.path());
        }
    }
}

/// Exclusively created staging; cleanup only removes its own surviving inode.
struct StagedFile {
    path: PathBuf,
    file: File,
}

impl StagedFile {
    fn create(destination: &Path) -> io::Result<Self> {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let parent = destination.parent().unwrap();
        remove_abandoned_staging(parent);
        loop {
            let path = parent.join(format!(
                ".bridgevm-write-{}-{}.tmp",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            match OpenOptions::new()
                .write(true)
                .create_new(true)
                .mode(0o600)
                .open(&path)
            {
                Ok(file) => return Ok(Self { path, file }),
                Err(error) if error.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(error) => return Err(error),
            }
        }
    }
}

impl Drop for StagedFile {
    fn drop(&mut self) {
        // Publication may have renamed the file even when it returned Err.
        // Clean only our own remaining inode, never a replacement at this name.
        if let (Ok(path), Ok(file)) = (fs::symlink_metadata(&self.path), self.file.metadata()) {
            if (path.dev(), path.ino()) == (file.dev(), file.ino()) {
                let _ = fs::remove_file(&self.path);
            }
        }
    }
}

#[cfg(test)]
mod tests;
