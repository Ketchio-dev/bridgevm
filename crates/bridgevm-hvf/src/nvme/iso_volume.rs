//! A disc image as a read-only disk Windows can open.
//!
//! Windows ignores a CD file system on an NVMe disk, so the disk holds one
//! exFAT volume with the image as its only file, `disc.iso`, which Guest Tools
//! mounts as a DVD drive. The volume's structures are generated in memory and
//! the file's contents are read from the image, so nothing is copied.

use super::*;
use std::fs::File;
use std::io;
use std::os::unix::fs::FileExt;
use std::path::Path;
use std::sync::Arc;

const SECTOR: usize = LBA_SIZE;
/// 1 MiB, where Windows aligns partitions.
const PARTITION_SECTOR: usize = 2048;
const CLUSTER_SHIFT: u32 = 9;
const CLUSTER: usize = SECTOR << CLUSTER_SHIFT;
/// The FAT follows both 12-sector boot regions.
const FAT_SECTOR: usize = 32;
const BITMAP_CLUSTER: u32 = 2;
const UPCASE_CLUSTER: u32 = 3;
const ROOT_CLUSTER: u32 = 4;
const FILE_CLUSTER: u32 = 5;
const FILE_NAME: &str = "disc.iso";
const LABEL: &str = "BVDISC";
/// 2026-01-01 00:00 as an exFAT timestamp.
const DATE: u32 = (46 << 25) | (1 << 21) | (1 << 16);
/// A dual-layer Blu-ray image is about 50 GB.
const MAX_ISO: u64 = 256 << 30;

#[derive(Debug)]
pub(crate) struct IsoDisk {
    /// The disk up to the first byte of `disc.iso`.
    head: Vec<u8>,
    /// Shared with READs that run without the platform lock (unlocked_io.rs).
    file: Arc<File>,
    file_len: u64,
    len: u64,
}

impl IsoDisk {
    pub(crate) fn open(path: &Path) -> io::Result<Self> {
        let file = File::open(path)?;
        let meta = file.metadata()?;
        if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_ISO {
            return Err(io::Error::other("not a disc image file"));
        }
        let head = volume_head(meta.len());
        let len = head.len() as u64 + meta.len().next_multiple_of(CLUSTER as u64);
        Ok(Self {
            head,
            file: Arc::new(file),
            file_len: meta.len(),
            len,
        })
    }

    pub(crate) fn byte_len(&self) -> u64 {
        self.len
    }

    /// The image file and the offset in it of the `len` bytes at `offset`, when
    /// they all come from it.
    pub(crate) fn file_range(&self, offset: u64, len: usize) -> Option<(Arc<File>, u64)> {
        let at = offset.checked_sub(self.head.len() as u64)?;
        (at + len as u64 <= self.file_len).then(|| (Arc::clone(&self.file), at))
    }

    /// `offset..offset + dst.len()` lies inside the disk. Past the image's end
    /// (its last cluster's padding) the disk reads zeros.
    pub(crate) fn read_at_into(&self, offset: u64, dst: &mut [u8]) -> io::Result<()> {
        let head_len = self.head.len() as u64;
        let from_head = head_len.saturating_sub(offset).min(dst.len() as u64) as usize;
        let (head, rest) = dst.split_at_mut(from_head);
        if !head.is_empty() {
            let start = offset as usize;
            head.copy_from_slice(&self.head[start..start + from_head]);
        }
        let at = offset.max(head_len) - head_len;
        let in_file = self.file_len.saturating_sub(at).min(rest.len() as u64) as usize;
        let (data, padding) = rest.split_at_mut(in_file);
        padding.fill(0);
        self.file.read_exact_at(data, at)
    }
}

/// The partition table and an exFAT volume up to its file's contents.
fn volume_head(file_len: u64) -> Vec<u8> {
    let file_clusters = file_len.div_ceil(CLUSTER as u64) as u32;
    let clusters = FILE_CLUSTER - 2 + file_clusters;
    let fat_sectors = ((clusters as usize + 2) * 4).div_ceil(SECTOR);
    // The cluster heap starts on a cluster boundary of the disk.
    let heap_sector = (PARTITION_SECTOR + FAT_SECTOR + fat_sectors)
        .next_multiple_of(1 << CLUSTER_SHIFT)
        - PARTITION_SECTOR;
    let volume_sectors = heap_sector as u64 + (u64::from(clusters) << CLUSTER_SHIFT);
    let at =
        |cluster: u32| (PARTITION_SECTOR + heap_sector) * SECTOR + (cluster as usize - 2) * CLUSTER;
    let mut disk = vec![0u8; at(FILE_CLUSTER)];

    let partition = &mut disk[446..462];
    partition[4] = 0x07;
    partition[8..12].copy_from_slice(&(PARTITION_SECTOR as u32).to_le_bytes());
    let mbr_sectors = u32::try_from(volume_sectors).unwrap_or(u32::MAX);
    partition[12..16].copy_from_slice(&mbr_sectors.to_le_bytes());
    // Windows names an MBR disk by this signature; different images differ.
    let signature = (file_len as u32) ^ 0x4256_4443;
    disk[440..444].copy_from_slice(&signature.to_le_bytes());
    disk[510..512].copy_from_slice(&[0x55, 0xaa]);

    let mut boot = vec![0u8; 12 * SECTOR];
    boot[..11].copy_from_slice(b"\xeb\x76\x90EXFAT   ");
    boot[64..72].copy_from_slice(&(PARTITION_SECTOR as u64).to_le_bytes());
    boot[72..80].copy_from_slice(&volume_sectors.to_le_bytes());
    for (offset, value) in [
        (80, FAT_SECTOR as u32),
        (84, fat_sectors as u32),
        (88, heap_sector as u32),
        (92, clusters),
        (96, ROOT_CLUSTER),
        (100, signature),
        (104, 0x0100), // revision 1.00, volume flags 0
    ] {
        boot[offset..offset + 4].copy_from_slice(&value.to_le_bytes());
    }
    boot[108..113].copy_from_slice(&[9, CLUSTER_SHIFT as u8, 1, 0x80, 100]);
    boot[510..512].copy_from_slice(&[0x55, 0xaa]);
    for sector in 1..9 {
        let end = (sector + 1) * SECTOR;
        boot[end - 2..end].copy_from_slice(&[0x55, 0xaa]);
    }
    let checksum = boot[..11 * SECTOR]
        .iter()
        .enumerate()
        .filter(|(index, _)| ![106, 107, 112].contains(index))
        .fold(0u32, |sum, (_, &byte)| {
            sum.rotate_right(1).wrapping_add(byte.into())
        });
    for word in boot[11 * SECTOR..].chunks_exact_mut(4) {
        word.copy_from_slice(&checksum.to_le_bytes());
    }
    let volume = PARTITION_SECTOR * SECTOR;
    disk[volume..volume + boot.len()].copy_from_slice(&boot);
    disk[volume + boot.len()..volume + 2 * boot.len()].copy_from_slice(&boot);

    // The file is contiguous and has no FAT chain; the rest is one cluster each.
    let fat = volume + FAT_SECTOR * SECTOR;
    disk[fat..fat + 20].fill(0xff);
    disk[fat] = 0xf8;

    let bitmap_len = (clusters as usize).div_ceil(8);
    let bitmap = &mut disk[at(BITMAP_CLUSTER)..][..bitmap_len];
    bitmap.fill(0xff);
    if clusters % 8 != 0 {
        bitmap[bitmap_len - 1] = (1 << (clusters % 8)) - 1;
    }

    // Compressed: 0xffff and a count stand for characters that map to themselves.
    let upcase: Vec<u8> = [0xffff, u16::from(b'a')]
        .into_iter()
        .chain((b'A'..=b'Z').map(u16::from))
        .chain([0xffff, (0x1_0000 - u32::from(b'z') - 1) as u16])
        .flat_map(u16::to_le_bytes)
        .collect();
    let upcase_sum = upcase.iter().fold(0u32, |sum, &byte| {
        sum.rotate_right(1).wrapping_add(byte.into())
    });
    disk[at(UPCASE_CLUSTER)..][..upcase.len()].copy_from_slice(&upcase);

    let mut root = Vec::new();
    let mut entry = |fields: &[(usize, &[u8])]| {
        let start = root.len();
        root.resize(start + 32, 0);
        for (offset, bytes) in fields {
            root[start + offset..start + offset + bytes.len()].copy_from_slice(bytes);
        }
    };
    let utf16 =
        |text: &str| -> Vec<u8> { text.encode_utf16().flat_map(u16::to_le_bytes).collect() };
    entry(&[(0, &[0x83, LABEL.len() as u8]), (2, &utf16(LABEL))]);
    entry(&[
        (0, &[0x81]),
        (20, &BITMAP_CLUSTER.to_le_bytes()),
        (24, &(bitmap_len as u64).to_le_bytes()),
    ]);
    entry(&[
        (0, &[0x82]),
        (4, &upcase_sum.to_le_bytes()),
        (20, &UPCASE_CLUSTER.to_le_bytes()),
        (24, &(upcase.len() as u64).to_le_bytes()),
    ]);
    let file = 3 * 32;
    let name_hash = utf16(&FILE_NAME.to_ascii_uppercase())
        .iter()
        .fold(0u16, |sum, &byte| {
            sum.rotate_right(1).wrapping_add(byte.into())
        });
    let date = DATE.to_le_bytes();
    // Read-only, two secondary entries.
    entry(&[
        (0, &[0x85, 2]),
        (4, &[0x01]),
        (8, &date),
        (12, &date),
        (16, &date),
    ]);
    entry(&[
        // Allocated, contiguous.
        (0, &[0xc0, 0x03, 0, FILE_NAME.len() as u8]),
        (4, &name_hash.to_le_bytes()),
        (8, &file_len.to_le_bytes()),
        (20, &FILE_CLUSTER.to_le_bytes()),
        (24, &file_len.to_le_bytes()),
    ]);
    entry(&[(0, &[0xc1]), (2, &utf16(FILE_NAME))]);
    let set_sum = root[file..]
        .iter()
        .enumerate()
        .filter(|(index, _)| ![2, 3].contains(index))
        .fold(0u16, |sum, (_, &byte)| {
            sum.rotate_right(1).wrapping_add(byte.into())
        });
    root[file + 2..file + 4].copy_from_slice(&set_sum.to_le_bytes());
    disk[at(ROOT_CLUSTER)..][..root.len()].copy_from_slice(&root);
    disk
}

#[cfg(test)]
#[path = "iso_volume_tests.rs"]
mod tests;
