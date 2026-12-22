//! Namespace identity (NSID/NGUID/EUI64/UUID) and per-namespace backend routing, sizing, and media surface.

use super::*;
use std::io;
use std::path::Path;

/// The primary namespace's identifier (NSID 1).
pub const NSID: u32 = 1;

/// Optional second namespace (NSID 2), used as a blank Windows install target
/// alongside the NSID-1 installer source.
pub const NSID2: u32 = 2;

/// The user's data disks follow, from NSID 3 on, whether or not NSID 2 is there.
pub(crate) const FIRST_DATA_NSID: u32 = 3;

/// Data disks one VM can have.
pub const MAX_DATA_DISKS: usize = 8;

pub(crate) const NS_EUI64: [u8; 8] = *b"BVMNVME1";

pub(crate) const NS_NGUID: [u8; 16] = *b"BridgeVM-NVMeNS1";

pub(crate) const NS_UUID: [u8; 16] = [
    0x42, 0x56, 0x4d, 0x00, 0x20, 0x26, 0x06, 0x20, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01,
];

pub(crate) const NS2_EUI64: [u8; 8] = *b"BVMNVME2";

pub(crate) const NS2_NGUID: [u8; 16] = *b"BridgeVM-NVMeNS2";

pub(crate) const NS2_UUID: [u8; 16] = [
    0x42, 0x56, 0x4d, 0x00, 0x20, 0x26, 0x06, 0x20, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02,
];

/// Per-namespace stable identifiers (NGUID, EUI64, UUID): the last byte tells
/// them apart, as a digit from "1" on for the first two.
pub(crate) fn namespace_identifiers(nsid: u32) -> ([u8; 16], [u8; 8], [u8; 16]) {
    match nsid {
        NSID2 => (NS2_NGUID, NS2_EUI64, NS2_UUID),
        FIRST_DATA_NSID.. => {
            let (mut nguid, mut eui64, mut uuid) = (NS_NGUID, NS_EUI64, NS_UUID);
            nguid[15] = b'0'.wrapping_add(nsid as u8);
            eui64[7] = b'0'.wrapping_add(nsid as u8);
            uuid[15] = nsid as u8;
            (nguid, eui64, uuid)
        }
        _ => (NS_NGUID, NS_EUI64, NS_UUID),
    }
}

/// The data-disk index of `nsid`.
fn data_index(nsid: u32) -> Option<usize> {
    nsid.checked_sub(FIRST_DATA_NSID)
        .map(|index| index as usize)
}

pub(crate) fn second_namespace_missing() -> io::Error {
    io::Error::new(io::ErrorKind::NotFound, "NVMe NSID 2 is not attached")
}

impl NvmeController {
    /// Attach a blank NSID-2 target namespace backed by `disk_bytes` of in-memory
    /// storage (rounded to a whole LBA). Windows sees a second, empty disk.
    pub fn attach_second_namespace(&mut self, disk_bytes: usize) {
        self.restart_flush_worker();
        self.disk2 = Some(DiskBackend::memory(vec![0u8; rounded_disk_len(disk_bytes)]));
    }

    /// Attach an NSID-2 target namespace backed by a host raw file (see
    /// [`Self::with_raw_file`] for the `write_back` semantics).
    pub fn attach_second_namespace_raw_file(
        &mut self,
        path: impl AsRef<Path>,
        write_back: bool,
    ) -> io::Result<()> {
        self.restart_flush_worker();
        self.disk2 = Some(DiskBackend::raw_file(path, write_back)?);
        Ok(())
    }

    /// Whether an NSID-2 target namespace is attached.
    pub fn has_second_namespace(&self) -> bool {
        self.disk2.is_some()
    }

    /// Attach a data disk backed by a host raw file as the next namespace from
    /// NSID 3 on, and return its NSID. Guest writes go to the file.
    pub fn attach_data_disk(&mut self, path: impl AsRef<Path>) -> io::Result<u32> {
        if self.data_disks.len() >= MAX_DATA_DISKS {
            return Err(io::Error::other("too many data disks"));
        }
        let disk = DiskBackend::raw_file(path, true)?;
        self.restart_flush_worker();
        self.data_disks.push(disk);
        Ok(FIRST_DATA_NSID + self.data_disks.len() as u32 - 1)
    }

    /// Make every data disk durable (VM exit), after the writes in flight. All
    /// are tried; the first failure is the result.
    pub fn flush_data_disks(&mut self) -> io::Result<()> {
        self.wait_for_flushes();
        let mut result = Ok(());
        for disk in &mut self.data_disks {
            result = result.and(disk.flush_durable());
        }
        result
    }

    /// The highest active NSID. Others below it can be inactive.
    pub(crate) fn namespace_count(&self) -> u32 {
        if let Some(nsid) = self.disc.nsid() {
            nsid
        } else if !self.data_disks.is_empty() {
            FIRST_DATA_NSID + self.data_disks.len() as u32 - 1
        } else if self.disk2.is_some() {
            2
        } else {
            1
        }
    }

    /// Immutable backing store for `nsid`, if that namespace is active.
    pub(crate) fn backend_for_nsid(&self, nsid: u32) -> Option<&DiskBackend> {
        match nsid {
            NSID => Some(&self.disk),
            NSID2 => self.disk2.as_ref(),
            _ => self
                .data_disks
                .get(data_index(nsid)?)
                .or_else(|| self.disc.disk(nsid)),
        }
    }

    /// Mutable backing store for `nsid`, if that namespace is active.
    pub(crate) fn backend_for_nsid_mut(&mut self, nsid: u32) -> Option<&mut DiskBackend> {
        match nsid {
            NSID => Some(&mut self.disk),
            NSID2 => self.disk2.as_mut(),
            _ => self
                .data_disks
                .get_mut(data_index(nsid)?)
                .or_else(|| self.disc.disk_mut(nsid)),
        }
    }

    /// Block count for a specific namespace.
    pub(crate) fn block_count_for(&self, nsid: u32) -> u64 {
        self.backend_for_nsid(nsid)
            .map(|b| b.byte_len() / LBA_SIZE as u64)
            .unwrap_or(0)
    }

    /// Snapshot of the current disk image, including guest writes that have been
    /// processed through the NVMe queues. This is only available for the small
    /// in-memory backend used by unit tests and ad-hoc media.
    pub fn disk_image(&self) -> &[u8] {
        self.disk
            .memory_image()
            .expect("NVMe disk image is host-file backed; export it instead")
    }

    /// Snapshot view for callers that need to distinguish memory-backed media
    /// from large host-file-backed media.
    pub fn disk_image_if_memory(&self) -> Option<&[u8]> {
        self.disk.memory_image()
    }

    pub fn second_namespace_disk_image_if_memory(&self) -> Option<&[u8]> {
        self.disk2.as_ref().and_then(DiskBackend::memory_image)
    }

    /// Export the full current disk image to `path`, applying any sparse overlay
    /// writes on top of the source raw file.
    pub fn export_disk_image(&mut self, path: impl AsRef<Path>) -> io::Result<u64> {
        self.wait_for_flushes();
        self.disk.export_to_path(path)
    }

    pub fn export_second_namespace_disk_image(
        &mut self,
        path: impl AsRef<Path>,
    ) -> io::Result<u64> {
        self.wait_for_flushes();
        self.disk2
            .as_mut()
            .ok_or_else(second_namespace_missing)?
            .export_to_path(path)
    }

    /// Make host-file-backed write-through media durable (VM exit), after
    /// the writes in flight.
    pub fn flush_disk(&mut self) -> io::Result<()> {
        self.wait_for_flushes();
        self.disk.flush_durable()
    }

    pub fn flush_second_namespace_disk(&mut self) -> io::Result<()> {
        self.wait_for_flushes();
        self.disk2
            .as_mut()
            .ok_or_else(second_namespace_missing)?
            .flush_durable()
    }

    /// Current byte length of the backing disk.
    pub fn disk_len(&self) -> u64 {
        self.disk.byte_len()
    }

    pub fn second_namespace_disk_len(&self) -> Option<u64> {
        self.disk2.as_ref().map(DiskBackend::byte_len)
    }

    /// Number of `LBA_SIZE`-byte logical blocks in the backing disk.
    pub fn block_count(&self) -> u64 {
        self.disk.byte_len() / LBA_SIZE as u64
    }
}
