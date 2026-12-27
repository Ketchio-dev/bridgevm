//! Single growable VMDK with embedded descriptor and redundant, uncompressed
//! grain tables. All sector numbers refer to this open file, never a named path.

use super::{le16, le32, le64, within, Refusal, Result, Run, RunSource};
use std::fs::File;
use std::os::unix::fs::FileExt;

const SECTOR: u64 = 512;
const GRAIN: u64 = 128; // sectors
const ENTRIES: u64 = 512;
const TABLE: u64 = ENTRIES * 4 / SECTOR;

pub(super) struct Vmdk {
    pub size: u64,
    first_data: u64,
    file_len: u64,
    directories: [u64; 2],
}

impl Vmdk {
    pub(super) fn open(file: &File, file_len: u64) -> Result<Self> {
        let mut h = [0; 512];
        if file_len < SECTOR {
            return Err(Refusal::Damaged("VMDK header").into());
        }
        file.read_exact_at(&mut h, 0)?;
        let sectors = le64(&h, 12);
        let descriptor = le64(&h, 28);
        let length = le64(&h, 36);
        if length == 0 || descriptor == 0 {
            return Err(Refusal::Unsupported("separate VMDK descriptor".into()).into());
        }
        // Version 1, newline check and redundant directory only. No compressed,
        // explicit-zero or stream-optimized grains. Grain offsets are 32-bit.
        if le32(&h, 4) != 1
            || le32(&h, 8) != 3
            || le64(&h, 20) != GRAIN
            || u64::from(le32(&h, 44)) != ENTRIES
            || le16(&h, 77) != 0
            || sectors > 1 << 32
            || length > 128
        {
            return Err(Refusal::Unsupported("VMDK layout".into()).into());
        }
        let first_data = le64(&h, 64);
        let directories = [le64(&h, 48), le64(&h, 56)];
        if sectors == 0
            || h[72] != 0
            || &h[73..77] != b"\n \r\n"
            || first_data > file_len / SECTOR
            || first_data % GRAIN != 0
            || !within(descriptor, length, first_data)
        {
            return Err(Refusal::Damaged("VMDK geometry or unclean shutdown").into());
        }
        let count = sectors.div_ceil(GRAIN * ENTRIES);
        let metadata = (count * 4).div_ceil(SECTOR) + count * TABLE;
        if directories[0] < descriptor + length
            || !within(directories[0], metadata, directories[1])
            || !within(directories[1], metadata, first_data)
        {
            return Err(Refusal::Damaged("VMDK directories").into());
        }
        let mut bytes = vec![0; (length * SECTOR) as usize];
        file.read_exact_at(&mut bytes, descriptor * SECTOR)?;
        standalone(&bytes, sectors)?;
        Ok(Self {
            size: sectors * SECTOR,
            first_data,
            file_len,
            directories,
        })
    }

    pub(super) fn walk(&self, file: &File, sink: &mut dyn FnMut(Run) -> Result<()>) -> Result<()> {
        let count = self.size.div_ceil(SECTOR * GRAIN * ENTRIES);
        let directory_sectors = (count * 4).div_ceil(SECTOR);
        let mut directories = [vec![0; count as usize * 4], vec![0; count as usize * 4]];
        for (dir, sector) in directories.iter_mut().zip(self.directories) {
            file.read_exact_at(dir, sector * SECTOR)?;
        }
        // One bit per possible physical grain (at most 4 MiB).
        let slots = (self.file_len / SECTOR).min(1 << 32).div_ceil(GRAIN);
        let mut seen = vec![0u64; slots.div_ceil(64) as usize];
        let mut tables = [[0; ENTRIES as usize * 4]; 2];
        let mut virt = 0;
        for index in 0..count {
            crate::snapshot_pair::files::stop_requested()?;
            for (i, table) in tables.iter_mut().enumerate() {
                let sector = u64::from(le32(&directories[i], index as usize * 4));
                if sector != self.directories[i] + directory_sectors + index * TABLE {
                    return Err(Refusal::Unsupported("non-contiguous VMDK tables".into()).into());
                }
                file.read_exact_at(table, sector * SECTOR)?;
            }
            if tables[0] != tables[1] {
                return Err(Refusal::Damaged("VMDK tables disagree").into());
            }
            for entry in 0..ENTRIES as usize {
                if virt == self.size {
                    break;
                }
                let len = (GRAIN * SECTOR).min(self.size - virt);
                let sector = u64::from(le32(&tables[0], entry * 4));
                let source = if sector == 0 {
                    RunSource::Hole
                } else {
                    if sector < self.first_data
                        || sector % GRAIN != 0
                        || !within(sector * SECTOR, len, self.file_len)
                    {
                        return Err(Refusal::Damaged("VMDK grain").into());
                    }
                    let grain = (sector / GRAIN) as usize;
                    let bit = 1 << (grain % 64);
                    let word = &mut seen[grain / 64];
                    if *word & bit != 0 {
                        return Err(Refusal::Damaged("duplicate VMDK grain").into());
                    }
                    *word |= bit;
                    RunSource::Data(sector * SECTOR)
                };
                sink(Run { virt, len, source })?;
                virt += len;
            }
        }
        Ok(())
    }
}

/// Require exactly one extent covering the whole disk. The embedded file
/// name can be stale after a rename. Never use it to find additional data.
fn standalone(bytes: &[u8], sectors: u64) -> Result<()> {
    // Only the ASCII layout fields matter. A Windows writer can put a legacy
    // code-page filename inside the quotes; its bytes never select a file.
    let text = String::from_utf8_lossy(bytes.split(|&b| b == 0).next().unwrap_or_default());
    let mut parent = false;
    let mut monolithic = false;
    let mut extent = false;
    for line in text.lines().map(str::trim) {
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some((key, value)) = line.split_once('=').filter(|(key, _)| !key.contains('"')) {
            let value = value.trim().trim_matches('"');
            match key.trim().to_ascii_lowercase().as_str() {
                "parentcid" if value.eq_ignore_ascii_case("ffffffff") => parent = true,
                "parentcid" | "parentfilenamehint" => return Err(Refusal::BackingFile.into()),
                "createtype" if value == "monolithicSparse" => monolithic = true,
                "createtype" => return Err(Refusal::Unsupported("VMDK extent type".into()).into()),
                _ => {}
            }
            continue;
        }
        let (prefix, name) = line
            .split_once('"')
            .ok_or(Refusal::Damaged("VMDK extent"))?;
        let mut fields = prefix.split_ascii_whitespace();
        if extent
            || fields.next() != Some("RW")
            || fields.next().and_then(|s| s.parse::<u64>().ok()) != Some(sectors)
            || fields.next() != Some("SPARSE")
            || fields.next().is_some()
            || !name.ends_with('"')
            || name.len() < 2
        {
            return Err(Refusal::Unsupported("VMDK extents".into()).into());
        }
        extent = true;
    }
    if !parent || !monolithic || !extent {
        return Err(Refusal::Unsupported("standalone VMDK descriptor required".into()).into());
    }
    Ok(())
}
