use std::fs::{self, File};
use std::io;
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::PathBuf;

pub(super) fn uid() -> u32 {
    // SAFETY: geteuid has no pointer arguments or additional preconditions.
    unsafe { libc::geteuid() }
}

pub(super) fn lock(file: &File, operation: libc::c_int) -> io::Result<()> {
    loop {
        // SAFETY: file owns a live descriptor for the duration of flock.
        if unsafe { libc::flock(file.as_raw_fd(), operation) } == 0 {
            return Ok(());
        }
        let error = io::Error::last_os_error();
        if error.kind() != io::ErrorKind::Interrupted {
            return Err(error);
        }
    }
}

/// The user's own directory under /var/folders. It depends only on the user, not on the environment, so
/// GUI processes and sanitized workers share it, and macOS does not delete old files from it as it does
/// from /tmp and $TMPDIR, where a VM running for days lost its locks.
#[cfg(target_os = "macos")]
fn user_dir() -> io::Result<PathBuf> {
    use std::os::unix::ffi::OsStringExt;
    let mut path = vec![0u8; libc::PATH_MAX as usize];
    // SAFETY: confstr writes at most `path.len()` bytes, its NUL included.
    let length = unsafe {
        libc::confstr(
            libc::_CS_DARWIN_USER_DIR,
            path.as_mut_ptr().cast(),
            path.len(),
        )
    };
    if length == 0 || length > path.len() {
        return Err(io::Error::last_os_error());
    }
    path.truncate(length - 1);
    Ok(std::ffi::OsString::from_vec(path).into())
}

#[cfg(not(target_os = "macos"))]
fn user_dir() -> io::Result<PathBuf> {
    Ok("/tmp".into())
}

pub(super) fn private_root(uid: u32) -> io::Result<PathBuf> {
    let root = user_dir()?.join(format!("bridgevm-media-leases-{uid}"));
    match fs::DirBuilder::new().mode(0o700).create(&root) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => {}
        Err(error) => return Err(error),
    }
    let metadata = fs::symlink_metadata(&root)?;
    if !metadata.file_type().is_dir()
        || metadata.uid() != uid
        || metadata.permissions().mode() & 0o077 != 0
    {
        return Err(io::Error::other("unsafe media lease directory"));
    }
    Ok(root)
}
