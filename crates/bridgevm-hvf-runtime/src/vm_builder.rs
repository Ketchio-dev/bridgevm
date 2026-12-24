//! Takes the exclusive writer leases for the disk and the UEFI vars before any VM exists.

use bridgevm_hvf::media::lock::{MediaLease, MediaLockError};

use crate::error::RuntimeError;
use crate::manifest::LaunchManifest;

/// A VM whose images are leased; dropping it releases them.
#[derive(Debug)]
pub struct PreparedVm {
    manifest: LaunchManifest,
    // Held for their Drop: the leases ARE the exclusivity.
    _disk_lease: MediaLease,
    _vars_lease: MediaLease,
}

impl PreparedVm {
    pub fn manifest(&self) -> &LaunchManifest {
        &self.manifest
    }
}

/// Take the writer leases for everything the manifest opens writable.
///
/// `holder` names this process in the refusal message shown to whoever
/// loses the race. Lease order (disk, then vars) is fixed; with a single
/// builder per process and non-blocking locks there is no deadlock to
/// order around, but a fixed order keeps refusal messages deterministic.
pub fn prepare(manifest: LaunchManifest, holder: &str) -> Result<PreparedVm, RuntimeError> {
    let disk_lease = lease(manifest.disk(), holder)?;
    let vars_lease = lease(manifest.uefi_vars(), holder)?;
    Ok(PreparedVm {
        manifest,
        _disk_lease: disk_lease,
        _vars_lease: vars_lease,
    })
}

fn lease(path: &str, holder: &str) -> Result<MediaLease, RuntimeError> {
    MediaLease::acquire(path.as_ref(), holder).map_err(|err| match err {
        MediaLockError::Held { path, holder } => RuntimeError::MediaHeld {
            path: path.display().to_string(),
            holder,
        },
        MediaLockError::Io { path, source } => RuntimeError::Io {
            context: "acquiring image writer lease",
            source: std::io::Error::new(source.kind(), format!("{}: {source}", path.display())),
        },
    })
}

#[cfg(test)]
#[path = "vm_builder_tests.rs"]
mod tests;
