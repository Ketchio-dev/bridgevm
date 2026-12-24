//! A failed host transfer is not itself work. The next guest flush must also
//! show the pixels that didn't make it to the display.

use super::super::*;
use super::helpers::*;
use std::time::Duration;

fn flush(dev: &mut VirtioPciGpu, mem: &mut TestMem, damage: Rect) {
    let reply = submit_control(dev, mem, &flush_req(31, damage), 24);
    assert_eq!(read_le_u32(&reply, 0), Some(VIRTIO_GPU_RESP_OK_NODATA));
}

#[test]
fn a_failed_read_recovers_on_the_next_flush() {
    let (mut dev, backend, mut mem) = rendered_scanout_dev();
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
    dev.gpu.service_scanout_readback();
    let path = trace_test_path("failed-readback").with_extension("fb");
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));

    {
        let mut host = backend.lock().unwrap();
        host.scanout_images.get_mut(&31).unwrap()[..4].fill(0xa0);
        host.fail_next_scanout_read = true;
    }
    flush(&mut dev, &mut mem, a);
    assert!(dev.gpu.service_scanout_readback().is_some(), "paced");
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);
    dev.set_3d_scanout_readback_interval(interval);
    assert_eq!(dev.gpu.service_scanout_readback(), None);
    dev.gpu.service_scanout_readback(); // No automatic retry, even though the mock would succeed.
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
    assert_eq!(&dev.scanout().unwrap().bytes[..12], &[0x11; 12]);
    let republished = path.exists();

    // Same resource, disjoint update. Only B is newly dirty in the guest.
    backend.lock().unwrap().scanout_images.get_mut(&31).unwrap()[8..12].fill(0xb0);
    flush(&mut dev, &mut mem, b);
    dev.gpu.service_scanout_readback();
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 3);
    let published = std::fs::read(&path).unwrap();
    std::fs::remove_file(path).unwrap();
    let frame = dev.scanout().unwrap();
    assert_eq!(&published[64..76], &frame.bytes[..12]);
    assert_eq!(&frame.bytes[8..12], &[0xb0; 4]);
    assert_eq!(&frame.bytes[4..8], &[0x11; 4]);
    assert_eq!(&frame.bytes[..4], &[0xa0; 4]);
    assert!(!republished, "a failed transfer republished the old frame");
    assert_eq!(dev.gpu.service_scanout_readback(), None);
}

// The EDID offers 1024x768 whatever size the window asked for. The display then
// has that size; the host texture may stay larger.
#[test]
fn a_mode_smaller_than_the_texture_shows_only_its_view() {
    let (mut dev, backend, mut mem) = rendered_scanout_dev();
    let path = trace_test_path("smaller-view").with_extension("fb");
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
    let corner = (767 * 1024 + 1023) * 4;
    backend.lock().unwrap().scanout_images.insert(31, pixels);
    flush(&mut dev, &mut mem, area(0, 0, 1280, 800));
    dev.gpu.service_scanout_readback();
    let file = std::fs::read(&path).unwrap();
    let frame = dev.scanout().unwrap();
    assert_eq!((frame.width, frame.height, frame.stride), (1024, 768, 4096));
    assert_eq!(&file[64..], frame.bytes);
    assert_eq!(&frame.bytes[corner..corner + 4], &[0x77; 4]);
    assert_eq!(&file[64 + 4096..64 + 4100], &[0x55; 4], "second row");

    // Two unrelated flushes must not union into a visible rectangle.
    flush(&mut dev, &mut mem, area(0, 0, 0, 768));
    flush(&mut dev, &mut mem, right);
    flush(&mut dev, &mut mem, below);
    dev.gpu.service_scanout_readback();
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 1);
    assert_eq!(std::fs::read(&path).unwrap(), file);

    // Recovery must wait for visible damage, then restore only this view.
    {
        let mut host = backend.lock().unwrap();
        host.scanout_images.get_mut(&31).unwrap()[..4].fill(0xa0);
        host.fail_next_scanout_read = true;
    }
    flush(&mut dev, &mut mem, area(0, 0, 1, 1));
    dev.gpu.service_scanout_readback();
    flush(&mut dev, &mut mem, right);
    flush(&mut dev, &mut mem, below);
    dev.gpu.service_scanout_readback();
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
    assert_eq!(std::fs::read(&path).unwrap(), file);
    flush(&mut dev, &mut mem, area(1023, 767, 2, 2));
    dev.gpu.service_scanout_readback();
    let recovered = std::fs::read(&path).unwrap();
    std::fs::remove_file(path).unwrap();
    assert_eq!(&recovered[64..68], &[0xa0; 4]);
    assert_eq!(&recovered[68..], &file[68..]);
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 3);
}

#[test]
fn a_smaller_mode_is_read_whole_on_its_first_flush() {
    let (mut dev, _backend, mut mem) = rendered_scanout_dev();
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
    dev.gpu.service_scanout_readback();
    let frame = dev.scanout().unwrap();
    assert_eq!(&frame.bytes[..8], &[0, 1, 2, 3, 4, 5, 6, 7]);
}

fn check_view_change(shrink: bool, failed: bool) {
    let (mut dev, backend, mut mem) = rendered_scanout_dev();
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
        host.stall_scanout_reads = !failed;
        host.fail_next_scanout_read = failed;
    }
    flush(&mut dev, &mut mem, pixel);
    dev.gpu.service_scanout_readback();
    // A is still visible after the view changes. B is an adjacent update,
    // queued behind the worker on shrink or after collection on expansion.
    backend.lock().unwrap().scanout_images.get_mut(&31).unwrap()[4..8].fill(0xb1);
    let b = Rect { x: 1, ..pixel };
    if shrink {
        flush(&mut dev, &mut mem, b);
    }
    bind(&mut dev, &mut mem, shrink);
    backend.lock().unwrap().finish_scanout_reads();
    dev.gpu.service_scanout_readback();
    // On shrink, B's own read follows the discarded one.
    assert_eq!(
        path.exists(),
        shrink,
        "no stale completion or bind-time repaint"
    );
    if !shrink {
        assert_eq!(dev.gpu.service_scanout_readback(), None);
        flush(&mut dev, &mut mem, b);
    }
    dev.gpu.service_scanout_readback();
    let file = std::fs::read(&path).unwrap();
    std::fs::remove_file(path).unwrap();
    assert_eq!(&file[64..], dev.scanout().unwrap().bytes);
    assert_eq!(&file[68..72], &[0xb1; 4]);
    assert_eq!(&file[64..68], &[0xa0; 4]);
    assert_eq!(&file[72..76], &[0x55; 4], "the new size is read whole");
    assert_eq!(backend.lock().unwrap().scanout_reads.len(), 2);
}

#[test]
fn a_mode_set_behind_a_queued_flush_shows_the_whole_smaller_frame() {
    check_view_change(true, false);
}

#[test]
fn a_mode_set_during_a_present_shows_the_whole_larger_frame() {
    check_view_change(false, false);
}

#[test]
fn a_mode_set_after_a_failed_read_shows_the_whole_larger_frame() {
    check_view_change(false, true);
}
