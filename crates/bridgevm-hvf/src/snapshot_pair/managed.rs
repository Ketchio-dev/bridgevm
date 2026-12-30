//! A cooperating reader selects a complete pair while holding its logical lease.
//! Original paths stay in place, but after a restore the original disk is only a
//! placeholder of the same size (its blocks are given back); callers must use
//! paths(), not the originals.
//!
//! The selected generation lives under a private managed root beside the disk,
//! named from the pair's relative identity. Restore stages a verified pair under
//! that root, then renames it to `current`.

use super::files::copy_and_sync;
use super::{inspect_snapshot, sync_dir, verify_snapshot, SnapshotError, SnapshotManifest};
use crate::media_lease::MediaLease;
use sha2::{Digest, Sha256};
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::{Path, PathBuf};

pub mod runtime;

pub struct LockedPair {
    disk: PathBuf,
    vars: PathBuf,
    root: PathBuf,
    _lease: MediaLease,
}

/// Resolve an existing pair only when a nearby vars candidate matches its exact
/// identity. The sidecar hash is not reversible; never guess from one orphan.
pub fn vars_for_disk(disk: &Path) -> io::Result<Option<PathBuf>> {
    let disk = fs::canonicalize(disk)?;
    let parent = disk.parent().unwrap();
    let mut candidates = Vec::new();
    let metadata = parent.parent().unwrap_or(parent).join("metadata");
    // A pair kept in a directory named "metadata" makes both places the same one.
    let directories = if metadata == parent {
        vec![parent.to_path_buf()]
    } else {
        vec![parent.to_path_buf(), metadata]
    };
    for directory in directories {
        if !directory.is_dir() {
            continue;
        }
        for entry in fs::read_dir(directory)? {
            let path = entry?.path();
            if path != disk && path.is_file() {
                candidates.push(path);
            }
        }
    }
    let mut found = None;
    for vars in candidates {
        if identity_matches(&disk, &vars)? {
            if found.is_some() {
                return Err(io::Error::other("ambiguous managed media binding"));
            }
            found = Some(vars);
        }
    }
    if found.is_none() {
        // Reuse the existing fail-closed orphan check, without creating a pair.
        resolve_root(&disk, &parent.join(".bridgevm-import-no-vars"))?;
    }
    Ok(found)
}

impl LockedPair {
    pub fn open(disk: &Path, vars: &Path) -> io::Result<Self> {
        let disk = fs::canonicalize(disk)?;
        let vars = fs::canonicalize(vars)?;
        let lease = MediaLease::acquire([disk.as_path(), vars.as_path()])?;
        let dm = fs::metadata(&disk)?;
        let vm = fs::metadata(&vars)?;
        if (dm.dev(), dm.ino()) == (vm.dev(), vm.ino()) {
            return Err(io::Error::other("disk and vars must be distinct files"));
        }
        let root = resolve_root(&disk, &vars)?;
        let mut pair = Self {
            disk,
            vars,
            root,
            _lease: lease,
        };
        pair.own_selected()?;
        Ok(pair)
    }

    fn own_selected(&mut self) -> io::Result<()> {
        let (disk, vars) = self.paths()?;
        self._lease.replace([
            self.disk.as_path(),
            self.vars.as_path(),
            disk.as_path(),
            vars.as_path(),
        ])
    }

    /// These paths are valid only while this owner remains alive. Writable
    /// current media is not rehashed: normal guest writes change its content.
    pub fn paths(&self) -> io::Result<(PathBuf, PathBuf)> {
        if !private_directory(&self.root)? {
            return Ok((self.disk.clone(), self.vars.clone()));
        }
        let current = self.root.join("current");
        if !private_directory(&current)? {
            return original_paths(&self.root, &self.disk, &self.vars);
        }
        let disk = current.join("disk.raw");
        let vars = current.join("vars.fd");
        for path in [&disk, &vars] {
            if !fs::symlink_metadata(path)?.file_type().is_file() {
                return Err(io::Error::other("selected media must be regular files"));
            }
        }
        Ok((disk, vars))
    }

    /// Select the snapshot's disk and vars together. After an error the old pair or the new one is
    /// selected, never a mix.
    pub fn restore(&mut self, snapshot: &Path) -> Result<SnapshotManifest, SnapshotError> {
        self.restore_using(snapshot, copy_and_sync)
    }

    /// `copy` stages one file; tests stop it partway.
    pub(super) fn restore_using(
        &mut self,
        snapshot: &Path,
        copy: impl FnMut(&Path, &Path) -> io::Result<u64>,
    ) -> Result<SnapshotManifest, SnapshotError> {
        self.restore_after(snapshot, copy, None)
    }

    pub(super) fn restore_after(
        &mut self,
        snapshot: &Path,
        mut copy: impl FnMut(&Path, &Path) -> io::Result<u64>,
        saved: Option<std::sync::mpsc::Receiver<()>>,
    ) -> Result<SnapshotManifest, SnapshotError> {
        let snapshot = fs::canonicalize(snapshot)?;
        if snapshot.starts_with(&self.root) {
            return Err(io::Error::other("restore source must be outside managed storage").into());
        }
        let manifest = inspect_snapshot(&snapshot, false)?;
        initialize(&self.root)?;
        let staged = self.root.join("staging");
        // `current` is a complete pair whatever an interrupted restore left here: its copy, or
        // the pair it replaced.
        sync_dir(&self.root)?;
        discard(&staged)?;
        fs::DirBuilder::new().mode(0o700).create(&staged)?;
        let filled = (|| {
            for name in ["disk.raw", "vars.fd", "manifest.json"] {
                copy(&snapshot.join(name), &staged.join(name))?;
            }
            // The bytes that will boot are the ones hashed.
            let state = || {
                use super::files::SourceState;
                Ok::<_, io::Error>([
                    SourceState::at(&staged.join("disk.raw"))?,
                    SourceState::at(&staged.join("vars.fd"))?,
                    SourceState::at(&staged.join("manifest.json"))?,
                ])
            };
            let before = saved.as_ref().map(|_| state()).transpose()?;
            if verify_snapshot(&staged)? != manifest {
                return Err(io::Error::other("snapshot changed while staging restore").into());
            }
            if let Some(saved) = saved {
                saved
                    .recv()
                    .map_err(|_| io::Error::other("the current VM was not saved"))?;
                super::files::stop_requested()?;
                if Some(state()?) != before {
                    return Err(
                        io::Error::other("snapshot changed while waiting for the save").into(),
                    );
                }
            }
            Ok::<_, SnapshotError>(sync_dir(&staged)?)
        })();
        if let Err(error) = filled {
            let _ = discard(&staged);
            return Err(error);
        }
        self._lease.extend([
            staged.join("disk.raw").as_path(),
            staged.join("vars.fd").as_path(),
        ])?;
        // Gone once the staged pair verified, before the disk changes: a crash in between
        // leaves the old disk without its state, which only lets the Mac copy win.
        super::remove_share_state(&self.vars)?;
        super::publish(&staged, &self.root.join("current")).inspect_err(|_| {
            let _ = discard(&staged); // still the copy: nothing was swapped
        })?;
        sync_dir(&self.root)?;
        let _ = discard(&staged);
        self.own_selected()?;
        acknowledge(&self.root)?;
        release_original_disk(&self.disk);
        Ok(manifest)
    }
}

fn discard(directory: &Path) -> io::Result<()> {
    match fs::remove_dir_all(directory) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

/// Create the managed root with its initial-generation marker. It is built under a sibling name and
/// renamed into place, so an interrupted setup leaves either no root or a root with its marker.
/// An existing root is never repaired: without `current` or the marker it is indistinguishable
/// from lost media and must keep failing closed.
fn initialize(root: &Path) -> io::Result<()> {
    if private_directory(root)? {
        return Ok(());
    }
    // Identity resolution refuses unknown ".bridgevm-pair-*" entries.
    let mut name = OsString::from(".bridgevm-init-");
    name.push(root.file_name().unwrap());
    let building = root.with_file_name(name);
    discard(&building)?;
    fs::DirBuilder::new().mode(0o700).create(&building)?;
    let marker = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(building.join("original"))?;
    marker.sync_all()?;
    sync_dir(&building)?;
    fs::rename(&building, root)?;
    sync_dir(root.parent().unwrap())
}

fn original_paths(root: &Path, disk: &Path, vars: &Path) -> io::Result<(PathBuf, PathBuf)> {
    let marker = fs::symlink_metadata(root.join("original"))?;
    if !marker.file_type().is_file()
        || marker.len() != 0
        || marker.uid() != fs::metadata(root)?.uid()
        || marker.permissions().mode() & 0o077 != 0
    {
        return Err(io::Error::other("invalid initial-generation marker"));
    }
    Ok((disk.to_path_buf(), vars.to_path_buf()))
}

/// Once a restore has selected `current` and removed the initial-generation marker, paths()
/// never selects the logical original again, yet it still held the whole pre-restore disk:
/// the changes the restore discarded stayed on the Mac, even with every snapshot deleted.
/// Punch its blocks out; the size stays, because launch checks the logical file. Best effort:
/// the restore has succeeded, and a later restore tries again.
fn release_original_disk(disk: &Path) {
    let Ok(file) = OpenOptions::new().write(true).open(disk) else {
        return;
    };
    let (Ok(metadata), Ok(block)) = (file.metadata(), crate::nvme::fs_block_size(&file)) else {
        return;
    };
    let whole_blocks = metadata.len() / block.max(1) * block;
    if metadata.blocks() > 0 && whole_blocks > 0 {
        let _ = crate::nvme::punch_hole(&file, 0, whole_blocks).and_then(|()| file.sync_all());
    }
}

fn acknowledge(root: &Path) -> io::Result<()> {
    match fs::remove_file(root.join("original")) {
        Ok(()) => sync_dir(root),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(error) => Err(error),
    }
}

fn private_directory(path: &Path) -> io::Result<bool> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error),
    };
    // SAFETY: geteuid has no preconditions or pointer arguments.
    let uid = unsafe { libc::geteuid() };
    if !metadata.file_type().is_dir()
        || metadata.uid() != uid
        || metadata.permissions().mode() & 0o077 != 0
    {
        return Err(io::Error::other(
            "managed storage must be a private owned directory",
        ));
    }
    Ok(true)
}

fn digest(paths: [&Path; 2]) -> String {
    let mut hash = Sha256::new();
    for path in paths {
        let bytes = path.as_os_str().as_bytes();
        hash.update((bytes.len() as u64).to_le_bytes());
        hash.update(bytes);
    }
    hash.finalize().iter().map(|b| format!("{b:02x}")).collect()
}

fn stable_root(disk: &Path, vars: &Path) -> PathBuf {
    let parent = disk.parent().unwrap();
    let common = parent
        .components()
        .zip(vars.components())
        .take_while(|(a, b)| a == b)
        .count();
    let mut relative_vars = PathBuf::new();
    for _ in parent.components().skip(common) {
        relative_vars.push("..");
    }
    for component in vars.components().skip(common) {
        relative_vars.push(component.as_os_str());
    }
    let id = digest([Path::new(disk.file_name().unwrap()), &relative_vars]);
    parent.join(format!(".bridgevm-pair-v2-{id}"))
}

fn legacy_root(disk: &Path, vars: &Path) -> PathBuf {
    disk.parent()
        .unwrap()
        .join(format!(".bridgevm-pair-{}", digest([disk, vars])))
}

fn identity_matches(disk: &Path, vars: &Path) -> io::Result<bool> {
    Ok(
        private_directory(&stable_root(disk, vars))?
            || private_directory(&legacy_root(disk, vars))?,
    )
}

/// Caller owns logical disk/vars leases. Do not infer a binding from one orphan:
/// it could belong to another VM, and guessing would boot the wrong guest state.
fn resolve_root(disk: &Path, vars: &Path) -> io::Result<PathBuf> {
    let stable = stable_root(disk, vars);
    let legacy = legacy_root(disk, vars);
    let has_stable = private_directory(&stable)?;
    let has_legacy = private_directory(&legacy)?;
    if has_stable && has_legacy {
        return Err(io::Error::other(
            "conflicting legacy and relative media identities",
        ));
    }
    if has_stable {
        return Ok(stable);
    }
    if has_legacy {
        fs::rename(&legacy, &stable)?;
        sync_dir(disk.parent().unwrap())?;
        return Ok(stable);
    }
    for entry in fs::read_dir(disk.parent().unwrap())? {
        if entry?
            .file_name()
            .as_bytes()
            .starts_with(b".bridgevm-pair-")
        {
            return Err(io::Error::other(
                "unbound managed media exists; refusing stale-original fallback. If this VM was \
                 moved, return the complete bundle to its exact original location with its original \
                 registration, then export a powered-off snapshot before moving it again",
            ));
        }
    }
    Ok(stable)
}

#[cfg(test)]
mod tests;
