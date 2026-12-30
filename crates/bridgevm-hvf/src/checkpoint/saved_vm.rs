//! A suspended VM's file: guest RAM, vCPU, GIC and device state.
//!
//! The RAM image starts at a page-aligned offset. Mac saves pack the nonzero
//! blocks; older files use sparse RAM. The state follows, and the header is written
//! last. The file appears under its name only once all of it is durable, so
//! a kill or a power loss while saving leaves no file, or the previous one.
//!
//! The state belongs to the disks as they were at the suspend: each disk's
//! length and modification time is recorded, and a restore onto a disk that
//! anything wrote to since is refused. The UEFI variables file is replaced
//! whole at every stop, so its contents are compared instead.

use super::vm_checkpoint::*;
use std::ffi::OsString;
use std::fs::{self, File, OpenOptions};
use std::io;
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::os::unix::fs::{FileExt, MetadataExt, OpenOptionsExt};
use std::path::{Path, PathBuf};

#[cfg(target_os = "macos")]
mod packed;

const MAGIC: [u8; 8] = *b"BVMSUSP1";
const RAM_OFFSET: u64 = 16 * 1024;
/// The first version's sparse RAM image.
const CHUNK: usize = 64 * 1024;
const THREADS: usize = 4;
/// Registers, the GIC and the devices with their frame pixels: far below this.
const MAX_STATE: u64 = 1 << 30;

/// What tells whether a disk was written since the suspend.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct DiskStamp {
    pub len: u64,
    pub modified_s: i64,
    pub modified_ns: i64,
}

impl DiskStamp {
    pub fn of(path: &Path) -> io::Result<Self> {
        let meta = fs::metadata(path)?;
        Ok(Self {
            len: meta.len(),
            modified_s: meta.mtime(),
            modified_ns: meta.mtime_nsec(),
        })
    }
}

/// Where a save writes until it is whole.
pub fn staged_path(path: &Path) -> PathBuf {
    path.with_extension("saving")
}

/// The SHA-256 of a small file's contents.
pub fn file_digest(path: &Path) -> io::Result<[u8; 32]> {
    use sha2::{Digest, Sha256};
    Ok(Sha256::digest(fs::read(path)?).into())
}

/// Everything but RAM.
#[derive(Debug, Clone)]
pub struct SavedVm {
    /// The VM's CPUs, RAM size and devices, as text: a restore needs the same.
    pub shape: String,
    pub disks: Vec<DiskStamp>,
    /// The disc image in the drive; its stamp is among `disks`.
    pub disc: Option<PathBuf>,
    /// `file_digest` of the UEFI variables file.
    pub vars: [u8; 32],
    /// The guest's counter when it stopped.
    pub guest_count: u64,
    /// By CPU index; `None` for a CPU that is off.
    pub vcpus: Vec<Option<VcpuRegisterBundle>>,
    pub gic: Vec<u8>,
    pub devices: Vec<u8>,
}

impl SavedVm {
    pub(super) fn encode(&self) -> Vec<u8> {
        let mut out = StateWriter::new();
        out.write_blob(self.shape.as_bytes());
        out.write_u32(self.disks.len() as u32);
        for disk in &self.disks {
            out.write_u64(disk.len);
            out.write_u64(disk.modified_s as u64);
            out.write_u64(disk.modified_ns as u64);
        }
        out.write_blob(
            self.disc
                .as_deref()
                .map_or(&[], |path| path.as_os_str().as_bytes()),
        );
        out.write_blob(&self.vars);
        out.write_u64(self.guest_count);
        out.write_u32(self.vcpus.len() as u32);
        for vcpu in &self.vcpus {
            out.write_bool(vcpu.is_some());
        }
        let on: Vec<_> = self.vcpus.iter().flatten().cloned().collect();
        out.write_blob(&encode_vcpus(&on));
        out.write_blob(&self.gic);
        out.write_blob(&self.devices);
        out.into_inner()
    }

    fn decode(bytes: &[u8]) -> io::Result<Self> {
        let mut input = Cursor::new(bytes);
        let shape =
            String::from_utf8(input.blob()?).map_err(|_| invalid("the VM shape is not text"))?;
        let mut disks = Vec::new();
        for _ in 0..input.u32()? {
            disks.push(DiskStamp {
                len: input.u64()?,
                modified_s: input.u64()? as i64,
                modified_ns: input.u64()? as i64,
            });
        }
        let disc = Some(input.blob()?)
            .filter(|path| !path.is_empty())
            .map(|path| PathBuf::from(OsString::from_vec(path)));
        let vars = input
            .blob()?
            .try_into()
            .map_err(|_| invalid("the UEFI variables' digest has another size"))?;
        let guest_count = input.u64()?;
        let mut on = Vec::new();
        for _ in 0..input.u32()? {
            on.push(input.u8()? != 0);
        }
        let mut states = decode_vcpus(&input.blob()?)?.into_iter();
        let vcpus: Vec<_> = on
            .iter()
            .map(|&on| on.then(|| states.next()).flatten())
            .collect();
        if on
            .iter()
            .zip(&vcpus)
            .any(|(&on, state)| on != state.is_some())
            || states.next().is_some()
        {
            return Err(invalid("the vCPU states do not match the CPUs"));
        }
        let saved = Self {
            shape,
            disks,
            disc,
            vars,
            guest_count,
            vcpus,
            gic: input.blob()?,
            devices: input.blob()?,
        };
        if !input.is_finished() {
            return Err(invalid("trailing bytes after the VM state"));
        }
        Ok(saved)
    }

    /// Write this state and `ram` durably to `path`. On an error nothing is
    /// left behind: the VM runs on, ahead of what was saved.
    pub fn save(&self, path: &Path, ram: &[u8]) -> io::Result<()> {
        self.save_with_progress(path, ram, |_| {})
    }

    /// The percentage describes guest memory only. At 100 the file still has
    /// to be synced and published. Workers may report intermediate values out of order.
    pub fn save_with_progress(
        &self,
        path: &Path,
        ram: &[u8],
        progress: impl Fn(u8) + Sync,
    ) -> io::Result<()> {
        let parent = nonempty_parent(path);
        let staged = staged_path(path);
        // What a killed save left; one VM process at a time owns this path.
        remove_if_present(&staged)?;
        let result = self.write_to(&staged, ram, &progress).and_then(|()| {
            fs::rename(&staged, path)?;
            sync_directory(parent).or_else(|error| {
                // One that can't be removed is whole, and right as long as the VM stops with it.
                fs::remove_file(path).map_or(Ok(()), |()| Err(error))
            })
        });
        if result.is_err() {
            let _ = fs::remove_file(&staged);
        }
        result
    }

    fn write_to(
        &self,
        staged: &Path,
        ram: &[u8],
        progress: &(impl Fn(u8) + Sync),
    ) -> io::Result<()> {
        // The guest's memory holds its secrets: only the user may read it.
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(staged)?;
        progress(0);
        #[cfg(target_os = "macos")]
        let (magic, state_offset, state, digest) = {
            let mut state = self.encode();
            let (offset, digest) = packed::write(&file, ram, &mut state, progress)?;
            (packed::MAGIC, offset, state, digest)
        };
        #[cfg(not(target_os = "macos"))]
        let (magic, state_offset, state) = {
            let state = self.encode();
            let offset = RAM_OFFSET + ram.len() as u64;
            file.set_len(offset + state.len() as u64)?;
            let piece = ram.len().div_ceil(THREADS).max(1).next_multiple_of(CHUNK);
            in_parallel(ram.chunks(piece), |worker, part| {
                for (i, chunk) in part.chunks(CHUNK).enumerate() {
                    if !is_zero(chunk) {
                        file.write_all_at(chunk, RAM_OFFSET + (worker * piece + i * CHUNK) as u64)?;
                    }
                }
                Ok(())
            })?;
            (MAGIC, offset, state)
        };
        file.write_all_at(&state, state_offset)?;
        let mut header = Vec::from(magic);
        header.extend((ram.len() as u64).to_le_bytes());
        header.extend((state.len() as u64).to_le_bytes());
        #[cfg(target_os = "macos")]
        {
            header.extend(state_offset.to_le_bytes());
            header.extend(digest);
            header.extend(packed::state_digest(&header, &state));
        }
        file.write_all_at(&header, 0)?;
        progress(100);
        file.sync_all()
    }
}

/// An opened suspend file: its state, and RAM still to be read.
#[derive(Debug)]
pub struct SavedVmFile {
    pub state: SavedVm,
    file: File,
    ram_len: u64,
    #[cfg(target_os = "macos")]
    packed: Option<packed::Index>,
}

impl SavedVmFile {
    pub fn open(path: &Path) -> io::Result<Self> {
        Self::from_file(File::open(path)?)
    }

    /// Check an offline snapshot without allocating a guest. Older files have no checksums.
    pub fn verify_memory(path: &Path) -> io::Result<bool> {
        let file = OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)?;
        if !file.metadata()?.is_file() {
            return Err(invalid("missing saved memory"));
        }
        let saved = Self::from_file(file)?;
        #[cfg(target_os = "macos")]
        if let Some(index) = &saved.packed {
            return index.verify(&saved.file);
        }
        drop(saved);
        Ok(false)
    }

    fn from_file(file: File) -> io::Result<Self> {
        let mut header = [0u8; 96];
        file.read_exact_at(&mut header, 0)?;
        let word = |at: usize| u64::from_le_bytes(header[at..at + 8].try_into().unwrap());
        let (ram_len, state_len) = (word(8), word(16));
        let invalid_file = || invalid("not a suspended VM this version of BridgeVM can read");
        let raw_end = RAM_OFFSET.checked_add(ram_len).ok_or_else(invalid_file)?;
        let state_offset = match &header[..8] {
            #[cfg(target_os = "macos")]
            magic if magic == packed::MAGIC => word(24),
            magic if magic == MAGIC => raw_end,
            _ => return Err(invalid_file()),
        };
        if state_len > MAX_STATE
            || !(RAM_OFFSET..=raw_end).contains(&state_offset)
            || state_offset.checked_add(state_len) != Some(file.metadata()?.len())
        {
            return Err(invalid_file());
        }
        let mut state = vec![0u8; state_len as usize];
        file.read_exact_at(&mut state, state_offset)?;
        #[cfg(target_os = "macos")]
        let packed = (header[..8] == packed::MAGIC)
            .then(|| packed::Index::take(&mut state, ram_len, state_offset, &header))
            .transpose()?;
        Ok(Self {
            state: SavedVm::decode(&state)?,
            file,
            ram_len,
            #[cfg(target_os = "macos")]
            packed,
        })
    }

    /// Fill the caller's zeroed RAM. Empty blocks and sparse holes stay untouched.
    pub fn read_ram(&self, ram: &mut [u8]) -> io::Result<()> {
        if ram.len() as u64 != self.ram_len {
            return Err(invalid("the VM's memory size changed"));
        }
        #[cfg(target_os = "macos")]
        if let Some(index) = &self.packed {
            return index.read(&self.file, ram);
        }
        let piece = ram.len().div_ceil(THREADS).max(1).next_multiple_of(CHUNK);
        in_parallel(ram.chunks_mut(piece), |worker, part| {
            let base = worker * piece;
            let mut at = base;
            while let Some((start, end)) = self.next_data(at, base + part.len())? {
                self.file.read_exact_at(
                    &mut part[start - base..end - base],
                    RAM_OFFSET + start as u64,
                )?;
                at = end;
            }
            Ok(())
        })
    }

    /// The next stretch of RAM from `at` up to `end` that the file holds data
    /// for. A filesystem without holes reports everything as data.
    fn next_data(&self, at: usize, end: usize) -> io::Result<Option<(usize, usize)>> {
        use std::os::fd::AsRawFd;
        if at >= end {
            return Ok(None);
        }
        let seek = |from: usize, whence| {
            // SAFETY: a plain lseek on an open descriptor. It moves the shared
            // file offset, which nothing here uses: every read is a pread.
            let found = unsafe {
                libc::lseek(
                    self.file.as_raw_fd(),
                    (RAM_OFFSET + from as u64) as libc::off_t,
                    whence,
                )
            };
            if found >= 0 {
                return Ok(Some((found as u64).saturating_sub(RAM_OFFSET) as usize));
            }
            match io::Error::last_os_error() {
                error if error.raw_os_error() == Some(libc::ENXIO) => Ok(None),
                error => Err(error),
            }
        };
        let Some(start) = seek(at, libc::SEEK_DATA)?.filter(|&start| start < end) else {
            return Ok(None);
        };
        let start = start.max(at);
        let stop = seek(start, libc::SEEK_HOLE)?.unwrap_or(end).min(end);
        Ok(Some((start, stop.max(start + 1))))
    }
}

/// Remove a suspend file for good: after this returns, no crash brings it back.
/// On an error it is still there. Renamed first, as an unlink can't be undone;
/// a leftover under the staged name is never resumed and goes at the next start.
pub fn discard(path: &Path) -> io::Result<()> {
    let staged = staged_path(path);
    match fs::rename(path, &staged) {
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
        renamed => renamed?,
    }
    if let Err(error) = sync_directory(nonempty_parent(path)) {
        let _ = fs::rename(&staged, path);
        return Err(error);
    }
    let _ = fs::remove_file(&staged);
    Ok(())
}

fn remove_if_present(path: &Path) -> io::Result<()> {
    match fs::remove_file(path) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => Err(error),
        _ => Ok(()),
    }
}

fn is_zero(chunk: &[u8]) -> bool {
    // SAFETY: every bit pattern is a valid u64.
    let (head, words, tail) = unsafe { chunk.align_to::<u64>() };
    head.iter().chain(tail).all(|&byte| byte == 0)
        && words
            .chunks(512)
            .all(|words| words.iter().fold(0, |all, word| all | word) == 0)
}

/// Join all workers, even if a write to a full disk fails.
fn in_parallel<T: Send>(
    pieces: impl Iterator<Item = T>,
    work: impl Fn(usize, T) -> io::Result<()> + Sync,
) -> io::Result<()> {
    let work = &work;
    std::thread::scope(|scope| {
        let threads: Vec<_> = pieces
            .enumerate()
            .map(|(i, piece)| scope.spawn(move || work(i, piece)))
            .collect();
        let mut result = Ok(());
        for thread in threads {
            result = result.and(thread.join().expect("RAM copy thread"));
        }
        result
    })
}
