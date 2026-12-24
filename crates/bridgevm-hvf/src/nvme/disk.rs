//! Host-side block backing store: in-memory and raw-file with COW overlay, range validation, flush, export.

use super::*;
use std::collections::BTreeMap;
use std::fs::{File, OpenOptions};
use std::io::{self, Write};
// Positional I/O: seek mutates the description's shared offset, so two paths
// on the same File race even when each is correct. *_at carry it per call.
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::sync::Arc;

pub(crate) fn rounded_disk_len(bytes: usize) -> usize {
    bytes.div_ceil(LBA_SIZE) * LBA_SIZE
}

pub(crate) const FILE_OVERLAY_CHUNK_SIZE: u64 = PAGE_SIZE_U64;

/// Copy-on-write overlay ceiling. Larger than any read-only boot writes in
/// practice (tens of megabytes) and far below a run's host RAM, so hitting it
/// means something is wrong rather than merely busy.
const DEFAULT_OVERLAY_QUOTA_BYTES: u64 = 2 * 1024 * 1024 * 1024;

pub(crate) const EXPORT_CHUNK_SIZE: usize = 1024 * 1024;

#[derive(Debug)]
pub(crate) enum DiskBackend {
    Memory(Vec<u8>),
    RawFile(RawFileDisk),
    /// A disc image, read-only (disc.rs).
    Iso(super::iso_volume::IsoDisk),
}

#[derive(Debug)]
pub(crate) struct RawFileDisk {
    /// Shared with READs, WRITEs and Deallocates that run without the
    /// platform lock (unlocked_io.rs).
    pub(crate) file: Arc<File>,
    pub(crate) len: u64,
    pub(crate) overlay: BTreeMap<u64, Vec<u8>>,
    /// Ceiling on the overlay; see DEFAULT_OVERLAY_QUOTA_BYTES.
    pub(crate) overlay_quota_bytes: u64,
    pub(crate) overlay_bytes: u64,
    pub(crate) write_back: bool,
    #[cfg(test)]
    pub(crate) sync_failure: Option<io::ErrorKind>,
    #[cfg(test)]
    pub(crate) sync_attempts: usize,
    #[cfg(test)]
    pub(crate) overlay_backing_reads: usize,
}

impl DiskBackend {
    pub(crate) fn memory(mut disk: Vec<u8>) -> Self {
        let len = rounded_disk_len(disk.len());
        disk.resize(len, 0);
        Self::Memory(disk)
    }

    pub(crate) fn raw_file(path: impl AsRef<Path>, write_back: bool) -> io::Result<Self> {
        let path = path.as_ref();
        let file = OpenOptions::new().read(true).write(write_back).open(path)?;
        let len = file.metadata()?.len();
        if len % LBA_SIZE as u64 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!(
                    "{} is {len} bytes, not a multiple of the {LBA_SIZE}-byte NVMe LBA size",
                    path.display()
                ),
            ));
        }
        Ok(Self::RawFile(RawFileDisk {
            file: Arc::new(file),
            len,
            overlay: BTreeMap::new(),
            overlay_quota_bytes: DEFAULT_OVERLAY_QUOTA_BYTES,
            overlay_bytes: 0,
            write_back,
            #[cfg(test)]
            sync_failure: None,
            #[cfg(test)]
            sync_attempts: 0,
            #[cfg(test)]
            overlay_backing_reads: 0,
        }))
    }

    pub(crate) fn byte_len(&self) -> u64 {
        match self {
            Self::Memory(disk) => disk.len() as u64,
            Self::RawFile(disk) => disk.len,
            Self::Iso(disk) => disk.byte_len(),
        }
    }

    pub(crate) fn memory_image(&self) -> Option<&[u8]> {
        match self {
            Self::Memory(disk) => Some(disk),
            Self::RawFile(_) | Self::Iso(_) => None,
        }
    }

    pub(crate) fn read_at(&mut self, offset: u64, len: usize) -> io::Result<Vec<u8>> {
        let mut out = vec![0u8; len];
        self.read_at_into(offset, &mut out)?;
        Ok(out)
    }

    /// Read `dst.len()` bytes at `offset` directly into `dst`. Both backends are
    /// bounds-checked against the namespace size, so a guest-supplied range that
    /// runs past the image is rejected rather than reading adjacent bytes. This is
    /// the coalesced data-path primitive: the NVMe engine issues one call per
    /// physically-contiguous guest segment (often the whole transfer) instead of
    /// one allocation + `pread` per 4 KiB PRP page.
    pub(crate) fn read_at_into(&mut self, offset: u64, dst: &mut [u8]) -> io::Result<()> {
        self.validate_range(offset, dst.len())?;
        match self {
            Self::Memory(disk) => {
                let start = offset as usize;
                dst.copy_from_slice(&disk[start..start + dst.len()]);
                Ok(())
            }
            Self::RawFile(disk) => disk.read_at_into(offset, dst),
            Self::Iso(disk) => disk.read_at_into(offset, dst),
        }
    }

    pub(crate) fn write_at(&mut self, offset: u64, data: &[u8]) -> io::Result<()> {
        self.validate_range(offset, data.len())?;
        match self {
            Self::Memory(disk) => {
                let start = offset as usize;
                disk[start..start + data.len()].copy_from_slice(data);
                Ok(())
            }
            Self::RawFile(disk) => disk.write_at(offset, data),
            Self::Iso(_) => Err(io::ErrorKind::ReadOnlyFilesystem.into()),
        }
    }

    /// Write the current image, overlay included, to `out`.
    pub(crate) fn export_into(&mut self, out: &mut dyn Write) -> io::Result<u64> {
        let len = self.byte_len();
        let mut offset = 0u64;
        while offset < len {
            let chunk_len = (len - offset).min(EXPORT_CHUNK_SIZE as u64) as usize;
            let chunk = self.read_at(offset, chunk_len)?;
            out.write_all(&chunk)?;
            offset += chunk_len as u64;
        }
        Ok(len)
    }

    /// Sync for a guest FLUSH or FUA write run inline: durable unless the
    /// mode is fast (`flush_mode::sync_inline`).
    pub(crate) fn flush(&mut self) -> io::Result<()> {
        self.flush_with(false)
    }

    /// Host-side sync (clean shutdown, VM exit): always `F_FULLFSYNC`.
    pub(crate) fn flush_durable(&mut self) -> io::Result<()> {
        self.flush_with(true)
    }

    fn flush_with(&mut self, durable: bool) -> io::Result<()> {
        match self {
            Self::Memory(_) | Self::Iso(_) => Ok(()),
            Self::RawFile(disk) => disk.flush(durable),
        }
    }

    pub(crate) fn validate_range(&self, offset: u64, len: usize) -> io::Result<()> {
        let end = offset.checked_add(len as u64).ok_or_else(|| {
            io::Error::new(io::ErrorKind::InvalidInput, "NVMe disk range overflows")
        })?;
        if end > self.byte_len() {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                format!(
                    "NVMe disk range {offset:#x}..{end:#x} exceeds image size {:#x}",
                    self.byte_len()
                ),
            ));
        }
        Ok(())
    }
}

impl RawFileDisk {
    /// Make prior write-through writes durable on the backing storage. A
    /// read-only raw backend keeps guest writes in its volatile COW overlay, so
    /// it has no host-file data to synchronize.
    pub(crate) fn flush(&mut self, durable: bool) -> io::Result<()> {
        if !self.write_back {
            return Ok(());
        }

        #[cfg(test)]
        {
            self.sync_attempts += 1;
            if let Some(kind) = self.sync_failure {
                return Err(io::Error::new(kind, "injected raw-file sync failure"));
            }
        }

        super::flush_mode::sync_inline(&self.file, durable)
    }

    /// Read `dst.len()` bytes at `offset`: one `pread` of the whole span from the
    /// backing file, then the sparse write overlay merged on top. Merging over the
    /// whole span (rather than page-by-page) keeps the coalesced read a single
    /// syscall while preserving the COW-overlay read semantics exactly.
    pub(crate) fn read_at_into(&mut self, offset: u64, dst: &mut [u8]) -> io::Result<()> {
        if dst.is_empty() {
            return Ok(());
        }
        let end = offset + dst.len() as u64;
        self.file.read_exact_at(dst, offset)?;
        let overlay_start = offset.saturating_sub(FILE_OVERLAY_CHUNK_SIZE - 1);
        for (&chunk_base, chunk) in self.overlay.range(overlay_start..end) {
            let chunk_end = chunk_base + chunk.len() as u64;
            if chunk_end <= offset {
                continue;
            }
            let copy_start = offset.max(chunk_base);
            let copy_end = end.min(chunk_end);
            let src = (copy_start - chunk_base) as usize;
            let dst_off = (copy_start - offset) as usize;
            let copy_len = (copy_end - copy_start) as usize;
            dst[dst_off..dst_off + copy_len].copy_from_slice(&chunk[src..src + copy_len]);
        }
        Ok(())
    }

    pub(crate) fn write_at(&mut self, offset: u64, data: &[u8]) -> io::Result<()> {
        if data.is_empty() {
            return Ok(());
        }
        if self.write_back {
            #[cfg(test)]
            crate::nvme::disk_full::faults::check(
                std::os::fd::AsRawFd::as_raw_fd(&*self.file),
                crate::nvme::disk_full::faults::Op::Write,
            )?;
            self.file.write_all_at(data, offset)?;
            return Ok(());
        }

        let mut copied = 0usize;
        while copied < data.len() {
            let abs = offset + copied as u64;
            let chunk_base = (abs / FILE_OVERLAY_CHUNK_SIZE) * FILE_OVERLAY_CHUNK_SIZE;
            let chunk_len = self.chunk_len(chunk_base)?;
            let chunk_off = (abs - chunk_base) as usize;
            let copy_len = (data.len() - copied).min(chunk_len - chunk_off);

            if !self.overlay.contains_key(&chunk_base) {
                let projected = self.overlay_bytes + chunk_len as u64;
                if projected > self.overlay_quota_bytes {
                    return Err(io::Error::new(
                        io::ErrorKind::OutOfMemory,
                        format!(
                            "copy-on-write overlay would reach {projected} bytes, over the {} byte quota",
                            self.overlay_quota_bytes
                        ),
                    ));
                }
                let mut chunk = vec![0u8; chunk_len];
                if chunk_off != 0 || copy_len != chunk_len {
                    #[cfg(test)]
                    {
                        self.overlay_backing_reads += 1;
                    }
                    self.file.read_exact_at(&mut chunk, chunk_base)?;
                }
                self.overlay.insert(chunk_base, chunk);
                self.overlay_bytes = projected;
            }
            let chunk = self.overlay.get_mut(&chunk_base).unwrap();
            chunk[chunk_off..chunk_off + copy_len]
                .copy_from_slice(&data[copied..copied + copy_len]);
            copied += copy_len;
        }
        Ok(())
    }

    pub(crate) fn chunk_len(&self, chunk_base: u64) -> io::Result<usize> {
        if chunk_base >= self.len {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "overlay chunk starts past the NVMe image",
            ));
        }
        Ok((self.len - chunk_base).min(FILE_OVERLAY_CHUNK_SIZE) as usize)
    }
}
