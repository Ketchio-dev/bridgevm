use super::camera::{CAMERA_DCI, FRAME_BYTES};
use super::guest_test_support::*;
use crate::fwcfg::GuestMemoryMut;

#[test]
fn camera_interfaces_follow_the_two_input_devices_and_optional_pad() {
    for pad in [false, true] {
        let mut guest = Guest::addressed();
        if pad {
            guest.xhci.enable_gamepad();
        }
        guest.xhci.enable_camera();
        let mut get = |value: u16, index: u16| {
            assert!(guest.ep0(&[
                (setup_packet(0x80, 6, value, index, 255), 8, SETUP),
                (DATA, 255, DATA_IN),
                (0, 0, STATUS),
            ]));
            guest.data(255)
        };
        let device = get(0x0100, 0);
        assert_eq!(&device[4..7], &[0xef, 2, 1]);
        let config = get(0x0200, 0);
        let offset = if pad { 84 } else { 59 };
        let vc = if pad { 3 } else { 2 };
        assert_eq!(config[4], vc + 2);
        assert_eq!(&config[offset..offset + 8], &[8, 11, vc, 2, 14, 3, 0, 0]);
        let total = u16::from_le_bytes([config[2], config[3]]) as usize;
        assert_eq!(&config[total - 7..total], &[7, 5, 0x84, 2, 0, 2, 0]);
        let mut i = 0;
        while i < total {
            let length = usize::from(config[i]);
            assert!(length >= 2 && i + length <= total);
            i += length;
        }
        let probe = setup_packet(0xa1, 0x81, 0x0100, u16::from(vc + 1), 34);
        assert!(guest.ep0(&[(probe, 8, SETUP), (DATA, 34, DATA_IN), (0, 0, STATUS)]));
        let format = guest.data(34);
        assert_eq!(&format[2..4], &[1, 1]);
        assert_eq!(&format[18..22], &(FRAME_BYTES as u32).to_le_bytes());
    }
}

#[test]
fn camera_completes_a_scattered_bulk_read_and_never_saves_the_host_frame() {
    let mut guest = Guest::addressed();
    guest.xhci.enable_camera();
    let ctx = INPUT_CONTEXT + 0x20 * (u64::from(CAMERA_DCI) + 1);
    guest.mem.write_u32(INPUT_CONTEXT + 4, 1 << CAMERA_DCI);
    guest
        .mem
        .write_u32(ctx + 4, (3 << 1) | (6 << 3) | (512 << 16));
    guest.mem.write_u64(ctx + 8, 0x9001);
    guest.mem.write_u32(ctx + 16, 0x4000);
    assert_eq!(guest.command(INPUT_CONTEXT, (1 << 24) | (12 << 10)), 1);
    let commit = setup_packet(0x21, 1, 0x0200, 3, 34);
    assert!(guest.ep0(&[(commit, 8, SETUP), (DATA, 34, DATA_OUT), (0, 0, STATUS)]));
    guest.events(0);
    // Windows split a 16 KiB read into 4096 + 12288 byte spans and put
    // the remaining 24 packets in the first TRB's TD Size field.
    let mut ram = super::test_support::TestRam::new(0x20000);
    assert!(ram.write_bytes(0, &guest.mem.read_bytes(0, 0xa000).unwrap()));
    guest.mem = ram;
    let normal = 1 << 10;
    let cookie = 0x12345678;
    guest.write_trbs(
        0x9000,
        &[
            (0x10000, 4096 | (24 << 17), normal | CHAIN),
            (0x18000, 12288, normal | CHAIN),
            (cookie, 0, EVENT_DATA | IOC),
        ],
    );
    assert!(!guest.ring(1, u64::from(CAMERA_DCI)));
    assert!(guest.xhci.camera_needs_frame());
    assert!(!guest.xhci.camera_frame(&mut guest.mem, &[4; 10]));
    let pixels = vec![0xd9; FRAME_BYTES];
    assert!(guest.xhci.camera_frame(&mut guest.mem, &pixels));
    assert_eq!(guest.mem.read_bytes(0x10000, 3).unwrap(), [2, 0x81, 0xd9]);
    assert_eq!(guest.mem.read_bytes(0x11000, 12).unwrap(), [0; 12]);
    assert_eq!(guest.mem.read_bytes(0x18000, 12288).unwrap(), [0xd9; 12288]);
    let events = guest.events(0);
    assert_eq!(events.len(), 1);
    let (id, result, length, control) = events[0];
    assert_eq!((id, result, length), (cookie, 1, 16384));
    assert_eq!((control >> 16) & 31, CAMERA_DCI);
    let state = guest.xhci.snapshot_state();
    assert!(!state.windows(24).any(|chunk| chunk == [0xd9; 24]));
    guest.xhci.restore_state(&state);
    guest.write_trbs(0x9030, &[(0x10000, 16384, normal | IOC)]);
    assert!(!guest.ring(1, u64::from(CAMERA_DCI)));
    assert!(guest
        .xhci
        .camera_frame(&mut guest.mem, &vec![0x33; FRAME_BYTES]));
    assert_eq!(
        guest.mem.read_bytes(0x10000, 4).unwrap(),
        [2, 0x80, 0x33, 0x33]
    );
    guest.events(0);
    // The final short transfer alone has EOF. Another read waits for a
    // new picture, whose identifier must toggle again.
    guest.write_trbs(0x9040, &[(0x10000, 16384, normal); 36]);
    guest.write_trbs(0x9280, &[(0x10000, 16384, normal | IOC); 2]);
    assert!(guest.ring(1, u64::from(CAMERA_DCI)));
    assert_eq!(guest.mem.read_bytes(0x10000, 3).unwrap(), [2, 0x82, 0x33]);
    let events = guest.events(0);
    assert_eq!(events.len(), 1);
    assert_eq!((events[0].1, events[0].2), (13, 16384 - 8268));
    assert!(guest.xhci.camera_needs_frame());
    assert!(guest.xhci.camera_frame(&mut guest.mem, &pixels));
    assert_eq!(guest.mem.read_bytes(0x10000, 3).unwrap(), [2, 0x81, 0xd9]);
}
