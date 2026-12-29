//! EDID mode-advertisement coverage: the guest builds its entire display mode
//! list from these bytes, so their content decides whether resize is possible.

use crate::virtio_gpu::display::edid::{build_edid, refresh_hz_from_value};

/// Size and refresh rate as viogpu3d v0.6 reads them (ParseEdidTiming): the
/// first detailed timing with a clock, otherwise a DisplayID type I (1.x) timing.
/// Its vsync timer runs at this rate, snapped to whole Hz within 0.05 Hz.
fn driver_timing(edid: &[u8]) -> ((u64, u64), f64) {
    let le = |bytes: &[u8]| bytes.iter().rev().fold(0u64, |v, b| v << 8 | u64::from(*b));
    for d in edid[54..126].chunks(18) {
        let clock_hz = le(&d[0..2]) * 10_000;
        if clock_hz == 0 {
            continue;
        }
        let (h, hb) = (le(&[d[2], d[4] >> 4]), le(&[d[3], d[4] & 0x0f]));
        let (v, vb) = (le(&[d[5], d[7] >> 4]), le(&[d[6], d[7] & 0x0f]));
        return ((h, v), clock_hz as f64 / ((h + hb) * (v + vb)) as f64);
    }
    for block in edid[128..].chunks(128).take(usize::from(edid[126])) {
        if block[0] != 0x70 || block[1] >= 0x20 {
            continue;
        }
        let end = 5 + usize::from(block[2]);
        let mut off = 5;
        while off + 3 <= end {
            let len = usize::from(block[off + 2]);
            if block[off] == 0x03 && len >= 20 {
                let t = &block[off + 3..off + 23];
                let clock_hz = (le(&t[0..3]) + 1) * 10_000;
                let (h, hb) = (le(&t[4..6]) + 1, le(&t[6..8]) + 1);
                let (v, vb) = (le(&t[12..14]) + 1, le(&t[14..16]) + 1);
                return ((h, v), clock_hz as f64 / ((h + hb) * (v + vb)) as f64);
            }
            off += 3 + len;
        }
    }
    panic!("no timing the driver reads: {edid:02x?}");
}

#[test]
fn edid_white_point_is_d65() {
    let edid = build_edid(1280, 800, 120);
    // EDID stores each coordinate as a 10-bit fraction, low bits in byte 26.
    let x = (u16::from(edid[33]) << 2) | u16::from((edid[26] >> 2) & 3);
    let y = (u16::from(edid[34]) << 2) | u16::from(edid[26] & 3);
    assert_eq!((x, y), (320, 337)); // nearest to (0.3127, 0.3290) × 1024
}

fn get_edid_req() -> Vec<u8> {
    use super::*;
    let mut request = ctrl_req(VIRTIO_GPU_CMD_GET_EDID);
    request.extend_from_slice(&0u32.to_le_bytes()); // scanout 0
    request.extend_from_slice(&0u32.to_le_bytes()); // padding
    request
}

/// GNOME scales the desktop by the header's centimetres. Windows keeps each
/// display's settings under its EDID, so there they stay as they always were.
#[test]
fn only_linux_is_told_the_real_screen_size() {
    use super::*;
    let windows = VirtioGpu::new(1280, 800);
    let mut linux = VirtioGpu::new(1280, 800);
    linux.linux_guest = true;
    let edid = |gpu: &VirtioGpu| {
        let mut out = Vec::new();
        let hdr = CtrlHdr::parse(&get_edid_req()).unwrap();
        gpu.response_edid_into(hdr, &mut out);
        out[32..32 + 256].to_vec()
    };
    let (windows, linux) = (edid(&windows), edid(&linux));
    assert_eq!(windows[21..23], [12, 8]);
    assert_eq!(linux[21..23], [33, 21]);
    assert_eq!(linux[66..69], [(338 & 0xff) as u8, 211, 0x10]);
    assert_eq!(
        linux[..128]
            .iter()
            .fold(0u8, |sum, byte| sum.wrapping_add(*byte)),
        0
    );
    assert_eq!(windows[..21], linux[..21]);
    assert_eq!(windows[23..127], linux[23..127]);
}

#[test]
fn edid_carries_the_mac_screens_refresh_rate_at_any_size() {
    // The guest vsyncs at this rate, so a 60 Hz screen must not get 120 Hz
    // (twice the GPU work) and a large window must not drop to 60 Hz.
    let sum = |bytes: &[u8]| bytes.iter().fold(0u8, |s, b| s.wrapping_add(*b));
    for (width, height) in [
        (1280, 800),
        (1440, 900),
        (3456, 2234),
        (3840, 2160),
        (4096, 720),
        (720, 4096),
    ] {
        for hz in [60, 120, 144] {
            let edid = build_edid(width, height, hz);
            let case = format!("{width}x{height}@{hz}");
            let ((w, h), rate) = driver_timing(&edid);
            assert_eq!((w, h), (u64::from(width), u64::from(height)), "{case}");
            assert!((rate - f64::from(hz)).abs() < 0.05, "{case}: {rate}");
            assert_eq!(edid.len(), 128 * (1 + usize::from(edid[126])), "{case}");
            assert!(edid.chunks(128).all(|block| sum(block) == 0), "{case}");
            assert_eq!(edid[128], 0x02, "CTA first: {case}");
            let base_clock = u16::from_le_bytes([edid[54], edid[55]]);
            assert_eq!(edid[24] & 0x02 != 0, base_clock != 0, "{case}");
            if edid[126] == 2 {
                // No truncated base timing before the preferred DisplayID type I timing.
                let did = &edid[256..];
                assert_eq!(&edid[54..58], &[0, 0, 0, 0x10], "{case}");
                assert_eq!(did[11] & 0x80, 0x80, "{case}");
                assert_eq!(sum(&did[1..6 + usize::from(did[2])]), 0, "{case}");
            }
            // 4096 lines at 120 or 144 Hz exceed EDID's horizontal range field.
            if height == 4096 && hz >= 120 {
                assert_eq!(edid[75], 0x10, "{case}");
            } else {
                let limits = &edid[72..90];
                assert_eq!(limits[3], 0xfd, "{case}");
                assert!(
                    (f64::from(limits[5])..=f64::from(limits[6])).contains(&rate),
                    "{case}"
                );
            }
        }
    }
    // Keep fitting modes in the base block.
    assert_eq!(build_edid(4095, 720, 120).len(), 256);
    assert_eq!(build_edid(3840, 2160, 60).len(), 256);
    assert_eq!(build_edid(1280, 800, 144).len(), 256);
    assert_eq!(build_edid(3456, 2234, 60).len(), 256);
    assert_eq!(build_edid(3456, 2234, 120).len(), 384);

    assert_eq!(refresh_hz_from_value(None), 120, "unset: today's rate");
    assert_eq!(refresh_hz_from_value(Some("60")), 60);
    assert_eq!(refresh_hz_from_value(Some(" 144\n")), 144);
    assert_eq!(refresh_hz_from_value(Some("1000")), 240);
    assert_eq!(refresh_hz_from_value(Some("fast")), 120);
}

#[test]
fn edid_range_limits_cover_the_preferred_and_cta_timings() {
    // Offset flags, vertical Hz, horizontal kHz, maximum clock in 10 MHz.
    // CTA VIC 97 alone needs 594 MHz, even with a small preferred mode.
    for (width, height, hz, expected) in [
        (1280, 400, 60, [0, 48, 144, 26, 160, 60]),
        // A 34.77 MHz clock over 1449 x 500 totals gives 23.996 kHz and 47.992 Hz.
        (1288, 455, 48, [0, 47, 144, 23, 160, 60]),
        (2560, 1600, 120, [0, 48, 144, 30, 202, 60]),
        // Byte 4 bit 3 adds 255 kHz to the maximum only.
        (720, 4048, 60, [0, 48, 144, 30, 255, 60]),
        (720, 4048, 120, [8, 48, 144, 30, 255, 60]),
        (3840, 2160, 120, [8, 48, 144, 30, 18, 118]),
    ] {
        let edid = build_edid(width, height, hz);
        let limits = &edid[72..90];
        assert_eq!(limits[..4], [0, 0, 0, 0xfd]);
        assert_eq!(limits[4..10], expected, "{width}x{height}@{hz}");
        assert_eq!(&limits[10..], b"\x01\n      "); // limits only, no GTF
    }
}

#[test]
fn edid_omits_unrepresentable_limits_without_losing_the_timing() {
    // 516 kHz exceeds the line-rate field; 2821.75 MHz exceeds the clock field.
    for (width, height, hz) in [(720, 4096, 120), (7680, 2160, 144)] {
        let edid = build_edid(width, height, hz);
        assert_eq!(&edid[72..77], &[0, 0, 0, 0x10, 0]);
        let (size, rate) = driver_timing(&edid);
        assert_eq!(size, (u64::from(width), u64::from(height)));
        assert!((rate - f64::from(hz)).abs() < 0.05);
    }
}

#[test]
fn edid_matches_display_info_when_only_the_clock_fits() {
    use super::*;

    let info = ctrl_req(VIRTIO_GPU_CMD_GET_DISPLAY_INFO);
    let edid = get_edid_req();
    assert_eq!(edid.len(), 32, "virtio_gpu_cmd_get_edid");
    for mut dev in [VirtioPciGpu::new(1280, 800), dev_with_mock().0] {
        dev.gpu.refresh_hz = 120;
        let mut mem = TestMem::new(0x4000_0000, 0x20000);
        for (w, h) in [(4096, 720), (720, 4320)] {
            assert!(dev.request_display_resolution(w, h));
            let mode = submit_control(&mut dev, &mut mem, &info, 408);
            assert_eq!(read_le_u32(&mode, 32), Some(w));
            assert_eq!(read_le_u32(&mode, 36), Some(h));
            let reply = submit_control(&mut dev, &mut mem, &edid, 1056);
            assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_EDID));
            assert_eq!(read_le_u32(&reply, 24), Some(384)); // base, CTA, DisplayID
            let bytes = &reply[32..32 + 384];
            assert_eq!(driver_timing(bytes).0, (u64::from(w), u64::from(h)));
        }
    }
}

#[test]
fn displayid_does_not_wrap_an_oversized_startup_mode() {
    // Unlike live resize, the startup environment has no 7680-pixel limit.
    let last = build_edid(65_536, 480, 60);
    assert_eq!(driver_timing(&last).0, (65_536, 480));
    let too_wide = build_edid(65_537, 480, 60);
    assert_eq!(&too_wide[54..58], &[0, 0, 0, 0x10]);
    assert_eq!(too_wide[126], 1); // CTA only, not a fictitious 1x480 timing.
    assert_eq!(too_wide.len(), 256);
}

#[test]
fn edid_advertises_enough_modes_for_the_guest_to_resize_into() {
    // viogpu3d builds its whole mode list from the established-timing bits and
    // the standard-timing slots (VioGpuVidPN::AddEdidModes). With only 720x400
    // and 800x600 advertised, the guest enumerated a single mode and had nothing
    // to switch to, which is what blocked dynamic resize.
    let edid = build_edid(1280, 800, 120);

    assert_eq!(edid[35], 0xef);
    assert_eq!(edid[36], 0xef);
    assert_eq!(edid[37], 0x80);

    let unused = [0x01, 0x01];
    let slots: Vec<[u8; 2]> = (0..8)
        .map(|slot| [edid[38 + slot * 2], edid[39 + slot * 2]])
        .collect();
    assert!(
        slots.iter().all(|slot| *slot != unused),
        "every standard-timing slot should carry a mode: {slots:?}"
    );

    // 1600x900 is the geometry the resize gate asks for, so it must be encodable:
    // (1600 / 8) - 31 = 169, aspect 16:9.
    assert!(slots.contains(&[169, 0b11 << 6]), "{slots:?}");

    assert_eq!(
        edid[..128]
            .iter()
            .fold(0u8, |sum, byte| sum.wrapping_add(*byte)),
        0
    );
}

#[test]
fn edid_lists_3840x2160_where_viogpudo_reads_it_at_driver_start() {
    // viogpudo sizes its framebuffer memory for the largest mode it lists at
    // driver start (16 MiB at least) and refuses larger modes later; live,
    // 3456x2234 (30.9 MB) failed with ERROR_NOT_ENOUGH_MEMORY against 16 MiB.
    // A 3840x2160 VIC makes that 33,177,600 bytes.
    let edid = build_edid(1280, 800, 120);
    assert_eq!(edid[126], 1, "one extension block");
    let ext = &edid[128..];
    assert_eq!((ext[0], ext[1]), (0x02, 0x03), "CTA-861 revision 3");
    assert_eq!(ext.iter().fold(0u8, |sum, b| sum.wrapping_add(*b)), 0);

    // As the standard reads it: one video data block, then no detailed timings.
    let (tag, len) = (ext[4] >> 5, usize::from(ext[4] & 0x1f));
    assert_eq!((tag, len), (2, 2));
    assert_eq!(usize::from(ext[2]), 5 + len);
    assert_eq!(&ext[5..5 + len], &[97, 16]);
    assert!(ext[usize::from(ext[2])..127].iter().all(|b| *b == 0));

    // As viogpudo's AddEdidModes reads it: (byte 2 - 5) VIC numbers from byte
    // 4, each looked up as table[vic - 1] if below 128. VIC 97 (3840x2160) is
    // among them, and none is 0, which it would look up out of bounds.
    let vics = &ext[4..4 + usize::from(ext[2]) - 5];
    assert!(vics.contains(&97), "{vics:?}");
    assert!(vics.iter().all(|v| (1..128).contains(v)), "{vics:?}");
}
