//! Row conversions against plain per-channel arithmetic.
use super::super::*;
use crate::virtio_gpu_3d::{row_conversion, ten_bit_to_xrgb};

fn legacy(format: u32, source: &[u8]) -> Vec<u8> {
    let mut scratch = vec![0xa5; 3];
    let conversion = row_conversion(format, 2).unwrap();
    conversion.apply(source, &mut scratch).to_vec()
}

fn scanout(format: u32, source: &[u8]) -> Vec<u8> {
    let mut target = vec![0xa5; source.len()];
    convert_row_to_xrgb(source, &mut target, format);
    target
}

#[test]
fn every_ten_bit_level_rounds_to_its_eight_bits_in_each_channel() {
    for level in 0..1024u32 {
        let want = (level * 255 + 511) / 1023;
        for (from, to) in [(0, 16), (10, 8), (20, 0)] {
            // The other channels at both ends: nothing carries between them.
            for others in [0, !(1023 << from)] {
                let shown = ten_bit_to_xrgb(level << from | others);
                assert_eq!(shown >> to & 0xff, want, "{level} at bit {from}");
                let rest = if others == 0 {
                    0
                } else {
                    0x00ff_ffff & !(0xff << to)
                };
                assert_eq!(shown & !(0xff << to), rest, "{level} at bit {from}");
            }
        }
    }
}

#[test]
fn every_half_float_becomes_its_srgb_level_in_each_channel() {
    let level = |bits: u16| {
        let fraction = f32::from(bits & 1023);
        let linear = match i32::from(bits >> 10 & 31) {
            _ if bits >> 15 != 0 => 0.0,
            0 => fraction * 2f32.powi(-24),
            31 if fraction != 0.0 => 0.0,
            exponent => ((1024.0 + fraction) * 2f32.powi(exponent - 25)).min(1.0),
        };
        let encoded = if linear <= 0.003_130_8 {
            linear * 12.92
        } else {
            1.055 * linear.powf(1.0 / 2.4) - 0.055
        };
        (encoded * 255.0).round() as u8
    };
    let pixel = |i: u16| [i, i ^ 0x5555, i.wrapping_add(0x1234), !i];
    let source: Vec<u8> = (0..=u16::MAX)
        .flat_map(pixel)
        .flat_map(u16::to_le_bytes)
        .collect();
    let want: Vec<u8> = (0..=u16::MAX)
        .flat_map(|i| {
            let [r, g, b, _] = pixel(i).map(level);
            [b, g, r, 255]
        })
        .collect();
    assert!(legacy(94, &source) == want);
}

#[test]
fn random_rows_of_every_length_convert_like_single_channels() {
    let mut state = 0x9e37_79b9_7f4a_7c15u64;
    let mut random = || {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        (state >> 32) as u32
    };
    // Every tail a vector loop can leave, and one long row.
    for pixels in (0..70).chain([200_000]) {
        let words: Vec<u32> = (0..pixels).map(|_| random()).collect();
        let source: Vec<u8> = words.iter().flat_map(|w| w.to_le_bytes()).collect();
        let row = |f: &dyn Fn([u8; 4], u32) -> [u8; 4]| -> Vec<u8> {
            words.iter().flat_map(|w| f(w.to_le_bytes(), *w)).collect()
        };
        let ten = |w: u32, shift: u32| (((w >> shift & 1023) * 255 + 511) / 1023) as u8;
        assert!(legacy(1, &source) == source);
        assert!(legacy(67, &source) == row(&|[r, g, b, a], _| [b, g, r, a]));
        assert!(legacy(8, &source) == row(&|_, w| [ten(w, 20), ten(w, 10), ten(w, 0), 255]));
        for format in [1, 2] {
            assert!(scanout(format, &source) == row(&|[b, g, r, _], _| [b, g, r, 0]));
        }
        for format in [3, 4] {
            assert!(scanout(format, &source) == row(&|[_, r, g, b], _| [b, g, r, 0]));
        }
        for format in [67, 134] {
            assert!(scanout(format, &source) == row(&|[r, g, b, _], _| [b, g, r, 0]));
        }
        assert!(scanout(8, &source) == row(&|_, w| [ten(w, 20), ten(w, 10), ten(w, 0), 0]));
    }
}
