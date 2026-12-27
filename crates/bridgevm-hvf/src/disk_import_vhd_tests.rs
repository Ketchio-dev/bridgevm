use super::super::fixtures::{patch_be, pattern, Scratch};
use super::super::{convert_to_raw, ConvertError, Refusal};

const BAT: usize = 1536;
const BLOCK: usize = 8192;
const SIZE: usize = 2 * BLOCK + 1024;

fn checksum(bytes: &mut [u8], at: usize) {
    bytes[at..at + 4].fill(0);
    let sum: u32 = bytes.iter().map(|&byte| u32::from(byte)).sum();
    patch_be(bytes, at, u64::from(!sum), 4);
}

/// Physical order: short final block, then block zero. Block one is a hole.
fn dynamic_vhd() -> Vec<u8> {
    let mut footer = [0; 512];
    footer[..8].copy_from_slice(b"conectix");
    patch_be(&mut footer, 8, 2, 4);
    patch_be(&mut footer, 12, 0x0001_0000, 4);
    patch_be(&mut footer, 16, 512, 8);
    patch_be(&mut footer, 40, SIZE as u64, 8);
    patch_be(&mut footer, 48, SIZE as u64, 8);
    patch_be(&mut footer, 60, 3, 4);
    checksum(&mut footer, 64);

    let mut image = vec![0; 2048];
    image[..512].copy_from_slice(&footer);
    let header = &mut image[512..BAT];
    header[..8].copy_from_slice(b"cxsparse");
    patch_be(header, 8, u64::MAX, 8);
    patch_be(header, 16, BAT as u64, 8);
    patch_be(header, 24, 0x0001_0000, 4);
    patch_be(header, 28, 3, 4);
    patch_be(header, 32, BLOCK as u64, 4);
    checksum(header, 36);
    patch_be(&mut image, BAT, 21, 4);
    patch_be(&mut image, BAT + 4, u32::MAX.into(), 4);
    patch_be(&mut image, BAT + 8, 4, 4);

    let mut tail_bitmap = [0; 512];
    tail_bitmap[0] = 0x40; // only the second of the two final sectors is present
    image.extend_from_slice(&tail_bitmap);
    image.extend_from_slice(&pattern(BLOCK, 1));
    let mut bitmap = [0; 512];
    bitmap[..2].copy_from_slice(&[0x81, 0xc0]); // Sectors 0, 7, 8 and 9.
    image.extend_from_slice(&bitmap);
    image.extend_from_slice(&pattern(BLOCK, 3)); // stale even under clear bits
    image.extend_from_slice(&footer);
    image
}

#[test]
fn dynamic_vhd_masks_stale_sectors_and_clips_the_last_block() {
    let s = Scratch::new("dynamic-vhd");
    let image = dynamic_vhd();
    let src = s.write("disk.vhd", &image);
    let dst = s.path("out.raw");
    let mut raw = vec![0; SIZE];
    let first = pattern(BLOCK, 3);
    raw[..512].copy_from_slice(&first[..512]);
    raw[7 * 512..10 * 512].copy_from_slice(&first[7 * 512..10 * 512]);
    raw[2 * BLOCK + 512..].copy_from_slice(&pattern(1024, 1)[512..]);
    assert_eq!(convert_to_raw(&src, &dst, |_| {}).unwrap(), SIZE as u64);
    assert!(std::fs::read(dst).unwrap() == raw);
    assert!(std::fs::read(src).unwrap() == image);
}

#[test]
fn dynamic_vhd_rejects_damaged_metadata_and_parent_dependencies_before_copying() {
    let s = Scratch::new("dynamic-vhd-bad");
    let dst = s.path("out.raw");
    let refusal = |image: &[u8]| {
        let src = s.write("disk.vhd", image);
        let Err(ConvertError::Refused(reason)) = convert_to_raw(&src, &dst, |_| {}) else {
            panic!("expected a refusal");
        };
        assert!(!dst.exists());
        reason
    };
    let mut image = dynamic_vhd();
    image[512 + 36] ^= 1;
    assert!(matches!(refusal(&image), Refusal::Damaged(_)));
    // Inside the BAT, overlapping the other block, or extending into the footer.
    for sector in [3, 5, 22] {
        let mut image = dynamic_vhd();
        patch_be(&mut image, BAT, sector, 4);
        assert!(matches!(refusal(&image), Refusal::Damaged(_)));
    }
    // A table that wraps past EOF or has no entry for the final block.
    for (field, value, width) in [(16, u64::MAX - 511, 8), (28, 2, 4)] {
        let mut image = dynamic_vhd();
        patch_be(&mut image, 512 + field, value, width);
        checksum(&mut image[512..BAT], 36);
        assert!(matches!(refusal(&image), Refusal::Damaged(_)));
    }

    let mut image = dynamic_vhd();
    image[512 + 40] = 1;
    checksum(&mut image[512..BAT], 36);
    assert_eq!(refusal(&image), Refusal::Differencing);
    let mut image = dynamic_vhd();
    let end = image.len() - 512;
    for at in [0, end] {
        patch_be(&mut image, at + 60, 4, 4);
        checksum(&mut image[at..at + 512], 64);
    }
    assert_eq!(refusal(&image), Refusal::Differencing);
}
