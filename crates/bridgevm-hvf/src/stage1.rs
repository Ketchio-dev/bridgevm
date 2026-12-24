//! The AArch64 EL1 stage-1 page-table walk for a 4 KiB granule: which guest-physical address a
//! guest-virtual one reaches.

use crate::fwcfg::GuestMemoryMut;

#[derive(Debug, Clone, Copy)]
pub struct Stage1Context {
    pub sctlr_el1: u64,
    pub tcr_el1: u64,
    pub ttbr0_el1: u64,
    pub ttbr1_el1: u64,
}

const TABLE_ADDRESS: u64 = 0x0000_ffff_ffff_f000;

/// None when the MMU is off, the granule is not 4 KiB, or nothing maps `va`.
pub fn translate(mem: &dyn GuestMemoryMut, ctx: &Stage1Context, va: u64) -> Option<u64> {
    if ctx.sctlr_el1 & 1 == 0 {
        return None;
    }
    let tcr = ctx.tcr_el1;
    let low_bits = 64 - (tcr & 0x3f);
    let high_bits = 64 - ((tcr >> 16) & 0x3f);
    let low = low_bits == 64 || va >> low_bits == 0;
    let high = high_bits == 64 || va >= u64::MAX << high_bits;
    let (va_bits, ttbr, granule_4k) = if high && (!low || va >> 63 != 0) {
        (high_bits, ctx.ttbr1_el1, (tcr >> 30) & 0x3 == 0b10)
    } else if low {
        (low_bits, ctx.ttbr0_el1, (tcr >> 14) & 0x3 == 0b00)
    } else {
        return None;
    };
    if !granule_4k {
        return None;
    }
    let first_level = match va_bits {
        40..=64 => 0,
        31..=39 => 1,
        22..=30 => 2,
        12..=21 => 3,
        _ => return None,
    };
    let mut table = ttbr & TABLE_ADDRESS;
    for level in first_level..=3 {
        let shift = 39 - level * 9;
        let mut entry = [0; 8];
        if !mem.read_into(table + ((va >> shift) & 0x1ff) * 8, &mut entry) {
            return None;
        }
        let descriptor = u64::from_le_bytes(entry);
        match (descriptor & 0x3, level) {
            (0b11, 0..=2) => table = descriptor & TABLE_ADDRESS,
            (0b01, 1..=2) | (0b11, 3) => {
                let offset = (1 << shift) - 1;
                return Some((descriptor & TABLE_ADDRESS & !offset) | (va & offset));
            }
            _ => return None,
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::platform_virt::FlatGuestRam;

    const ACCESSED: u64 = 1 << 10;
    const TABLE_OR_PAGE: u64 = 0b11;
    const BLOCK: u64 = 0b01;
    /// 40-bit low addresses, 47-bit high ones, both with 4 KiB granules.
    const TCR: u64 = 24 | (17 << 16) | (0b10 << 30);

    /// Tables from 0x1000 up, one per level, the last entry being `leaf`.
    fn walk(tcr_el1: u64, sctlr_el1: u64, va: u64, levels: u64, leaf: u64) -> Option<u64> {
        let mut mem = FlatGuestRam::new(0, 0x9000);
        for level in 0..levels {
            let entry = if level + 1 == levels {
                leaf
            } else {
                (0x1000 * (level + 2)) | TABLE_OR_PAGE
            };
            let index = (va >> (39 - level * 9)) & 0x1ff;
            assert!(mem.write_bytes(0x1000 * (level + 1) + index * 8, &entry.to_le_bytes()));
        }
        let ctx = Stage1Context {
            sctlr_el1,
            tcr_el1,
            ttbr0_el1: if va >> 63 == 0 { 0x1000 } else { 0 },
            ttbr1_el1: if va >> 63 == 0 { 0 } else { 0x1000 },
        };
        translate(&mem, &ctx, va)
    }

    #[test]
    fn a_low_page_and_a_high_windows_block_translate() {
        let page = 0x8000_0000 | ACCESSED | TABLE_OR_PAGE;
        assert_eq!(walk(TCR, 1, 0x1234_5678, 4, page), Some(0x8000_0678));
        let block = 0x1_0040_0000 | ACCESSED | BLOCK;
        let va = 0xffff_f801_4508_1cdc;
        assert_eq!(walk(TCR, 1, va, 3, block), Some(0x1_0048_1cdc));
    }

    #[test]
    fn unmapped_mmu_off_and_other_granules_translate_nothing() {
        let page = 0x8000_0000 | ACCESSED | TABLE_OR_PAGE;
        assert_eq!(walk(TCR, 1, 0x1234_5678, 4, 0), None);
        assert_eq!(walk(TCR, 0, 0x1234_5678, 4, page), None);
        assert_eq!(walk(TCR | (0b01 << 14), 1, 0x1234_5678, 4, page), None);
    }
}
