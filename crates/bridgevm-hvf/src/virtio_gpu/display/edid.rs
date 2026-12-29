//! EDID construction: the byte format the guest driver parses to decide which
//! display modes exist.

/// The rate the EDID advertises when the host names none: the 120 Hz every
/// guest got before the app passed its screen's rate.
const DEFAULT_REFRESH_HZ: u32 = 120;

/// `BRIDGEVM_DISPLAY_REFRESH_HZ`, the Mac screen's refresh rate, kept to 30..=240 Hz.
pub(crate) fn refresh_hz_from_value(value: Option<&str>) -> u32 {
    value
        .and_then(|value| value.trim().parse::<u32>().ok())
        .map_or(DEFAULT_REFRESH_HZ, |hz| hz.clamp(30, 240))
}

/// The header's centimetres at 96 dpi, as the detailed timing's millimetres:
/// GNOME scales the desktop by them, and drew 1280x800 at 12 x 8 cm at 167 %.
pub(crate) fn give_real_size(edid: &mut [u8], width: u32, height: u32) {
    edid[21] = (width * 254 / 9_600).clamp(1, 255) as u8;
    edid[22] = (height * 254 / 9_600).clamp(1, 255) as u8;
    let sum = edid[..127]
        .iter()
        .fold(0u8, |sum, byte| sum.wrapping_add(*byte));
    edid[127] = sum.wrapping_neg();
}

/// The base block for `width`x`height` at `refresh_hz`, one CTA-861 extension
/// and a DisplayID timing when it fits there but not in the base block.
pub(crate) fn build_edid(width: u32, height: u32, refresh_hz: u32) -> Vec<u8> {
    let mut edid = vec![0u8; 256];
    edid[0..8].copy_from_slice(&[0x00, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x00]);
    edid[8..10].copy_from_slice(&encode_manufacturer("BVM"));
    edid[10..12].copy_from_slice(&0x0001u16.to_le_bytes());
    edid[12..16].copy_from_slice(&1u32.to_le_bytes());
    edid[16] = 1;
    edid[17] = 34;
    edid[18] = 1;
    edid[19] = 4;
    edid[20] = 0xa5;
    // Too small, but Windows keeps each display's settings under its EDID.
    // Linux gets the real size (`give_real_size`).
    edid[21] = ((width / 100).clamp(1, 255)) as u8;
    edid[22] = ((height / 100).clamp(1, 255)) as u8;
    edid[23] = 0x78;
    edid[25] = 0xcf;
    edid[26] = 0x71; // Blue low bits, then D65 white x/y low bits (0, 1).
    edid[27] = 0xa3;
    edid[28] = 0x57;
    edid[29] = 0x4c;
    edid[30] = 0xb0;
    edid[31] = 0x23;
    edid[32] = 0x09;
    edid[33] = 0x50; // D65 x = 320/1024
    edid[34] = 0x54; // D65 y = 337/1024

    // Established timings I/II. viogpu3d builds its entire mode list from these
    // bits plus the standard timings below (VioGpuVidPN::AddEdidModes), so an
    // EDID that advertises almost nothing leaves the guest with almost no modes
    // to pick from -- which is what stopped dynamic resize.
    edid[35] = 0xef; // 720x400@70, 640x480 @60/72/75, 800x600 @56/60
    edid[36] = 0xef; // 800x600 @72/75, 832x624@75, 1024x768 @60/70/75, 1280x1024@75
    edid[37] = 0x80; // manufacturer: 1152x870@75

    // Standard timings (8 two-byte slots). Each is
    // ((h_active / 8) - 31, aspect << 6 | (refresh - 60)).
    // The horizontal field is (h_active / 8) - 31 in a single byte, so anything
    // above 2288 wide cannot be expressed here; those rely on the DTD instead.
    let standard = [
        (1280, 720),
        (1280, 800),
        (1280, 960),
        (1440, 900),
        (1600, 900),
        (1680, 1050),
        (1920, 1080),
        (2048, 1152),
    ];
    for (slot, (w, h)) in standard.iter().enumerate() {
        let bytes = standard_timing(*w, *h);
        edid[38 + slot * 2] = bytes[0];
        edid[39 + slot * 2] = bytes[1];
    }

    // viogpu3d vsyncs at the rate of the first detailed timing with a clock,
    // else of a DisplayID timing (ParseEdidTiming). The base descriptor has
    // a 16-bit clock in 10 kHz units but only 12 bits per active dimension.
    // Even when the clock fits, 4096x720 would advertise zero active pixels.
    let pixel_clock_10khz = required_pixel_clock_10khz(width, height, refresh_hz);
    let fits_base = width <= 0xfff && height <= 0xfff && pixel_clock_10khz <= u64::from(u16::MAX);
    // Only claim a preferred refresh in the base block when its first timing
    // carries one. DisplayID has its own preferred flag.
    edid[24] = if fits_base { 0x0a } else { 0x08 };
    edid[54..72].copy_from_slice(&if fits_base {
        detailed_timing_descriptor(width, height, refresh_hz)
    } else {
        monitor_descriptor(0x10, &[]) // dummy descriptor
    });
    edid[72..90].copy_from_slice(&range_limits(width, height, pixel_clock_10khz));
    edid[90..108].copy_from_slice(&monitor_descriptor_text(0xfc, b"BridgeVM GPU"));
    edid[108..126].copy_from_slice(&monitor_descriptor_text(0xfe, b"virtio-gpu"));
    edid[128..].copy_from_slice(&cta_extension());
    // Type I stores counts minus one. Omit an unencodable startup timing
    // rather than advertise a wrapped mode. All live resize sizes fit.
    if !fits_base && width <= 1 << 16 && height <= 1 << 16 && pixel_clock_10khz <= 1 << 24 {
        edid.extend_from_slice(&displayid_extension(width, height, pixel_clock_10khz));
    }
    edid[126] = (edid.len() / 128 - 1) as u8;
    edid[127] = checksum(&edid[..127]);
    edid
}

/// Cover the fixed modes (including CTA VIC 97 at 594 MHz) and the preferred
/// timing. Its encoded clock can put both rates just below a whole unit.
fn range_limits(width: u32, height: u32, pixel_clock_10khz: u64) -> [u8; 18] {
    let (hb, vb) = blanking(width, height);
    let line_pixels = u64::from(width) + u64::from(hb);
    let clock_khz = pixel_clock_10khz * 10;
    let max_line_khz = clock_khz.div_ceil(line_pixels).max(160);
    let max_clock_10mhz = clock_khz.div_ceil(10_000).max(60);
    if max_line_khz > 510 || max_clock_10mhz > 255 {
        // The optional EDID 1.4 limits cannot describe this mode. Keep the timing.
        return monitor_descriptor(0x10, &[]);
    }

    let frame_pixels = line_pixels * (u64::from(height) + u64::from(vb));
    let mut limits = monitor_descriptor(0xfd, &[]);
    limits[5] = (clock_khz * 1_000 / frame_pixels).min(48) as u8;
    limits[6] = (clock_khz * 1_000).div_ceil(frame_pixels).max(144) as u8;
    limits[7] = (clock_khz / line_pixels).min(30) as u8;
    if max_line_khz > 255 {
        limits[4] = 0x08; // maximum horizontal rate + 255 kHz
        limits[8] = (max_line_khz - 255) as u8;
    } else {
        limits[8] = max_line_khz as u8;
    }
    limits[9] = max_clock_10mhz as u8;
    limits[10..].copy_from_slice(b"\x01\n      "); // limits only, no GTF
    limits
}

/// A DisplayID 1.3 extension with one type I detailed timing: the raster the
/// base block cannot describe, with 16-bit dimensions and a 24-bit clock. It comes
/// after the CTA block, which viogpudo reads at block 1; viogpu3d drops it
/// before Windows sees the EDID (NormalizeHostEdid). QEMU's generator writes
/// large modes the same way.
fn displayid_extension(width: u32, height: u32, pixel_clock_10khz: u64) -> [u8; 128] {
    debug_assert!(pixel_clock_10khz <= 1 << 24);
    let (h_blank, v_blank) = blanking(width, height);
    let mut ext = [0u8; 128];
    ext[0] = 0x70; // DisplayID extension tag
    ext[1] = 0x13; // version 1.3
    ext[2] = 3 + 20; // section bytes: one data block
    ext[3] = 0x03; // standalone display; [4] no further sections
    ext[5..8].copy_from_slice(&[0x03, 0x00, 20]); // type I detailed timing, revision 0
    let timing = &mut ext[8..28];
    // Every field is stored minus one.
    timing[0..3].copy_from_slice(&(pixel_clock_10khz as u32 - 1).to_le_bytes()[..3]);
    // Preferred, progressive, aspect ratio from the pixel counts.
    timing[3] = 0x88;
    // Sync as the descriptor has it: 48/32 pixels, 3/5 lines.
    let fields = [width, h_blank, 48, 32, height, v_blank, 3, 5];
    for (slot, value) in fields.into_iter().enumerate() {
        timing[4 + slot * 2..6 + slot * 2].copy_from_slice(&((value - 1) as u16).to_le_bytes());
    }
    timing[9] |= 0x80; // positive horizontal sync, negative vertical, as byte 17's 0x1a
    ext[28] = checksum(&ext[1..28]); // the DisplayID section's own checksum
    ext[127] = checksum(&ext[..127]);
    ext
}

/// A CTA-861 extension whose only content is a video data block listing
/// 3840x2160 (VIC 97) and 1920x1080 (VIC 16).
///
/// viogpudo sets aside its framebuffer memory once, when the driver starts:
/// at least 16 MiB, more only for the largest mode it knows then. Later modes
/// that do not fit are refused (STATUS_NO_MEMORY), so without this 3840x2160
/// a host resize above 4,194,304 pixels fails: 2560x1600 fits, 3456x2234 does
/// not. Its parser takes (byte 2 - 5) bytes from byte 4, the block header
/// among them, so VIC 97 goes first.
fn cta_extension() -> [u8; 128] {
    let mut ext = [0u8; 128];
    ext[0] = 0x02; // CTA-861 extension tag
    ext[1] = 0x03; // revision 3
    ext[2] = 7; // detailed timings would start here; there are none
    ext[3] = 0x00; // no underscan, audio or YCbCr, no native detailed timings
    ext[4] = 0x40 | 2; // video data block of two VICs
    ext[5] = 97; // 3840x2160 at 60 Hz
    ext[6] = 16; // 1920x1080 at 60 Hz
    ext[127] = checksum(&ext[..127]);
    ext
}

/// The byte that makes an EDID block sum to zero.
fn checksum(bytes: &[u8]) -> u8 {
    0u8.wrapping_sub(bytes.iter().fold(0u8, |acc, byte| acc.wrapping_add(*byte)))
}

/// One EDID standard-timing slot at 60 Hz, or the unused marker when the mode
/// cannot be encoded (the horizontal field only spans 256..2288 in steps of 8).
fn standard_timing(width: u32, height: u32) -> [u8; 2] {
    let Some(encoded_width) = (width / 8).checked_sub(31) else {
        return [0x01, 0x01];
    };
    if width % 8 != 0 || encoded_width == 0 || encoded_width > 255 || height == 0 {
        return [0x01, 0x01];
    }
    // Aspect is stored, not the height, so only the four ratios EDID knows fit.
    let aspect = match (width * 1000) / height {
        1600 => 0b00, // 16:10
        1333 => 0b01, // 4:3
        1250 => 0b10, // 5:4
        1777 => 0b11, // 16:9
        _ => return [0x01, 0x01],
    };
    // Low six bits are (refresh - 60), so a plain aspect field means 60 Hz.
    [encoded_width as u8, aspect << 6]
}

fn blanking(width: u32, height: u32) -> (u32, u32) {
    (160u32.max(width / 8), 45u32.max(height / 20))
}

/// The detailed timing's pixel clock in 10 kHz units, before any clamp.
fn required_pixel_clock_10khz(width: u32, height: u32, refresh_hz: u32) -> u64 {
    let (h_blank, v_blank) = blanking(width, height);
    ((u64::from(width) + u64::from(h_blank))
        * (u64::from(height) + u64::from(v_blank))
        * u64::from(refresh_hz)
        / 10_000)
        .max(1)
}

pub(crate) fn detailed_timing_descriptor(width: u32, height: u32, refresh_hz: u32) -> [u8; 18] {
    let (h_blank, v_blank) = blanking(width, height);
    let h_sync_offset = 48u32.min(h_blank / 3);
    let h_sync_width = 32u32.min(h_blank.saturating_sub(h_sync_offset).max(1));
    let v_sync_offset = 3u32;
    let v_sync_width = 5u32;
    let pixel_clock_10khz = required_pixel_clock_10khz(width, height, refresh_hz);
    debug_assert!(pixel_clock_10khz <= u64::from(u16::MAX));

    let mut dtd = [0u8; 18];
    dtd[0..2].copy_from_slice(&(pixel_clock_10khz as u16).to_le_bytes());
    dtd[2] = width as u8;
    dtd[3] = h_blank as u8;
    dtd[4] = (((width >> 8) as u8) << 4) | ((h_blank >> 8) as u8 & 0x0f);
    dtd[5] = height as u8;
    dtd[6] = v_blank as u8;
    dtd[7] = (((height >> 8) as u8) << 4) | ((v_blank >> 8) as u8 & 0x0f);
    dtd[8] = h_sync_offset as u8;
    dtd[9] = h_sync_width as u8;
    dtd[10] = ((v_sync_offset as u8) << 4) | (v_sync_width as u8 & 0x0f);
    dtd[11] = (((h_sync_offset >> 8) as u8 & 0x03) << 6)
        | (((h_sync_width >> 8) as u8 & 0x03) << 4)
        | (((v_sync_offset >> 4) as u8 & 0x03) << 2)
        | ((v_sync_width >> 4) as u8 & 0x03);
    dtd[12] = ((width * 254 / 96) / 10).min(4095) as u8;
    dtd[13] = ((height * 254 / 96) / 10).min(4095) as u8;
    dtd[14] = ((((width * 254 / 96) / 10) >> 8) as u8 & 0x0f) << 4
        | ((((height * 254 / 96) / 10) >> 8) as u8 & 0x0f);
    dtd[17] = 0x1a;
    dtd
}

pub(crate) fn monitor_descriptor(tag: u8, payload: &[u8]) -> [u8; 18] {
    let mut desc = [0u8; 18];
    desc[3] = tag;
    let n = payload.len().min(13);
    desc[5..5 + n].copy_from_slice(&payload[..n]);
    desc
}

pub(crate) fn monitor_descriptor_text(tag: u8, text: &[u8]) -> [u8; 18] {
    let mut payload = [b' '; 13];
    let n = text.len().min(12);
    payload[..n].copy_from_slice(&text[..n]);
    payload[n] = b'\n';
    monitor_descriptor(tag, &payload)
}

pub(crate) fn encode_manufacturer(value: &str) -> [u8; 2] {
    let mut code = 0u16;
    for byte in value.bytes().take(3) {
        let letter = u16::from(byte.to_ascii_uppercase().saturating_sub(b'@') & 0x1f);
        code = (code << 5) | letter;
    }
    code.to_be_bytes()
}
