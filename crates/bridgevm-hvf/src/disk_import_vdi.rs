//! Standalone VDI 1.1. The block map is in guest order. A physical block is
//! numbered from the data offset, not the beginning of the file.

use super::{le32, le64, within, Refusal, Result, Run, RunSource, MAX_VIRTUAL_BYTES};
use std::fs::File;
use std::os::unix::fs::FileExt;

const FREE: u32 = u32::MAX;
const ZERO: u32 = FREE - 1;

pub(super) struct Vdi {
    pub size: u64,
    block_size: u64,
    map: u64,
    data: u64,
    allocated: u32,
}

impl Vdi {
    pub(super) fn open(file: &File, file_len: u64) -> Result<Self> {
        let mut header = [0; 512];
        if file_len < header.len() as u64 {
            return Err(Refusal::Damaged("VDI header").into());
        }
        file.read_exact_at(&mut header, 0)?;
        let kind = le32(&header, 76);
        if le32(&header, 68) != 0x0001_0001 {
            return Err(Refusal::Unsupported("VDI version".into()).into());
        }
        if kind == 4 || header[424..456].iter().any(|&b| b != 0) {
            return Err(Refusal::BackingFile.into());
        }
        // Normal and fixed disks, 512-byte sectors, no per-block metadata.
        let block_size = u64::from(le32(&header, 376));
        if !matches!(kind, 1 | 2)
            || le32(&header, 80) != 0
            || le32(&header, 360) != 512
            || !block_size.is_power_of_two()
            || !(1 << 20..=16 << 20).contains(&block_size)
            || le32(&header, 380) != 0
        {
            return Err(Refusal::Unsupported("VDI layout".into()).into());
        }
        let size = le64(&header, 368);
        if size > MAX_VIRTUAL_BYTES {
            return Err(Refusal::TooLarge.into());
        }
        let header_size = u64::from(le32(&header, 72));
        let map = u64::from(le32(&header, 340));
        let data = u64::from(le32(&header, 344));
        let blocks = le32(&header, 384);
        let allocated = le32(&header, 388);
        if size == 0
            || size % 512 != 0
            || size.div_ceil(block_size) != u64::from(blocks)
            || allocated > blocks
            || (kind == 2 && allocated != blocks)
            || header_size < 384
            || map < 72 + header_size
            || map % 512 != 0
            || data % 512 != 0
            || !within(map, u64::from(blocks) * 4, data)
            || !within(data, u64::from(allocated) * block_size, file_len)
        {
            return Err(Refusal::Damaged("VDI geometry").into());
        }
        Ok(Self {
            size,
            block_size,
            map,
            data,
            allocated,
        })
    }

    pub(super) fn walk(&self, file: &File, sink: &mut dyn FnMut(Run) -> Result<()>) -> Result<()> {
        // At most 2 MiB for the largest admitted disk. Every allocated block has one owner.
        let mut seen = vec![0u64; (self.allocated as usize).div_ceil(64)];
        let mut mapped = 0;
        let mut page = [0; 16384];
        let blocks = self.size.div_ceil(self.block_size);
        let mut virt = 0;
        for start in (0..blocks).step_by(page.len() / 4) {
            crate::snapshot_pair::files::stop_requested()?;
            let n = (blocks - start).min(page.len() as u64 / 4) as usize;
            file.read_exact_at(&mut page[..4 * n], self.map + start * 4)?;
            for i in 0..n {
                let source = match le32(&page, i * 4) {
                    FREE | ZERO => RunSource::Hole,
                    index if index < self.allocated => {
                        let word = &mut seen[index as usize / 64];
                        let mask = 1u64 << (index % 64);
                        if *word & mask != 0 {
                            return Err(Refusal::Damaged("duplicate VDI block").into());
                        }
                        *word |= mask;
                        mapped += 1;
                        RunSource::Data(self.data + u64::from(index) * self.block_size)
                    }
                    _ => return Err(Refusal::Damaged("VDI block number").into()),
                };
                let len = self.block_size.min(self.size - virt);
                sink(Run { virt, len, source })?;
                virt += len;
            }
        }
        if mapped != self.allocated {
            return Err(Refusal::Damaged("VDI allocation count").into());
        }
        Ok(())
    }
}
