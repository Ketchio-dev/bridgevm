//! A suspended VM's file: guest RAM, vCPU, GIC and device state.
//!
//! The RAM image sits at a page-aligned offset with holes where the guest's
//! pages are zero; the encoded state follows it, and the header is written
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

const MAGIC: [u8; 8] = *b"BVMSUSP1";
const RAM_OFFSET: u64 = 16 * 1024;
/// RAM is scanned for zeros, and written, in pieces of this size.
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
    fn encode(&self) -> Vec<u8> {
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
        let parent = nonempty_parent(path);
        let staged = staged_path(path);
        // What a killed save left; one VM process at a time owns this path.
        remove_if_present(&staged)?;
        let result = self.write_to(&staged, ram).and_then(|()| {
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

    fn write_to(&self, staged: &Path, ram: &[u8]) -> io::Result<()> {
        // The guest's memory holds its secrets: only the user may read it.
        let file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(staged)?;
        let state = self.encode();
        let state_offset = RAM_OFFSET + ram.len() as u64;
        file.set_len(state_offset + state.len() as u64)?;
        in_parallel(ram.len(), |range| {
            for start in range.step_by(CHUNK) {
                let chunk = &ram[start..(start + CHUNK).min(ram.len())];
                if !is_zero(chunk) {
                    file.write_all_at(chunk, RAM_OFFSET + start as u64)?;
                }
            }
            Ok(())
        })?;
        file.write_all_at(&state, state_offset)?;
        let mut header = Vec::from(MAGIC);
        header.extend((ram.len() as u64).to_le_bytes());
        header.extend((state.len() as u64).to_le_bytes());
        file.write_all_at(&header, 0)?;
        file.sync_all()
    }
}

/// An opened suspend file: its state, and RAM still to be read.
#[derive(Debug)]
pub struct SavedVmFile {
    pub state: SavedVm,
    file: File,
    ram_len: u64,
}

impl SavedVmFile {
    pub fn open(path: &Path) -> io::Result<Self> {
        let file = File::open(path)?;
        let mut header = [0u8; 24];
        file.read_exact_at(&mut header, 0)?;
        let word = |at: usize| u64::from_le_bytes(header[at..at + 8].try_into().unwrap());
        let (ram_len, state_len) = (word(8), word(16));
        let state_offset = RAM_OFFSET.checked_add(ram_len);
        if header[..8] != MAGIC
            || state_len > MAX_STATE
            || state_offset.and_then(|at| at.checked_add(state_len)) != Some(file.metadata()?.len())
        {
            return Err(invalid(
                "not a suspended VM this version of BridgeVM can read",
            ));
        }
        let mut state = vec![0u8; state_len as usize];
        file.read_exact_at(&mut state, RAM_OFFSET + ram_len)?;
        Ok(Self {
            state: SavedVm::decode(&state)?,
            file,
            ram_len,
        })
    }

    /// Fill `ram`, which the caller has zeroed: pages that were zero are
    /// holes in the file and stay untouched.
    pub fn read_ram(&self, ram: &mut [u8]) -> io::Result<()> {
        if ram.len() as u64 != self.ram_len {
            return Err(invalid("the VM's memory size changed"));
        }
        let base = ram.as_mut_ptr() as usize;
        let len = ram.len();
        in_parallel(len, |range| {
            let mut at = range.start;
            while let Some((start, end)) = self.next_data(at, range.end)? {
                // SAFETY: start..end lies in this thread's own range of `ram`,
                // which is borrowed mutably for the whole call.
                let part = unsafe {
                    std::slice::from_raw_parts_mut((base + start) as *mut u8, end - start)
                };
                self.file.read_exact_at(part, RAM_OFFSET + start as u64)?;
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

/// Run `work` over `0..len` in CHUNK-aligned pieces on a few threads.
fn in_parallel(
    len: usize,
    work: impl Fn(std::ops::Range<usize>) -> io::Result<()> + Sync,
) -> io::Result<()> {
    let piece = len.div_ceil(THREADS).next_multiple_of(CHUNK);
    let work = &work;
    std::thread::scope(|scope| {
        let threads: Vec<_> = (0..len)
            .step_by(piece.max(1))
            .map(|start| scope.spawn(move || work(start..(start + piece).min(len))))
            .collect();
        let mut result = Ok(());
        for thread in threads {
            result = result.and(thread.join().expect("RAM copy thread"));
        }
        result
    })
}
