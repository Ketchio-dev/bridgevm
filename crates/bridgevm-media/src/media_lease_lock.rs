//! Open and authenticate a cooperative lock before nonblocking acquisition.
use super::*;

pub(super) fn lock_key(root: &Path, key: &str, uid: u32) -> io::Result<File> {
    loop {
        let file = OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_CLOEXEC | libc::O_NONBLOCK)
            .open(root.join(key))?;
        os::lock(&file, libc::LOCK_EX | libc::LOCK_NB)?;
        let metadata = file.metadata()?;
        if metadata.nlink() == 0 {
            // Its owner released it between our open and our lock; the name is free or a new file.
            continue;
        }
        if !metadata.is_file()
            || metadata.uid() != uid
            || metadata.nlink() != 1
            || metadata.permissions().mode() & 0o077 != 0
        {
            return Err(io::Error::other("unsafe media lease file"));
        }
        return Ok(file);
    }
}

/// Only the owner unlinks, and before it unlocks, so a locked file with a name is the only one.
pub(super) fn unlock_key(key: &str, file: &File) {
    if let Ok(root) = os::private_root(os::uid()) {
        let _ = fs::remove_file(root.join(key));
    }
    // close alone retains the lock while fork/dup descriptions survive.
    let _ = os::lock(file, libc::LOCK_UN);
}
