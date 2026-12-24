//! End-to-end 2D transfers and cursor queue completions for viogpudo and Linux.

use super::super::cursor_file::tests::{read_cursor_file, temp_cursor_path};
use super::super::*;
use super::helpers::*;

const CURSOR_DESC: u64 = 0x4001_1000;
const CURSOR_AVAIL: u64 = 0x4001_2000;
const CURSOR_USED: u64 = 0x4001_3000;
const CURSOR_REQ: u64 = 0x4001_4000;
const CURSOR_BACKING: u64 = 0x4000_8000;

fn cursor_request(typ: u32, resource_id: u32, x: u32, y: u32, hot: (u32, u32)) -> Vec<u8> {
    let mut out = ctrl_req(typ);
    for word in [0, x, y, 0, resource_id, hot.0, hot.1, 0] {
        out.extend_from_slice(&word.to_le_bytes());
    }
    out
}

/// Queue `request` on the cursor queue as viogpudo does (one readable
/// descriptor, no response buffer), notify, and return the used length.
fn submit_cursor(dev: &mut VirtioPciGpu, mem: &mut TestMem, request: &[u8]) -> u32 {
    let index = dev.stats().queues[QUEUE_CURSOR].last_avail_idx;
    let slot = u64::from(index % 16);
    let req = CURSOR_REQ + slot * 64;
    mem.write(req, request);
    write_desc(
        mem,
        CURSOR_DESC,
        slot as u16,
        req,
        request.len() as u32,
        0,
        0,
    );
    mem.write(CURSOR_AVAIL + 4 + slot * 2, &(slot as u16).to_le_bytes());
    mem.write(CURSOR_AVAIL + 2, &index.wrapping_add(1).to_le_bytes());
    pci_write(dev, PCI_NOTIFY_CFG_OFFSET, 4, QUEUE_CURSOR as u64, mem);
    assert_eq!(
        u16::from_le_bytes(mem.read(CURSOR_USED + 2, 2).try_into().unwrap()),
        index.wrapping_add(1)
    );
    u32::from_le_bytes(
        mem.read(CURSOR_USED + 4 + slot * 8 + 4, 4)
            .try_into()
            .unwrap(),
    )
}

/// The guest draws `pixels` and uploads the `side`x`side` shape at their top left.
fn transfer_shape(dev: &mut VirtioPciGpu, mem: &mut TestMem, side: u32, pixels: &[u8]) {
    mem.write(CURSOR_BACKING, pixels);
    let mut transfer = ctrl_req(VIRTIO_GPU_CMD_TRANSFER_TO_HOST_2D);
    push_rect(
        &mut transfer,
        Rect {
            x: 0,
            y: 0,
            width: side,
            height: side,
        },
    );
    transfer.extend_from_slice(&0u64.to_le_bytes());
    transfer.extend_from_slice(&9u32.to_le_bytes());
    transfer.extend_from_slice(&0u32.to_le_bytes());
    submit_control(dev, mem, &transfer, 24);
}

fn transfer_cursor(
    path: &std::path::Path,
    format: u32,
    side: u32,
    pixels: &[u8],
) -> (VirtioPciGpu, TestMem) {
    let mut dev = VirtioPciGpu::new(1280, 800);
    dev.gpu.cursor = GuestCursor::at_path(path);
    let mut mem = TestMem::new(0x4000_0000, 0x30000);

    let mut create = ctrl_req(VIRTIO_GPU_CMD_RESOURCE_CREATE_2D);
    for word in [9, format, 64, 64] {
        create.extend_from_slice(&word.to_le_bytes());
    }
    submit_control(&mut dev, &mut mem, &create, 24);
    let mut attach = ctrl_req(VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING);
    attach.extend_from_slice(&9u32.to_le_bytes());
    attach.extend_from_slice(&1u32.to_le_bytes());
    attach.extend_from_slice(&CURSOR_BACKING.to_le_bytes());
    attach.extend_from_slice(&(64u32 * 64 * 4).to_le_bytes());
    attach.extend_from_slice(&0u32.to_le_bytes());
    submit_control(&mut dev, &mut mem, &attach, 24);

    transfer_shape(&mut dev, &mut mem, side, pixels);

    setup_queue(
        &mut dev,
        &mut mem,
        QUEUE_CURSOR as u16,
        CURSOR_DESC,
        CURSOR_AVAIL,
        CURSOR_USED,
        1,
    );
    (dev, mem)
}

#[test]
fn linux_dumb_buffer_converts_only_the_exported_cursor_to_straight_alpha() {
    let path = temp_cursor_path("linux");
    let mut pixels = vec![0u8; 64 * 64 * 4];
    pixels[0..4].copy_from_slice(&[11, 22, 33, 255]);
    pixels[16380..].copy_from_slice(&[20, 60, 128, 128]);
    let (mut dev, mut mem) = transfer_cursor(&path, FORMAT_B8G8R8X8_UNORM, 64, &pixels);
    assert!(
        dev.gpu.resources[&9].host_pixels == pixels,
        "2D transfer discarded alpha"
    );
    let shape = cursor_request(VIRTIO_GPU_CMD_UPDATE_CURSOR, 9, 840, 654, (2, 4));
    assert_eq!(submit_cursor(&mut dev, &mut mem, &shape), 0);
    let (_, state, _, image) = read_cursor_file(&path);
    std::fs::remove_file(path).unwrap();
    assert!(state.visible && state.shape_this_boot);
    assert_eq!((state.serial, state.hot_x, state.hot_y), (1, 2, 4));
    assert_eq!(&image[16380..], &[40, 120, 255, 128]);
    assert_eq!(&image[..16380], &pixels[..16380]);
    assert!(dev.gpu.resources[&9].host_pixels == pixels);
}

#[test]
fn a_viogpudo_pointer_shape_and_move_reach_display_cursor() {
    let path = temp_cursor_path("queue");
    // UpdateCursor: a 32x32 shape in the top left, transferred as 32x32.
    let mut guest = vec![0u8; 64 * 64 * 4];
    for row in 0..32 {
        guest[row * 256..row * 256 + 128].fill(0x80 + row as u8);
    }
    let (mut dev, mut mem) = transfer_cursor(&path, FORMAT_B8G8R8A8_UNORM, 32, &guest);
    let shape = cursor_request(VIRTIO_GPU_CMD_UPDATE_CURSOR, 9, 0, 0, (4, 6));
    assert_eq!(
        submit_cursor(&mut dev, &mut mem, &shape),
        0,
        "no response buffer, as before"
    );
    let (_, state, _, image) = read_cursor_file(&path);
    assert_eq!(image, guest);
    assert_eq!(
        (state.visible, state.serial, state.hot_x, state.hot_y),
        (true, 1, 4, 6)
    );

    let mov = cursor_request(VIRTIO_GPU_CMD_MOVE_CURSOR, 9, 640, 400, (0, 0));
    assert_eq!(submit_cursor(&mut dev, &mut mem, &mov), 0);
    let (_, state, _, _) = read_cursor_file(&path);
    assert_eq!((state.x, state.y, state.visible), (640, 400, true));
    let stats = dev.stats();
    assert_eq!(
        (stats.cursor_updates, stats.cursor_moves, stats.cursor_hides),
        (1, 1, 0)
    );

    // The driver goes away: the device reset hides the sprite.
    pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
    assert!(!read_cursor_file(&path).1.visible);
    std::fs::remove_file(path).unwrap();
}

#[test]
fn a_smaller_shape_keeps_nothing_of_the_larger_one_before_it() {
    let path = temp_cursor_path("smaller");
    let (mut dev, mut mem) =
        transfer_cursor(&path, FORMAT_B8G8R8A8_UNORM, 64, &[0xee; 64 * 64 * 4]);
    let shape = cursor_request(VIRTIO_GPU_CMD_UPDATE_CURSOR, 9, 0, 0, (4, 6));
    submit_cursor(&mut dev, &mut mem, &shape);
    // viogpudo draws and uploads only the new shape's 32x32, over the old 64x64.
    let mut guest = [0xee; 64 * 64 * 4];
    for row in 0..32 {
        guest[row * 256..row * 256 + 128].fill(0x11);
    }
    transfer_shape(&mut dev, &mut mem, 32, &guest);
    submit_cursor(&mut dev, &mut mem, &shape);
    let (_, _, _, image) = read_cursor_file(&path);
    std::fs::remove_file(path).unwrap();
    for (index, pixel) in image.chunks_exact(4).enumerate() {
        let inside = index % 64 < 32 && index / 64 < 32;
        assert_eq!(pixel, [if inside { 0x11 } else { 0 }; 4], "pixel {index}");
    }
}

#[test]
fn a_restored_vm_shows_its_pointer_before_windows_sends_another_shape() {
    let (path, resumed) = (temp_cursor_path("saved"), temp_cursor_path("resumed"));
    let pixels = [0x7f; 64 * 64 * 4];
    let (mut dev, mut mem) = transfer_cursor(&path, FORMAT_B8G8R8A8_UNORM, 64, &pixels);
    let shape = cursor_request(VIRTIO_GPU_CMD_UPDATE_CURSOR, 9, 0, 0, (4, 6));
    submit_cursor(&mut dev, &mut mem, &shape);
    let mov = cursor_request(VIRTIO_GPU_CMD_MOVE_CURSOR, 9, 640, 400, (0, 0));
    submit_cursor(&mut dev, &mut mem, &mov);
    let saved = dev.snapshot_state();

    let mut restored = VirtioPciGpu::new(1280, 800);
    restored.gpu.cursor = GuestCursor::at_path(&resumed);
    restored.restore_state(&saved);
    let (_, state, _, image) = read_cursor_file(&resumed);
    std::fs::remove_file(path).unwrap();
    std::fs::remove_file(resumed).unwrap();
    assert!(state.visible && state.shape_this_boot);
    assert_eq!(
        (state.x, state.y, state.hot_x, state.hot_y),
        (640, 400, 4, 6)
    );
    assert_eq!(image, pixels);
}
