//! Rendered page flips report changes since the previous guest flip, not the
//! last frame the CPU display managed to publish.

use super::super::*;
use super::helpers::*;
use crate::virtio_gpu_3d::{MockBackend, VIRTIO_GPU_CMD_RESOURCE_CREATE_3D};
use std::sync::{Arc, Mutex};

fn send(dev: &mut VirtioPciGpu, mem: &mut TestMem, req: &[u8]) {
    let reply = submit_control(dev, mem, req, 24);
    assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
}

fn service(dev: &mut VirtioPciGpu) {
    dev.gpu.queue_scanout_deadline(); // Fresh flush.
    dev.gpu.queue_scanout_deadline(); // Dispatch.
    dev.gpu.queue_scanout_deadline(); // Collect if ready.
}

fn check_skipped_flip(in_flight: bool) {
    const BASE: u32 = 30;
    const A: u32 = 31;
    const B: u32 = 32;
    let backend = Arc::new(Mutex::new(MockBackend::new_venus()));
    let mut dev = VirtioPciGpu::with_3d_backend(16, 16, Box::new(backend.clone()));
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    dev.set_3d_scanout_deferred(true);
    dev.set_3d_scanout_async_present(true);
    backend.lock().unwrap().async_present = true;

    // Coherent host images: A changes two pixels, B changes only the second.
    for (id, first, second) in [(BASE, 0x10, 0x11), (A, 0xa0, 0xa1), (B, 0xa0, 0xb1)] {
        let mut create = ctrl_req(VIRTIO_GPU_CMD_RESOURCE_CREATE_3D);
        for field in [id, 2, FORMAT_B8G8R8A8_UNORM, 0x8a, 16, 16, 1, 1, 0, 0, 0, 0] {
            create.extend_from_slice(&field.to_le_bytes());
        }
        send(&mut dev, &mut mem, &create);
        let mut pixels = vec![0x44; scanout_len(16, 16)];
        pixels[..4].fill(first);
        pixels[4..8].fill(second);
        backend.lock().unwrap().scanout_images.insert(id, pixels);
    }
    let flush = |id, x, width, height| {
        let area = Rect {
            x,
            y: 0,
            width,
            height,
        };
        flush_req(id, area)
    };
    send(&mut dev, &mut mem, &set_scanout_req(BASE, 16, 16));
    send(&mut dev, &mut mem, &flush(BASE, 0, 16, 16));
    service(&mut dev);
    assert_eq!((dev.gpu.scanout[0], dev.gpu.scanout[4]), (0x10, 0x11));
    let scratch = dev.gpu.scanout_readback_scratch.as_ptr();

    send(&mut dev, &mut mem, &set_scanout_req(A, 16, 16));
    send(&mut dev, &mut mem, &flush(A, 0, 2, 1));
    if in_flight {
        backend.lock().unwrap().async_present_stall = true;
        service(&mut dev);
    }
    send(&mut dev, &mut mem, &set_scanout_req(B, 16, 16));
    if in_flight {
        // A can retire between B's SET_SCANOUT and RESOURCE_FLUSH.
        backend.lock().unwrap().async_present_stall = false;
        dev.gpu.queue_scanout_deadline();
        assert_eq!(dev.gpu.async_present.cancelled(), 1);
        assert_eq!(dev.gpu.scanout[4], 0x11, "never publish stale A");
    }
    send(&mut dev, &mut mem, &flush(B, 1, 1, 1));
    service(&mut dev);
    let frame = dev.scanout().unwrap();
    assert_eq!((frame.bytes[0], frame.bytes[4]), (0xa0, 0xb1));
    assert_eq!(frame.bytes.as_ptr(), scratch, "B promoted by swap");
    let reads = if in_flight { 3 } else { 2 };
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), reads);

    // Both subsequent clean flips must composite their single pixel in place.
    for (id, value) in [(A, 0xa1), (B, 0xb1)] {
        send(&mut dev, &mut mem, &set_scanout_req(id, 16, 16));
        send(&mut dev, &mut mem, &flush(id, 1, 1, 1));
        service(&mut dev);
        assert_eq!(dev.gpu.scanout[4], value);
        assert_eq!(dev.gpu.scanout.as_ptr(), scratch);
    }
}

#[test]
fn partial_flip_recovers_damage_from_cancelled_readback() {
    check_skipped_flip(true);
}

#[test]
fn partial_flip_recovers_damage_from_undispatched_frame() {
    check_skipped_flip(false);
}
