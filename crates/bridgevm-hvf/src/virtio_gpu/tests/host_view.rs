//! Host-rendered texture readback: resource coordinates in, packed view out.
use super::super::*;
use super::helpers::*;
use crate::virtio_gpu_3d::{MockBackend, ScanoutSource, VIRTIO_GPU_CMD_RESOURCE_CREATE_3D};
use std::sync::{Arc, Mutex};

fn rect(x: u32, y: u32, width: u32, height: u32) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}

fn send(dev: &mut VirtioPciGpu, mem: &mut TestMem, req: &[u8]) {
    let reply = submit_control(dev, mem, req, 24);
    assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
}

fn bind(dev: &mut VirtioPciGpu, mem: &mut TestMem, view: Rect) {
    let mut req = set_scanout_req(31, view.width, view.height);
    req[24..28].copy_from_slice(&view.x.to_le_bytes());
    req[28..32].copy_from_slice(&view.y.to_le_bytes());
    send(dev, mem, &req);
}

fn drain(dev: &mut VirtioPciGpu) {
    dev.service_deferred_3d_scanout(); // Fresh flush.
    dev.service_deferred_3d_scanout(); // Dispatch or synchronous read.
    dev.service_deferred_3d_scanout(); // Collect if ready.
}

fn fixture() -> (VirtioPciGpu, TestMem, Arc<Mutex<MockBackend>>) {
    fixture_with(FORMAT_B8G8R8X8_UNORM)
}

fn fixture_with(fmt: u32) -> (VirtioPciGpu, TestMem, Arc<Mutex<MockBackend>>) {
    let backend = Arc::new(Mutex::new(MockBackend::new_venus()));
    let mut dev = VirtioPciGpu::with_3d_backend(16, 16, Box::new(backend.clone()));
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    let mut create = ctrl_req(VIRTIO_GPU_CMD_RESOURCE_CREATE_3D);
    for field in [31, 2, fmt, 0x14000a, 20, 19, 1, 1, 0, 0, 1, 0] {
        create.extend_from_slice(&field.to_le_bytes());
    }
    send(&mut dev, &mut mem, &create);
    assert!(dev.gpu.three_d.local_3d_backing(31).is_none());
    (dev, mem, backend)
}

fn image(seed: u8) -> Vec<u8> {
    (0..19)
        .flat_map(|y| (0..20).flat_map(move |x| [x, y, seed, 0]))
        .collect()
}

fn check_view(deferred: bool, asynchronous: bool) {
    let (mut dev, mut mem, backend) = fixture();
    dev.set_3d_scanout_deferred(deferred);
    dev.set_3d_scanout_async_present(asynchronous);
    backend.lock().unwrap().async_present = asynchronous;
    let path =
        trace_test_path(&format!("host-view-{deferred}-{asynchronous}")).with_extension("fb");
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    let view = rect(2, 1, 16, 16);
    bind(&mut dev, &mut mem, view);
    let mut expected = vec![0; 16 * 16 * 4];
    for (seed, flush, local) in [
        (1, rect(0, 0, 20, 19), rect(0, 0, 16, 16)),
        (2, rect(0, 0, 5, 3), rect(0, 0, 3, 2)),
        (3, rect(16, 15, u32::MAX, u32::MAX), rect(14, 14, 2, 2)),
    ] {
        backend
            .lock()
            .unwrap()
            .scanout_images
            .insert(31, image(seed));
        send(&mut dev, &mut mem, &flush_req(31, flush));
        drain(&mut dev);
        for y in local.y..local.y + local.height {
            for x in local.x..local.x + local.width {
                let at = ((y * 16 + x) * 4) as usize;
                expected[at..at + 4].copy_from_slice(&[x as u8 + 2, y as u8 + 1, seed, 0]);
            }
        }
        let file = std::fs::read(&path).unwrap();
        assert_eq!(&file[64..68], &expected[..4]);
        assert_eq!(&file[64..], expected);
        assert_eq!(dev.scanout().unwrap().bytes, expected);
    }
    let before = std::fs::read(&path).unwrap();
    for outside in [rect(0, 0, 2, 19), rect(2, 17, 16, 2)] {
        send(&mut dev, &mut mem, &flush_req(31, outside));
    }
    drain(&mut dev);
    assert_eq!(std::fs::read(&path).unwrap(), before);
    std::fs::remove_file(path).unwrap();
    let host = backend.lock().unwrap();
    assert_eq!(
        host.scanout_sources,
        [ScanoutSource {
            x: 2,
            y: 1,
            width: 16,
            height: 16
        }; 3]
    );
    assert_eq!(
        host.async_present_starts.len(),
        if asynchronous { 3 } else { 0 }
    );
}

/// The renderer reads these back in guest byte order: alpha, red, green, blue.
#[test]
fn alpha_first_readbacks_are_shown_in_their_own_colours() {
    for format in [FORMAT_A8R8G8B8_UNORM, FORMAT_X8R8G8B8_UNORM] {
        for asynchronous in [false, true] {
            let (mut dev, mut mem, backend) = fixture_with(format);
            dev.set_3d_scanout_deferred(asynchronous);
            dev.set_3d_scanout_async_present(asynchronous);
            backend.lock().unwrap().async_present = asynchronous;
            bind(&mut dev, &mut mem, rect(0, 0, 16, 16));
            // The whole frame is swapped in; a part of the next is composited.
            for (area, [r, g, b]) in [
                (rect(0, 0, 16, 16), [0xc0, 0x40, 0x10]),
                (rect(0, 0, 1, 1), [0x20, 0x80, 0xe0]),
            ] {
                let pixels = [0, r, g, b].repeat(20 * 19);
                let mut host = backend.lock().unwrap();
                host.scanout_images.insert(31, pixels);
                drop(host);
                send(&mut dev, &mut mem, &flush_req(31, area));
                drain(&mut dev);
                assert_eq!(
                    dev.gpu.scanout[..4],
                    [b, g, r, 0],
                    "{format} {asynchronous}"
                );
            }
        }
    }
}

#[test]
fn shifted_inline() {
    check_view(false, false);
}

#[test]
fn shifted_deferred() {
    check_view(true, false);
}

#[test]
fn shifted_async() {
    check_view(true, true);
}

#[test]
fn shifted_rebind_discards_old_result_and_uses_new_packed_pitch() {
    let (mut dev, mut mem, backend) = fixture();
    dev.set_3d_scanout_deferred(true);
    dev.set_3d_scanout_async_present(true);
    {
        let mut host = backend.lock().unwrap();
        host.async_present = true;
        host.async_present_stall = true;
        host.scanout_images.insert(31, image(7));
    }
    let first = rect(2, 1, 16, 16);
    bind(&mut dev, &mut mem, first);
    // Only one of these two pixels survives the move to the new view.
    send(&mut dev, &mut mem, &flush_req(31, rect(2, 4, 2, 1)));
    drain(&mut dev);
    let second = rect(3, 4, 9, 12);
    bind(&mut dev, &mut mem, second);
    {
        let mut host = backend.lock().unwrap();
        host.scanout_images.insert(31, image(8));
        host.async_present_stall = false;
    }
    drain(&mut dev);
    assert_eq!(dev.stats().scanout_readbacks, 0);
    send(&mut dev, &mut mem, &flush_req(31, rect(3, 5, 1, 1)));
    drain(&mut dev);
    assert_eq!(dev.gpu.async_present.cancelled(), 1);
    let frame = dev.scanout().unwrap();
    assert_eq!(&frame.bytes[..4], &[3, 4, 8, 0]);
    assert_eq!(&frame.bytes[64..68], &[3, 5, 8, 0]);
    assert_eq!(&frame.bytes[4..64], &[0; 60]);
    assert!(frame.bytes[68..].iter().all(|&b| b == 0));
    assert_eq!(
        backend.lock().unwrap().scanout_reads,
        [(31, 16, 16), (31, 9, 12)]
    );
}

#[test]
fn failed_shifted_read_waits_for_visible_flush_and_never_retries_at_origin() {
    let (mut dev, mut mem, backend) = fixture();
    dev.set_3d_scanout_deferred(true);
    dev.set_3d_scanout_async_present(true);
    {
        let mut host = backend.lock().unwrap();
        host.async_present = true;
        host.fail_next_scanout_read = true;
        host.scanout_images.insert(31, image(9));
    }
    bind(&mut dev, &mut mem, rect(19, 18, 1, 1));
    let pixel = flush_req(31, rect(19, 18, 1, 1));
    send(&mut dev, &mut mem, &pixel);
    drain(&mut dev);
    send(&mut dev, &mut mem, &flush_req(31, rect(0, 0, 16, 16)));
    drain(&mut dev);
    assert_eq!(dev.stats().scanout_readbacks, 0);
    assert!(dev.gpu.scanout.iter().all(|&b| b == 0));
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);
    send(&mut dev, &mut mem, &pixel);
    drain(&mut dev);
    assert_eq!(&dev.gpu.scanout[..4], &[19, 18, 9, 0]);
    assert!(dev.gpu.scanout[4..].iter().all(|&b| b == 0));
    assert_eq!(
        backend.lock().unwrap().scanout_sources,
        [ScanoutSource {
            x: 19,
            y: 18,
            width: 1,
            height: 1
        }; 2]
    );
}
