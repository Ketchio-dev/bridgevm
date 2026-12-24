//! A failed host transfer is not itself work. The next guest flush must also
//! show the pixels that didn't make it to the display.

use super::super::*;
use super::helpers::*;
use std::time::Duration;

fn flush(dev: &mut VirtioPciGpu, mem: &mut TestMem, damage: Rect) {
    let reply = submit_control(dev, mem, &flush_req(31, damage), 24);
    assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
}

fn drain(dev: &mut VirtioPciGpu) {
    dev.service_deferred_3d_scanout(); // Fresh flush.
    dev.service_deferred_3d_scanout(); // Dispatch or inline read.
    dev.service_deferred_3d_scanout(); // Collect if async.
}

fn check_recovery(deferred: bool, asynchronous: bool) {
    let (mut dev, backend, mut mem) = deferred_scanout_dev();
    dev.set_3d_scanout_deferred(deferred);
    dev.set_3d_scanout_async_present(asynchronous);
    backend.lock().unwrap().async_present = asynchronous;
    let interval = Duration::from_secs(60);
    dev.set_3d_scanout_readback_interval(interval);
    let a = Rect {
        x: 0,
        y: 0,
        width: 1,
        height: 1,
    };
    let b = Rect { x: 2, ..a };
    backend
        .lock()
        .unwrap()
        .scanout_images
        .insert(31, vec![0x11; scanout_len(1280, 800)]);
    submit_control(&mut dev, &mut mem, &flush_res_31(), 24);
    drain(&mut dev);
    assert_eq!(dev.stats().scanout_readbacks, 1);
    let path =
        trace_test_path(&format!("failed-readback-{deferred}-{asynchronous}")).with_extension("fb");
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));

    {
        let mut host = backend.lock().unwrap();
        host.scanout_images.get_mut(&31).unwrap()[..4].fill(0xa0);
        host.fail_next_scanout_read = true;
    }
    // Inline transfers must be due at submission. Deferred A first waits for
    // pacing; resetting the interval then releases it without sleeping.
    if !deferred {
        dev.set_3d_scanout_readback_interval(interval);
    }
    flush(&mut dev, &mut mem, a);
    if deferred {
        drain(&mut dev);
        assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);
        dev.set_3d_scanout_readback_interval(interval);
    }
    drain(&mut dev);
    assert_eq!(dev.gpu.queue_scanout_deadline(), None);
    drain(&mut dev); // No automatic retry, even though the mock would succeed.
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
    assert_eq!(dev.stats().scanout_readbacks, 1);
    assert_eq!(&dev.scanout().unwrap().bytes[..12], &[0x11; 12]);
    let republished = path.exists();

    // Same resource, disjoint update. Only B is newly dirty in the guest.
    backend.lock().unwrap().scanout_images.get_mut(&31).unwrap()[8..12].fill(0xb0);
    flush(&mut dev, &mut mem, b);
    drain(&mut dev);
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 3);
    assert_eq!(dev.stats().scanout_readbacks, 2);
    let published = std::fs::read(&path).unwrap();
    std::fs::remove_file(path).unwrap();
    let frame = dev.scanout().unwrap();
    assert_eq!(&published[64..76], &frame.bytes[..12]);
    assert_eq!(&frame.bytes[8..12], &[0xb0; 4]);
    assert_eq!(&frame.bytes[4..8], &[0x11; 4]);
    assert_eq!(&frame.bytes[..4], &[0xa0; 4]);
    assert!(!republished, "a failed transfer republished the old frame");
    assert_eq!(dev.gpu.queue_scanout_deadline(), None);
}

// The EDID offers 1024x768 even when the active display is 1280x800.
// Binding that source view doesn't resize the display or the host texture.
fn check_smaller_cpu_view(deferred: bool, asynchronous: bool) {
    let (mut dev, backend, mut mem) = deferred_scanout_dev();
    dev.set_3d_scanout_deferred(deferred);
    dev.set_3d_scanout_async_present(asynchronous);
    backend.lock().unwrap().async_present = asynchronous;
    let path =
        trace_test_path(&format!("smaller-view-{deferred}-{asynchronous}")).with_extension("fb");
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    let set = set_scanout_req(31, 1024, 768);
    let reply = submit_control(&mut dev, &mut mem, &set, 24);
    assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    assert_eq!(dev.display_resolution(), (1280, 800));
    assert!(dev.gpu.three_d.local_3d_backing(31).is_none());
    let area = |x, y, width, height| Rect {
        x,
        y,
        width,
        height,
    };
    let right = area(1024, 0, 256, 768);
    let below = area(0, 768, 1024, 32);
    let mut pixels = vec![0x55; scanout_len(1280, 800)];
    let corner = (767 * 1280 + 1023) * 4;
    pixels[corner..corner + 4].fill(0x77);
    backend.lock().unwrap().scanout_images.insert(31, pixels);
    flush(&mut dev, &mut mem, area(0, 0, 1280, 800));
    drain(&mut dev);
    let file = std::fs::read(&path).unwrap();
    let frame = dev.scanout().unwrap();
    assert_eq!((frame.width, frame.height, frame.stride), (1280, 800, 5120));
    assert_eq!(&file[64..], frame.bytes);
    assert_eq!(&frame.bytes[corner..corner + 4], &[0x77; 4]);
    assert_eq!(&file[64 + 4096..64 + 4100], &[0; 4], "right of view");
    let bottom = 768 * 5120;
    assert_eq!(&frame.bytes[bottom..bottom + 4], &[0; 4], "below view");

    // Two unrelated flushes must not union into a visible rectangle.
    flush(&mut dev, &mut mem, area(0, 0, 0, 768));
    flush(&mut dev, &mut mem, right);
    flush(&mut dev, &mut mem, below);
    drain(&mut dev);
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);
    assert_eq!(std::fs::read(&path).unwrap(), file);

    // Recovery must wait for visible damage, then restore only this view.
    {
        let mut host = backend.lock().unwrap();
        host.scanout_images.get_mut(&31).unwrap()[..4].fill(0xa0);
        host.fail_next_scanout_read = true;
    }
    flush(&mut dev, &mut mem, area(0, 0, 1, 1));
    drain(&mut dev);
    flush(&mut dev, &mut mem, right);
    flush(&mut dev, &mut mem, below);
    drain(&mut dev);
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
    assert_eq!(std::fs::read(&path).unwrap(), file);
    flush(&mut dev, &mut mem, area(1023, 767, 2, 2));
    drain(&mut dev);
    let recovered = std::fs::read(&path).unwrap();
    std::fs::remove_file(path).unwrap();
    assert_eq!(&recovered[64..68], &[0xa0; 4]);
    assert_eq!(&recovered[68..], &file[68..]);
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 3);
}

#[test]
fn smaller_cpu_view_inline() {
    check_smaller_cpu_view(false, false);
}

#[test]
fn smaller_cpu_view_deferred() {
    check_smaller_cpu_view(true, false);
}

#[test]
fn smaller_cpu_view_async() {
    check_smaller_cpu_view(true, true);
}

#[test]
fn smaller_cpu_view_clips_old_pending_damage_before_union() {
    let (mut dev, backend, mut mem) = deferred_scanout_dev();
    dev.set_3d_scanout_async_present(true);
    backend.lock().unwrap().async_present = true;
    let pixel = Rect {
        x: 0,
        y: 0,
        width: 1,
        height: 1,
    };
    // This pending pixel falls outside the next view of the same resource.
    flush(&mut dev, &mut mem, Rect { x: 1024, ..pixel });
    let set = set_scanout_req(31, 1024, 768);
    let reply = submit_control(&mut dev, &mut mem, &set, 24);
    assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    flush(&mut dev, &mut mem, pixel);
    drain(&mut dev);
    let frame = dev.scanout().unwrap();
    assert_eq!(&frame.bytes[..8], &[0, 1, 2, 3, 0, 0, 0, 0]);
}

fn check_view_change(shrink: bool, failed: bool) {
    let (mut dev, backend, mut mem) = deferred_scanout_dev();
    dev.set_3d_scanout_async_present(true);
    backend.lock().unwrap().async_present = true;
    let path = trace_test_path(&format!("view-change-{shrink}-{failed}")).with_extension("fb");
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    let bind = |dev: &mut VirtioPciGpu, mem: &mut TestMem, small| {
        let (w, h) = if small { (1024, 768) } else { (1280, 800) };
        let reply = submit_control(dev, mem, &set_scanout_req(31, w, h), 24);
        assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
    };
    let pixel = Rect {
        x: 0,
        y: 0,
        width: 1,
        height: 1,
    };
    bind(&mut dev, &mut mem, !shrink);
    {
        let mut host = backend.lock().unwrap();
        let mut image = vec![0x55; scanout_len(1280, 800)];
        image[..4].fill(0xa0);
        host.scanout_images.insert(31, image);
        host.async_present_stall = !failed;
        host.fail_next_scanout_read = failed;
    }
    flush(&mut dev, &mut mem, pixel);
    drain(&mut dev);
    // A is still visible after the view changes. B is an adjacent update,
    // queued behind the worker on shrink or after collection on expansion.
    backend.lock().unwrap().scanout_images.get_mut(&31).unwrap()[4..8].fill(0xb1);
    let b = Rect { x: 1, ..pixel };
    if shrink {
        flush(&mut dev, &mut mem, b);
    }
    bind(&mut dev, &mut mem, shrink);
    backend.lock().unwrap().async_present_stall = false;
    dev.gpu.queue_scanout_deadline();
    assert!(!path.exists(), "no stale completion or bind-time repaint");
    if !shrink {
        assert_eq!(dev.gpu.queue_scanout_deadline(), None);
        flush(&mut dev, &mut mem, b);
    }
    drain(&mut dev);
    let file = std::fs::read(&path).unwrap();
    std::fs::remove_file(path).unwrap();
    assert_eq!(&file[64..], dev.scanout().unwrap().bytes);
    assert_eq!(&file[68..72], &[0xb1; 4]);
    assert_eq!(&file[64..68], &[0xa0; 4]);
    assert_eq!(&file[72..76], &[0; 4], "no implicit full repaint");
    assert_eq!(&file[64 + 4096..68 + 4096], &[0; 4]);
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
    assert_eq!(dev.stats().scanout_readbacks, 1);
}

#[test]
fn view_change_preserves_queued_damage_on_shrink() {
    check_view_change(true, false);
}

#[test]
fn view_change_preserves_cancelled_damage_on_expansion() {
    check_view_change(false, false);
}

#[test]
fn view_change_preserves_failed_damage_on_expansion() {
    check_view_change(false, true);
}

#[test]
fn failed_inline_readback_recovers_on_next_flush() {
    check_recovery(false, false);
}

#[test]
fn failed_deferred_readback_recovers_on_next_flush() {
    check_recovery(true, false);
}

#[test]
fn failed_async_readback_recovers_on_next_flush() {
    check_recovery(true, true);
}
