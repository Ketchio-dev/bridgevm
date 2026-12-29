//! Descriptor-relative guest writes: no symlink traversal below the chosen root.

use super::share_sync::{self, MacVersion};
use std::ffi::{CStr, CString};
use std::fs::File;
#[cfg(test)]
use std::fs::OpenOptions;
use std::io::{self, Read, Write};
use std::os::fd::{AsRawFd, FromRawFd};
#[cfg(test)]
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
#[path = "host_destination_open.rs"]
mod open;
#[path = "host_destination_snapshot.rs"]
pub(super) mod snapshot;
#[path = "guest_write_directory.rs"]
mod directory;
#[path = "guest_write_policy.rs"]
mod policy;
#[path = "guest_write_host.rs"]
mod seal_host;
// A clipboard file copy from Windows is staged with the same modes and mark (clip_files.rs).
pub(in crate::agent_console) use directory::NEW_DIR_MODE;
pub(in crate::agent_console) use policy::{mark_guest_item, NEW_FILE_MODE};

static NEXT_TEMP: AtomicU64 = AtomicU64::new(0);

#[cfg(test)]
thread_local! {
    /// The errno a new temporary fails with on this thread, as on a full Mac disk (tests).
    pub(super) static TEMPORARY_FAULT: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) };
    pub(super) static LINK_FAULT: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) };
    pub(super) static CONFLICT_COPY_FAULT: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) };
    /// The errno the final rename fails with, after staging, sync and the mark (tests).
    pub(super) static RENAME_FAULT: std::cell::Cell<Option<i32>> = const { std::cell::Cell::new(None) };
}

/// None for a new name: any existing Mac file must be kept.
pub(super) type MacStat = Option<MacVersion>;

/// A preferred guest copy was not published: the Mac file changed since the first scan (or is
/// no longer a plain file).
#[derive(Debug)]
pub(super) struct MacChanged;

impl std::fmt::Display for MacChanged {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("the Mac file changed")
    }
}

impl std::error::Error for MacChanged {}

pub(super) fn is_mac_changed(error: &io::Error) -> bool {
    error.get_ref().is_some_and(|inner| inner.is::<MacChanged>())
}

/// The prefix of the host's unpublished temporaries, `.bridgevm-sync-<pid>-<n>`.
pub(super) const TEMP_PREFIX: &str = ".bridgevm-sync-";

/// Whether the last part of `name` is exactly a temporary one side writes: the host's
/// `.bridgevm-sync-<pid>-<n>` or the agent's `.bridgevm-part-<32 lowercase hex>` (a large PUT).
/// Such a file is never shared either way; any other name, a user's `.bridgevm-part-notes` too,
/// is a file like any other.
pub(super) fn is_share_temporary(name: &str) -> bool {
    let leaf = name.rsplit('/').next().unwrap_or(name);
    match leaf.strip_prefix(".bridgevm-part-") {
        Some(hex) => hex.len() == 32 && hex.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f')),
        None => host_temporary_pid(leaf).is_some(),
    }
}

/// The writer's pid in a host temporary's exact name.
pub(super) fn host_temporary_pid(leaf: &str) -> Option<libc::pid_t> {
    let (pid, n) = leaf.strip_prefix(TEMP_PREFIX)?.split_once('-')?;
    let digits = |s: &str, most: usize| (1..=most).contains(&s.len()) && s.bytes().all(|b| b.is_ascii_digit());
    if !digits(pid, 10) || !digits(n, 20) {
        return None;
    }
    pid.parse().ok().filter(|pid| *pid > 0)
}

/// A temporary written in parts, published or discarded by its Destination.
pub(super) struct Staged {
    temporary: CString,
    pub(super) file: File,
}

/// Bytes free for an unprivileged writer on the volume holding `dir`.
pub(in crate::agent_console) fn free_bytes(dir: &File) -> io::Result<u64> {
    // statfs, not statvfs: macOS statvfs counts blocks in 32 bits.
    let mut stat = std::mem::MaybeUninit::<libc::statfs>::uninit();
    // SAFETY: a live descriptor and writable statfs storage.
    if unsafe { libc::fstatfs(dir.as_raw_fd(), stat.as_mut_ptr()) } < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: fstatfs succeeded and filled the storage.
    let stat = unsafe { stat.assume_init() };
    Ok(stat.f_bavail.saturating_mul(u64::from(stat.f_bsize)))
}
pub(super) struct Destination {
    parent: File,
    leaf: CString,
}

fn name(value: &std::ffi::OsStr) -> io::Result<CString> {
    use std::os::unix::ffi::OsStrExt;
    CString::new(value.as_bytes()).map_err(|_| io::ErrorKind::InvalidInput.into())
}

fn link_at(parent: &File, from: &CStr, to: &CStr) -> io::Result<()> {
    #[cfg(test)]
    if let Some(errno) = LINK_FAULT.with(std::cell::Cell::get) {
        return Err(io::Error::from_raw_os_error(errno));
    }
    // SAFETY: pinned parent and live single-component names; never replaces an existing name.
    if unsafe { libc::linkat(parent.as_raw_fd(), from.as_ptr(), parent.as_raw_fd(), to.as_ptr(), 0) } < 0 {
        return Err(io::Error::last_os_error());
    }
    Ok(())
}

/// An open file's size and modification time (ms), as the scan reads them.
fn file_stat(file: &File) -> Option<(u64, u128)> {
    let meta = file.metadata().ok()?;
    Some((meta.len(), super::file_mtime_ms_from_meta(&meta)?))
}

fn open_at(parent: &File, leaf: &CStr, flags: i32, mode: libc::mode_t) -> io::Result<File> {
    // SAFETY: parent is live and leaf is NUL-terminated; mode is provided for O_CREAT.
    let fd = unsafe { libc::openat(parent.as_raw_fd(), leaf.as_ptr(), flags | libc::O_CLOEXEC, mode as libc::c_uint) };
    if fd < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: openat returned a new owned descriptor, adopted exactly once.
    Ok(unsafe { File::from_raw_fd(fd) })
}

impl Destination {
    fn existing(&self, access: i32) -> io::Result<Option<File>> {
        match open_at(&self.parent, &self.leaf, access | libc::O_NOFOLLOW | libc::O_NONBLOCK, 0) {
            Ok(file) => {
                let meta = file.metadata()?;
                if !meta.is_file() {
                    return Err(io::ErrorKind::InvalidInput.into());
                }
                Ok(Some(file))
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(e) => Err(e),
        }
    }

    #[cfg(test)]
    pub(super) fn write(&self, bytes: &[u8]) -> io::Result<Option<u128>> {
        self.write_at_unless_changed(bytes, None, None, false, || {})
    }

    /// `mtime` is the guest file's modification time, which the Mac copy keeps. With `mac` (a
    /// preferred guest copy) this does not write over a Mac file that is no
    /// longer as `mac` says: MacChanged. `recovery` instead requires a Windows copy even
    /// without a Mac change; preservation failure must remain a retryable write failure.
    pub(super) fn write_at_unless_changed(&self, bytes: &[u8], mtime: Option<std::time::SystemTime>,
                                          mac: Option<MacStat>, recovery: bool, before_replace: impl FnOnce()) -> io::Result<Option<u128>> {
        self.write_with_at(|file| file.write_all(bytes), mtime, mac, recovery, before_replace)
    }

    #[cfg(test)]
    fn write_with(&self, write: impl FnOnce(&mut File) -> io::Result<()>) -> io::Result<Option<u128>> {
        self.write_with_at(write, None, None, false, || {})
    }

    fn write_with_at(&self, write: impl FnOnce(&mut File) -> io::Result<()>,
                     mtime: Option<std::time::SystemTime>, mac: Option<MacStat>, recovery: bool, before_replace: impl FnOnce()) -> io::Result<Option<u128>> {
        // Require write access to an existing destination before replacing it.
        let existing = self.existing(libc::O_WRONLY)?;
        let (temporary, mut file) = self.temporary()?;
        let result = write(&mut file).and_then(|()| self.seal_and_rename(existing.as_ref(), (&file, &temporary), mtime, mac, recovery, before_replace));
        if result.is_err() {
            // SAFETY: remove the unpublished exclusive temporary name.
            unsafe { libc::unlinkat(self.parent.as_raw_fd(), temporary.as_ptr(), 0) };
        }
        result
    }

    fn seal_and_rename(&self, existing: Option<&File>, staged: (&File, &CStr),
                       mtime: Option<std::time::SystemTime>, mac: Option<MacStat>, recovery: bool, before_replace: impl FnOnce()) -> io::Result<Option<u128>> {
        let (file, temporary) = staged;
        // The guest write policy's mode and quarantine mark, or no write.
        policy::seal(existing, file, &self.parent)?;
        // Only the date shown in Finder: the content is what must land.
        if let Some(mtime) = mtime {
            let _ = file.set_modified(mtime);
        }
        // F_FULLFSYNC on macOS.
        file.sync_all()?;
        let mtime = file.metadata()?.modified().ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|t| t.as_millis());
        // Staging, policy and sync succeeded. A fetched copy must be marked durably BEFORE
        // replacing the Mac file: Windows may still hold it only in cache. The mark can wait
        // on disk, so compare the Mac AFTER it. Recovery never marks its unchanged original.
        if !recovery { before_replace(); }
        // Last, right before the rename: a Mac edit since the first scan wins over a preferred
        // copy. A Mac file deleted since does not: the guest's edit wins over the deletion.
        if recovery || mac.is_some_and(|mac| self.mac_matches(mac) == Some(false)) {
                // Preserve the fully fetched guest bytes beside the newer Mac copy. Reserve
                // the name exclusively: a conflict never replaces a user's existing file.
                let original = self.leaf.to_string_lossy();
                let path = Path::new(original.as_ref());
                let stem = path.file_stem().unwrap_or(path.as_os_str()).to_string_lossy();
                let extension = path.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
                for number in 1u64.. {
                    let label = if number == 1 { "Windows copy".to_string() } else { format!("Windows copy {number}") };
                    let conflict = CString::new(conflict_name(&stem, &label, &extension)).unwrap();
                    // SAFETY: pinned parent and two live, single-component names. linkat
                    // publishes without replacing any existing conflict (even a racing one).
                    let linked = link_at(&self.parent, temporary, &conflict);
                    if linked.is_ok() {
                        unsafe { libc::unlinkat(self.parent.as_raw_fd(), temporary.as_ptr(), 0) };
                        println!("BVAGENT SHARE conflict kept-mac={} windows-copy={}", original, conflict.to_string_lossy());
                        return Err(io::Error::other(MacChanged));
                    }
                    let error = linked.unwrap_err();
                    if error.kind() == io::ErrorKind::AlreadyExists { continue; }
                    // MacChanged permits an upload over the Windows original. Only return
                    // it once the sibling is safe. Other errors leave the fetch pending.
                    if !matches!(error.raw_os_error(), Some(libc::ENOTSUP) | Some(libc::EPERM) | Some(libc::EXDEV)) {
                        return Err(error);
                    }
                    match self.copy_conflict(temporary, &conflict, file) {
                        Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                        other => other?,
                    }
                    println!("BVAGENT SHARE conflict kept-mac={} windows-copy={}", original, conflict.to_string_lossy());
                    return Err(io::Error::other(MacChanged));
                }
        }
        #[cfg(test)]
        if let Some(errno) = RENAME_FAULT.with(std::cell::Cell::get) {
            return Err(io::Error::from_raw_os_error(errno));
        }
        // SAFETY: both names and the owning directory remain live. renameat
        // replaces a concurrently inserted leaf symlink instead of following it.
        let status = unsafe { libc::renameat(self.parent.as_raw_fd(), temporary.as_ptr(),
                                            self.parent.as_raw_fd(), self.leaf.as_ptr()) };
        if status < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(mtime)
    }

    fn copy_conflict(&self, temporary: &CStr, conflict: &CStr, staged: &File) -> io::Result<()> {
        let mut output = open_at(&self.parent, conflict,
            libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW, policy::NEW_FILE_MODE)?;
        let result = (|| {
            let mut input = open_at(&self.parent, temporary, libc::O_RDONLY | libc::O_NOFOLLOW, 0)?;
            #[cfg(test)]
            if let Some(errno) = CONFLICT_COPY_FAULT.with(std::cell::Cell::get) {
                output.write_all(b"partial")?;
                return Err(io::Error::from_raw_os_error(errno));
            }
            io::copy(&mut input, &mut output)?;
            policy::seal(Some(staged), &output, &self.parent)?;
            if let Ok(mtime) = staged.metadata()?.modified() { let _ = output.set_modified(mtime); }
            output.sync_all()?;
            Ok(())
        })();
        if result.is_err() {
            // SAFETY: this exclusive name belongs to this failed copy; no partial final copy.
            unsafe { libc::unlinkat(self.parent.as_raw_fd(), conflict.as_ptr(), 0) };
        }
        result
    }

    /// An unpublished temporary beside the destination for a file written in parts (a large
    /// guest file, share_stage_writer.rs). Write access to an existing destination is checked
    /// now and again at `publish`.
    pub(super) fn stage(&self) -> io::Result<Staged> {
        self.existing(libc::O_WRONLY)?;
        let (temporary, file) = self.temporary()?;
        Ok(Staged { temporary, file })
    }

    /// A same-size edit can share the synced millisecond. Verify known contents
    /// only at replacement/deletion, not on idle scans. Never read a multi-range
    /// file on the service thread. None means absent: allow GET, not deletion.
    fn mac_matches(&self, expected: MacStat) -> Option<bool> {
        use std::os::unix::fs::MetadataExt;
        let file = match self.existing(libc::O_RDONLY) {
            Ok(file) => file?,
            Err(_) => return Some(false),
        };
        let Some(mac) = expected else { return Some(false) };
        let Ok(before) = file.metadata() else { return Some(false) };
        let (size, time) = mac.stat;
        if before.len() != size || super::file_mtime_ms_from_meta(&before) != Some(time) {
            return Some(false);
        }
        let Some(hash) = mac.hash.filter(|_| size <= super::SHARE_RANGE_BYTES) else { return Some(true) };
        let mut input = file.take(size);
        let mut actual = share_sync::FNV1A64_START;
        let mut buffer = [0; 16 * 1024];
        while input.limit() > 0 {
            let Ok(n @ 1..) = input.read(&mut buffer) else { return Some(false) };
            actual = share_sync::fnv1a64_continue(actual, &buffer[..n]);
        }
        // A save can replace the name or modify the open file while we read it.
        let Ok((_, after)) = self.open_source() else { return Some(false) };
        Some(actual == hash && before.ino() == after.ino() && before.dev() == after.dev()
            && snapshot::version(&before) == snapshot::version(&after))
    }

    pub(super) fn stat(&self) -> Option<(u64, u128)> {
        file_stat(&self.existing(libc::O_RDONLY).ok()??)
    }

    /// Compare the whole fetch, not just a hash or a rounded timestamp. A changed
    /// destination or any read error falls back to keeping the Windows copy.
    pub(super) fn same_content(&self, mut guest: impl Read, size: u64, mac: (u64, u128)) -> bool {
        use std::os::unix::fs::MetadataExt;
        if size != mac.0 { return false; }
        let Ok((mut file, before)) = self.open_source() else { return false };
        if before.len() != size || super::file_mtime_ms_from_meta(&before) != Some(mac.1) {
            return false;
        }
        let (mut a, mut b) = ([0; 16 * 1024], [0; 16 * 1024]);
        let mut left = size;
        while left > 0 {
            let n = left.min(a.len() as u64) as usize;
            if file.read_exact(&mut a[..n]).is_err() || guest.read_exact(&mut b[..n]).is_err() || a[..n] != b[..n] {
                return false;
            }
            left -= n as u64;
        }
        let Ok((_, after)) = self.open_source() else { return false };
        before.ino() == after.ino() && before.dev() == after.dev() && snapshot::version(&before) == snapshot::version(&after)
    }

    /// Seal, date, F_FULLFSYNC and rename the filled temporary, not over a Mac file that is no
    /// longer as `mac` says (MacChanged); on failure it is removed.
    pub(super) fn publish(&self, staged: Staged, mtime: Option<std::time::SystemTime>,
                          mac: Option<MacStat>, recovery: bool, before_replace: impl FnOnce()) -> io::Result<Option<u128>> {
        let result = self.existing(libc::O_WRONLY)
            .and_then(|existing| self.seal_and_rename(existing.as_ref(), (&staged.file, &staged.temporary), mtime, mac, recovery, before_replace));
        if result.is_err() {
            self.discard(staged);
        }
        result
    }

    pub(super) fn discard(&self, staged: Staged) {
        drop(staged.file);
        // SAFETY: remove the unpublished exclusive temporary name.
        unsafe { libc::unlinkat(self.parent.as_raw_fd(), staged.temporary.as_ptr(), 0) };
    }

    fn temporary(&self) -> io::Result<(CString, File)> {
        #[cfg(test)]
        if let Some(errno) = TEMPORARY_FAULT.with(std::cell::Cell::get) {
            return Err(io::Error::from_raw_os_error(errno));
        }
        for _ in 0..32 {
            // Uniqueness only: O_EXCL, not unpredictability, protects existing files.
            let id = NEXT_TEMP.fetch_add(1, Ordering::Relaxed);
            let temporary = CString::new(format!("{TEMP_PREFIX}{}-{id}", std::process::id())).unwrap();
            if temporary == self.leaf { continue; }
            match open_at(&self.parent, &temporary,
                          libc::O_RDWR | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW, policy::NEW_FILE_MODE) {
                Ok(file) => return Ok((temporary, file)),
                Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
                Err(e) => return Err(e),
            }
        }
        Err(io::ErrorKind::AlreadyExists.into())
    }

    pub(super) fn absent(root: &Path, key: &str) -> bool {
        let Ok(destination) = Self::open(root, key, false) else { return false; };
        matches!(destination.existing(libc::O_RDONLY), Ok(None))
    }

    pub(super) fn delete_unless_changed(&self, expected: MacVersion) -> io::Result<()> {
        if self.mac_matches(Some(expected)) != Some(true) {
            return Err(io::Error::other(MacChanged));
        }
        self.delete()
    }

    /// Where the pinned parent is now, and the name in it.
    fn path(&self) -> io::Result<std::path::PathBuf> {
        use std::os::unix::ffi::OsStrExt;
        let mut path = [0u8; libc::PATH_MAX as usize];
        // SAFETY: a live descriptor and the PATH_MAX buffer F_GETPATH asks for.
        if unsafe { libc::fcntl(self.parent.as_raw_fd(), libc::F_GETPATH, path.as_mut_ptr()) } < 0 {
            return Err(io::Error::last_os_error());
        }
        let parent = CStr::from_bytes_until_nul(&path).map_err(io::Error::other)?;
        Ok(Path::new(std::ffi::OsStr::from_bytes(parent.to_bytes())).join(std::ffi::OsStr::from_bytes(self.leaf.to_bytes())))
    }

    pub(super) fn delete(&self) -> io::Result<()> {
        let mut meta = std::mem::MaybeUninit::<libc::stat>::uninit();
        // SAFETY: writable stat storage, live parent and NUL-terminated name.
        if unsafe { libc::fstatat(self.parent.as_raw_fd(), self.leaf.as_ptr(), meta.as_mut_ptr(), libc::AT_SYMLINK_NOFOLLOW) } < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: successful fstatat initialized the storage.
        if unsafe { meta.assume_init() }.st_mode & libc::S_IFMT != libc::S_IFREG {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        // A deletion in Windows, or one BridgeVM took for that, can be undone in the Mac's Trash.
        // Not of apps' temporary files: Office deletes its "~$" file each time a document closes.
        let leaf = self.leaf.to_bytes();
        if !leaf.starts_with(b"~$") && !leaf.to_ascii_lowercase().ends_with(b".tmp") {
            match crate::agent_console::host_pasteboard::trash::move_to_trash(&self.path()?) {
                Err(e) if e.kind() == io::ErrorKind::Unsupported => {} // a volume without one
                done => return done,
            }
        }
        // SAFETY: pinned parent, one validated name, and no recursive directory deletion.
        if unsafe { libc::unlinkat(self.parent.as_raw_fd(), self.leaf.as_ptr(), 0) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
}

/// "<stem> (<label>)<extension>" within the 255 bytes a Mac file name may hold: a long name's stem is
/// cut at a character. Without that, a name of about 80 Korean characters had no room for the label,
/// the copy failed (ENAMETOOLONG), and the Windows edit was lost.
fn conflict_name(stem: &str, label: &str, extension: &str) -> String {
    let mut end = stem.len().min(255usize.saturating_sub(label.len() + 3 + extension.len()));
    while !stem.is_char_boundary(end) {
        end -= 1;
    }
    format!("{} ({label}){extension}", &stem[..end])
}

#[cfg(test)]
#[path = "host_destination_tests.rs"]
mod tests;
