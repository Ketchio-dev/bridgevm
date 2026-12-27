//! Standalone fixed and dynamic VHDs (Microsoft Virtual Hard Disk Image
//! Format Specification). All offsets except BAT entries are in bytes.

use super::{be32, be64, within, Refusal, Result, Run, RunSource, MAX_VIRTUAL_BYTES};
use std::fs::File;
use std::os::unix::fs::FileExt;

const SECTOR: u64 = 512;
// Enough for the converter's 16 TiB ceiling at the usual 2 MiB per block.
const MAX_BAT_BYTES: u64 = 32 << 20;

pub(super) struct Vhd {
    pub size: u64,
    dynamic: Option<Dynamic>,
}

struct Dynamic {
    block: u64,
    bitmap_bytes: u64,
    bat: Vec<u8>,
}

fn checksum_ok(bytes: &mut [u8], at: usize) -> bool {
    let stored = be32(bytes, at);
    bytes[at..at + 4].fill(0);
    let sum: u32 = bytes.iter().map(|&byte| u32::from(byte)).sum();
    stored == !sum
}

impl Vhd {
    pub(super) fn open(file: &File, file_len: u64) -> Result<Self> {
        let mut footer = [0u8; 512];
        let end = file_len.checked_sub(SECTOR).ok_or(Refusal::NotAnImage)?;
        file.read_exact_at(&mut footer, end)?;
        if &footer[..8] != b"conectix" {
            file.read_exact_at(&mut footer, 0)?;
            if &footer[..8] == b"conectix" && matches!(be32(&footer, 60), 3 | 4) {
                return Err(Refusal::Damaged("missing VHD footer").into());
            }
            return Err(Refusal::NotAnImage.into());
        }
        if !checksum_ok(&mut footer, 64) {
            return Err(Refusal::Damaged("VHD footer checksum").into());
        }
        if be32(&footer, 12) != 0x0001_0000 || be32(&footer, 8) & !3 != 0 {
            return Err(Refusal::Unsupported("VHD footer".into()).into());
        }
        let size = be64(&footer, 48);
        let kind = be32(&footer, 60);
        match kind {
            2 if size == 0 || size % SECTOR != 0 || size != end => {
                return Err(Refusal::Damaged("fixed VHD size").into());
            }
            3 if size == 0 || size % SECTOR != 0 || end % SECTOR != 0 => {
                return Err(Refusal::Damaged("dynamic VHD size").into());
            }
            2 | 3 => {}
            4 => return Err(Refusal::Differencing.into()),
            _ => return Err(Refusal::Unsupported("VHD disk type".into()).into()),
        }
        if size > MAX_VIRTUAL_BYTES {
            return Err(Refusal::TooLarge.into());
        }
        let dynamic = if kind == 3 {
            Some(Dynamic::open(file, end, size, be64(&footer, 16))?)
        } else {
            None
        };
        Ok(Self { size, dynamic })
    }

    pub(super) fn walk(&self, file: &File, sink: &mut dyn FnMut(Run) -> Result<()>) -> Result<()> {
        let Some(layout) = &self.dynamic else {
            return sink(Run {
                virt: 0,
                len: self.size,
                source: RunSource::Data(0),
            });
        };
        let mut bitmap = vec![0; layout.bitmap_bytes as usize];
        for (index, entry) in layout.bat.chunks_exact(4).enumerate() {
            // The validation pass also reads every allocated block's bitmap.
            crate::snapshot_pair::files::stop_requested()?;
            let virt = index as u64 * layout.block;
            let len = layout.block.min(self.size - virt);
            let sector = be32(entry, 0);
            if sector == u32::MAX {
                sink(Run {
                    virt,
                    len,
                    source: RunSource::Hole,
                })?;
                continue;
            }
            let offset = u64::from(sector) * SECTOR;
            file.read_exact_at(&mut bitmap, offset)?;
            let data = offset + layout.bitmap_bytes;
            let sectors = len / SECTOR;
            // Most writers set the whole bitmap on allocation. Otherwise a
            // clear bit means zero even if the sector contains stale bytes.
            if bitmap[..sectors.div_ceil(8) as usize]
                .iter()
                .all(|&b| b == 0xff)
            {
                sink(Run {
                    virt,
                    len,
                    source: RunSource::Data(data),
                })?;
                continue;
            }
            let present = |i: u64| bitmap[(i / 8) as usize] & (0x80 >> (i % 8)) != 0;
            let mut i = 0;
            while i < sectors {
                let start = i;
                let valid = present(i);
                i += 1;
                while i < sectors && present(i) == valid {
                    i += 1;
                }
                sink(Run {
                    virt: virt + start * SECTOR,
                    len: (i - start) * SECTOR,
                    source: if valid {
                        RunSource::Data(data + start * SECTOR)
                    } else {
                        RunSource::Hole
                    },
                })?;
            }
        }
        Ok(())
    }
}

impl Dynamic {
    fn open(file: &File, end: u64, size: u64, offset: u64) -> Result<Self> {
        // Sector zero holds a backup footer; `end` excludes the active footer.
        let mut header = [0u8; 1024];
        if offset < SECTOR || offset % SECTOR != 0 || !within(offset, 1024, end) {
            return Err(Refusal::Damaged("VHD dynamic header offset").into());
        }
        file.read_exact_at(&mut header, offset)?;
        if &header[..8] != b"cxsparse" || !checksum_ok(&mut header, 36) {
            return Err(Refusal::Damaged("VHD dynamic header").into());
        }
        if be32(&header, 24) != 0x0001_0000 || be64(&header, 8) != u64::MAX {
            return Err(Refusal::Unsupported("VHD dynamic header".into()).into());
        }
        // Parent UUID or a parent locator despite a standalone disk type.
        if header[40..56] != [0; 16] || header[576..768].chunks_exact(24).any(|p| be32(p, 0) != 0) {
            return Err(Refusal::Differencing.into());
        }
        let table = be64(&header, 16);
        let entries = u64::from(be32(&header, 28));
        let block = u64::from(be32(&header, 32));
        if block < SECTOR || !block.is_power_of_two() {
            return Err(Refusal::Damaged("VHD block size").into());
        }
        let needed = size.div_ceil(block);
        let table_bytes = (entries * 4).next_multiple_of(SECTOR);
        if entries < needed
            || table < offset + 1024
            || table % SECTOR != 0
            || !within(table, table_bytes, end)
        {
            return Err(Refusal::Damaged("VHD block allocation table").into());
        }
        if needed * 4 > MAX_BAT_BYTES {
            return Err(Refusal::Unsupported("VHD allocation table size".into()).into());
        }
        let mut bat = vec![0; (needed * 4) as usize];
        file.read_exact_at(&mut bat, table)?;
        let bitmap_bytes = (block / SECTOR).div_ceil(8).next_multiple_of(SECTOR);
        // The BAT can be relocated. An allocated block must fit in full,
        // including its padded bitmap, without aliasing metadata or another block.
        let mut allocated: Vec<_> = bat
            .chunks_exact(4)
            .map(|e| be32(e, 0))
            .filter(|&s| s != u32::MAX)
            .collect();
        allocated.sort_unstable();
        let mut previous_end = offset + 1024;
        for sector in allocated {
            let start = u64::from(sector) * SECTOR;
            let stop = start + bitmap_bytes + block;
            if start < previous_end || stop > end || (start < table + table_bytes && stop > table) {
                return Err(Refusal::Damaged("VHD block location").into());
            }
            previous_end = stop;
        }
        Ok(Self {
            block,
            bitmap_bytes,
            bat,
        })
    }
}

#[cfg(test)]
#[path = "disk_import_vhd_tests.rs"]
mod tests;
