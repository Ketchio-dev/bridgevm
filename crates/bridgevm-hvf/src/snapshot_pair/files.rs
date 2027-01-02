//! The member files of a snapshot: opening, hashing, copying and free space.

use sha2::{Digest, Sha256};
use std::fs::{File, OpenOptions};
use std::io::{self, Read, Write};
use std::os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt};
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};

/// Set by the handler `stop_copies_on_signals` installs. Dying of the signal left an export's
/// partial copy (tens of GB on a backup drive) in its hidden staging folder.
static STOP_REQUESTED: AtomicBool = AtomicBool::new(false);

/// For the helper's create, restore, import and convert commands: SIGINT and SIGTERM (the app's
/// and the CLI's cancel) stop the copy or hash in progress at its next chunk, so the attempt's own
/// error path removes its staging and the command fails. A signal after the copies lets it finish.
pub fn stop_copies_on_signals() {
    extern "C" fn request_stop(_: libc::c_int) {
        STOP_REQUESTED.store(true, Ordering::Relaxed);
    }
    let handler = request_stop as extern "C" fn(libc::c_int);
    for signal in [libc::SIGINT, libc::SIGTERM] {
        // SAFETY: the handler only stores to an atomic, which is async-signal-safe.
        unsafe { libc::signal(signal, handler as libc::sighandler_t) };
    }
}

pub(crate) fn stop_requested() -> io::Result<()> {
    #[cfg(test)]
    let requested = stop_for_test::requested() || STOP_REQUESTED.load(Ordering::Relaxed);
    #[cfg(not(test))]
    let requested = STOP_REQUESTED.load(Ordering::Relaxed);
    if requested {
        return Err(io::Error::other("stopped by a signal"));
    }
    Ok(())
}

/// Bytes copied per read/write when streaming a large disk image.
pub(super) const COPY_CHUNK: usize = 4 * 1024 * 1024;
const HASH_CHUNK: usize = 1024 * 1024;

/// Snapshot members must be regular files, including before their first read.
pub(super) fn open_regular(path: &Path) -> io::Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)?;
    if !file.metadata()?.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "snapshot member must be a regular file",
        ));
    }
    Ok(file)
}

/// Streaming SHA-256, so a disk image tens of gigabytes long is never read
/// into memory. The digest and the reported size come from the same bytes.
pub(super) fn sha256_reader(
    mut reader: impl Read,
    disk_bytes: Option<u64>,
) -> io::Result<(String, u64)> {
    let reporting = disk_bytes.filter(|&size| {
        size > HASH_CHUNK as u64 && std::env::var_os("BRIDGEVM_SNAPSHOT_PROGRESS").is_some()
    });
    // The two checks in restore-saving can interleave. The app adds their
    // increments so neither check can hide the other's progress.
    let steps = std::env::var_os("BRIDGEVM_SNAPSHOT_PROGRESS").is_some_and(|mode| mode == "steps");
    let mut reported = 0;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; HASH_CHUNK];
    let mut bytes = 0;
    loop {
        let n = reader.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        bytes += n as u64;
        if let Some(size) = reporting {
            let percent = (100 * u128::from(bytes) / u128::from(size)).min(99);
            if percent > reported {
                let value = if steps { percent - reported } else { percent };
                let _ = writeln!(io::stderr().lock(), "progress {value}");
                reported = percent;
            }
        }
        stop_requested()?;
    }
    let digest = hasher.finalize();
    if reporting == Some(bytes) {
        let value = if steps { 100 - reported } else { 100 };
        let _ = writeln!(io::stderr().lock(), "progress {value}");
    }
    let hash = digest.iter().map(|b| format!("{b:02x}")).collect();
    Ok((hash, bytes))
}

pub(super) fn sha256_file_and_size(path: &Path) -> io::Result<(String, u64)> {
    let file = open_regular(path)?;
    let disk_bytes = if path.ends_with(super::DISK_NAME) {
        Some(file.metadata()?.len())
    } else {
        None
    };
    sha256_reader(file, disk_bytes)
}

pub(super) fn sha256_file(path: &Path) -> io::Result<String> {
    sha256_file_and_size(path).map(|(hash, _)| hash)
}

/// What an import says when another app's VM wrote to its source during the copy. The app matches
/// the whole sentence (HvfMediaImport.swift).
pub(crate) const SOURCE_CHANGED: &str =
    "The source disk changed during the import, so shut down its VM and try again.";

/// File identity, size and modification time across an import. Tags, permissions and
/// access times can change without affecting an image, so don't compare ctime.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct SourceState(u64, u64, u64, i64, i64);

impl SourceState {
    pub(super) fn at(path: &Path) -> io::Result<Self> {
        Self::of(&open_regular(path)?)
    }

    pub(crate) fn of(file: &File) -> io::Result<Self> {
        let found = file.metadata()?;
        Ok(Self(
            found.dev(),
            found.ino(),
            found.len(),
            found.mtime(),
            found.mtime_nsec(),
        ))
    }
}

/// Copy `src` to `dst` and fsync the result, returning bytes written.
///
/// Streamed rather than read wholesale: a disk image is tens of gigabytes and
/// must not be brought into memory to be copied.
pub(super) fn copy_and_sync(src: &Path, dst: &Path) -> io::Result<u64> {
    copy_or(src, dst, false)
}

/// `copy_and_sync` for a disk another app's VM may write to. Its leases do not stop that app, so
/// a streamed copy is refused if the source changed; a clone holds one moment and is always whole.
pub(super) fn copy_import(src: &Path, dst: &Path) -> io::Result<u64> {
    copy_or(src, dst, true)
}

fn copy_or(src: &Path, dst: &Path, importing: bool) -> io::Result<u64> {
    // Clone first where the filesystem allows it. On APFS this is a
    // copy-on-write reference: the 64 GiB image clones in 2ms and adds no used
    // bytes, where copying it needs minutes and room for a second full copy.
    // That is what lets a restore run on a volume with less free space than
    // the image.
    if clone_file(src, dst).is_some() {
        let cloned = open_regular(dst)?;
        // APFS also clones Finder's Locked flag. Clear it only on the new import so the
        // app can make the copy writable, or remove it if verification or a later step fails.
        #[cfg(target_os = "macos")]
        if importing {
            use std::os::fd::AsRawFd;
            use std::os::macos::fs::MetadataExt;
            let flags = cloned.metadata()?.st_flags();
            if flags & libc::UF_IMMUTABLE != 0 {
                // SAFETY: the open descriptor belongs to the new clone, not the source.
                if unsafe { libc::fchflags(cloned.as_raw_fd(), flags & !libc::UF_IMMUTABLE) } != 0 {
                    return Err(io::Error::last_os_error());
                }
            }
        }
        // Still fsync: the clone is metadata, and the manifest is about to
        // claim these bytes are durable.
        cloned.sync_all()?;
        return Ok(cloned.metadata()?.len());
    }
    // No free-space check against the logical size: the copy stays sparse, so a
    // 256 GiB disk holding 40 GB needs about 40 GB. A volume that does fill up
    // fails the write with ENOSPC, and every caller removes its partial copy.
    // Report the long system disk copy separately from the later hash check.
    let reporting = dst.ends_with(super::DISK_NAME)
        && std::env::var_os("BRIDGEVM_SNAPSHOT_PROGRESS").is_some_and(|mode| mode == "import");
    let mut last = 0;
    let copied = stream(src, dst, importing, |read, expected| {
        if reporting && expected > COPY_CHUNK as u64 {
            let percent = (100 * u128::from(read) / u128::from(expected)).min(99);
            if percent > last {
                let _ = writeln!(io::stderr().lock(), "copied {percent}");
                last = percent;
            }
        }
        Ok(())
    })?;
    if reporting && copied > COPY_CHUNK as u64 {
        let _ = writeln!(io::stderr().lock(), "copied 100");
    }
    Ok(copied)
}

/// The copy taken when cloning is refused, as across volumes. `after_chunk`
/// sees the running total. Tests can stop the copy at the same point as a
/// full volume or a killed process.
///
/// All-zero chunks are skipped, not written, so they stay holes in the copy;
/// holes read back as zeros, so the copy's bytes and hash match the source's.
#[cfg(test)]
pub(super) fn stream_and_sync(
    src: &Path,
    dst: &Path,
    mut after_chunk: impl FnMut(u64) -> io::Result<()>,
) -> io::Result<u64> {
    stream(src, dst, false, |read, _| after_chunk(read))
}

/// `stream_and_sync`, refused if `src` changed while it was read.
#[cfg(test)]
pub(super) fn stream_import(
    src: &Path,
    dst: &Path,
    mut after_chunk: impl FnMut(u64) -> io::Result<()>,
) -> io::Result<u64> {
    stream(src, dst, true, |read, _| after_chunk(read))
}

fn stream(
    src: &Path,
    dst: &Path,
    importing: bool,
    after_chunk: impl FnMut(u64, u64) -> io::Result<()>,
) -> io::Result<u64> {
    let input = File::open(src)?;
    let opened = SourceState::of(&input)?;
    let output = File::create(dst)?;
    let total = copy_contents(&input, &output, after_chunk)?;
    if importing && SourceState::of(&input)? != opened {
        return Err(io::Error::other(SOURCE_CHANGED));
    }
    // Like a clone: a saved VM state names its disk by length and this time.
    output.set_modified(input.metadata()?.modified()?)?;
    output.sync_all()?;
    Ok(total)
}

/// Copy to a new file. Pre-size it so small gaps can stay holes even on APFS.
pub(super) fn copy_contents(
    input: &File,
    output: &File,
    mut after_chunk: impl FnMut(u64, u64) -> io::Result<()>,
) -> io::Result<u64> {
    let source = input.metadata()?;
    let size = source.len();
    let stored = source.blocks().saturating_mul(512);
    output.set_len(size)?;
    let mut buf = vec![0; COPY_CHUNK.min(size as usize)];
    let (mut at, mut end) = if stored < size {
        data_run(input, 0, size)
    } else {
        (0, size)
    };
    // Estimate work from stored blocks only when we can actually skip holes.
    // Counting file offsets instead would jump across most of a fresh VM disk.
    let expected = if (at, end) == (0, size) { size } else { stored };
    let mut read = 0;
    while at < size {
        stop_requested()?;
        if at == end {
            (at, end) = data_run(input, at, size);
            if at == size {
                break;
            }
        }
        let chunk = &mut buf[..(end - at).min(COPY_CHUNK as u64) as usize];
        input.read_exact_at(chunk, at)?;
        if !crate::disk_import::is_zero(chunk) {
            output.write_all_at(chunk, at)?;
        }
        at += chunk.len() as u64;
        read += chunk.len() as u64;
        after_chunk(read, expected)?;
    }
    stop_requested()?;
    Ok(size)
}

/// Find the next stored run. On a filesystem without hole reporting, copy
/// the rest normally. Every read uses its own offset.
fn data_run(input: &File, at: u64, size: u64) -> (u64, u64) {
    use std::os::fd::AsRawFd;
    // SAFETY: lseek borrows the source descriptor and only changes its offset.
    let seek = |from, how| unsafe { libc::lseek(input.as_raw_fd(), from, how) };
    let start = seek(at as libc::off_t, libc::SEEK_DATA);
    if start < 0 {
        return if io::Error::last_os_error().raw_os_error() == Some(libc::ENXIO) {
            (size, size)
        } else {
            (at, size)
        };
    }
    let end = seek(start, libc::SEEK_HOLE);
    if end <= start || (start as u64) < at {
        return (at, size);
    }
    ((start as u64).min(size), (end as u64).min(size))
}

/// Clone `src` to `dst` with APFS copy-on-write, or None if that is not
/// possible here.
///
/// Measured: cloning the 64 GiB Windows image takes 2ms and adds no used
/// bytes, against minutes and a second full copy for a byte-by-byte read and
/// write. None means "fall back to copying" -- a non-APFS volume, a
/// cross-volume destination, or any other refusal from the kernel.
#[cfg(target_os = "macos")]
pub fn clone_file(src: &Path, dst: &Path) -> Option<()> {
    use std::os::unix::ffi::OsStrExt;
    let c_src = std::ffi::CString::new(src.as_os_str().as_bytes()).ok()?;
    let c_dst = std::ffi::CString::new(dst.as_os_str().as_bytes()).ok()?;
    // SAFETY: both strings are valid and NUL-terminated, and clonefile only
    // reads them.
    let rc = unsafe { libc::clonefile(c_src.as_ptr(), c_dst.as_ptr(), 0) };
    (rc == 0).then_some(())
}

/// No copy-on-write clone off macOS; callers fall back to copying.
#[cfg(not(target_os = "macos"))]
pub fn clone_file(_src: &Path, _dst: &Path) -> Option<()> {
    None
}

/// The flag is per process; tests set a per-thread one so parallel tests are unaffected.
#[cfg(test)]
pub(crate) mod stop_for_test {
    use std::cell::Cell;
    thread_local!(static REQUESTED: Cell<bool> = const { Cell::new(false) });
    pub(crate) fn set(requested: bool) {
        REQUESTED.with(|flag| flag.set(requested));
    }
    pub(super) fn requested() -> bool {
        REQUESTED.with(Cell::get)
    }
}
