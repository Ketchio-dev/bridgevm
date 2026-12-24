//! HOST3D blob scanouts: flushes publish straight from the mapped blob, and
//! a blob stays mapped across flips until it goes away.

use super::super::fb_sink_header::{DAMAGE_RECT_OFFSET, DAMAGE_TAG_OFFSET};
use super::super::*;
use super::helpers::*;
use crate::virtio_gpu_3d;
use crate::virtio_gpu_3d::MockBackend;
use crate::virtio_gpu_3d::VIRTIO_GPU_BLOB_MEM_HOST3D;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const W: u32 = 4;
const H: u32 = 3;
const STRIDE: u32 = W * 4;
const SIZE: usize = (STRIDE * H) as usize;

fn rect(x: u32, y: u32, width: u32, height: u32) -> Rect {
    Rect {
        x,
        y,
        width,
        height,
    }
}

fn fb_path() -> PathBuf {
    static NEXT: AtomicU64 = AtomicU64::new(0);
    std::env::temp_dir().join(format!(
        "bridgevm-blob-present-{}-{}.fb",
        std::process::id(),
        NEXT.fetch_add(1, Ordering::Relaxed)
    ))
}

/// A `W`x`H` display whose guest owns HOST3D blobs, each backed by one of
/// `buffers` (BGRA, alpha 0xff).
struct Guest {
    dev: VirtioPciGpu,
    backend: Arc<Mutex<MockBackend>>,
    mem: TestMem,
    buffers: Vec<Vec<u8>>,
}

fn guest_with_blobs(ids: &[u32]) -> Guest {
    let backend = Arc::new(Mutex::new(MockBackend::new_venus()));
    let mut dev = VirtioPciGpu::with_3d_backend(W, H, Box::new(backend.clone()));
    let mut mem = TestMem::new(0x4000_0000, 0x30000);
    let mut buffers = Vec::new();
    for (index, &id) in ids.iter().enumerate() {
        let mut pixels = vec![0u8; SIZE];
        for pixel in pixels.chunks_exact_mut(4) {
            pixel.copy_from_slice(&[index as u8 + 1, 0x22, 0x33, 0xff]);
        }
        backend.lock().unwrap().mapped.insert(
            id,
            virtio_gpu_3d::MappedBlob {
                host_ptr: pixels.as_mut_ptr(),
                size: SIZE,
                map_info: 0,
            },
        );
        buffers.push(pixels);
        let create = create_blob_req(id, VIRTIO_GPU_BLOB_MEM_HOST3D, SIZE as u64, &[]);
        command(&mut dev, &mut mem, &create);
    }
    Guest {
        dev,
        backend,
        mem,
        buffers,
    }
}

fn command(dev: &mut VirtioPciGpu, mem: &mut TestMem, request: &[u8]) {
    assert_eq!(
        read_le_u32(&submit_control(dev, mem, request, 24), 0),
        Some(VIRTIO_GPU_RESP_OK_NODATA)
    );
}

fn flip(dev: &mut VirtioPciGpu, mem: &mut TestMem, id: u32) {
    let set = set_scanout_blob_req(id, W, H, FORMAT_B8G8R8A8_UNORM, STRIDE, 0);
    command(dev, mem, &set);
}

/// The queue thread starts: control kicks only wake it, and blob flushes
/// copy without the platform lock.
fn start_queue_thread(dev: &mut VirtioPciGpu) {
    assert!(dev.set_queue_wake(Arc::default()));
    dev.set_unlocked_copy(true);
}

/// The guest kicks `request` (at submit_control's rings), then the queue
/// thread's pass runs it under the lock.
fn kick_then_pass(dev: &mut VirtioPciGpu, mem: &mut TestMem, request: &[u8]) {
    submit_control_readable_descs(dev, mem, &[request], 24);
    dev.service_queue(mem);
}

fn used_idx(mem: &TestMem) -> u16 {
    u16::from_le_bytes(mem.read(0x4000_3002, 2).try_into().unwrap())
}

/// The display file's pixels.
fn published(path: &Path) -> Vec<u8> {
    std::fs::read(path).unwrap()[64..64 + SIZE].to_vec()
}

/// A whole BGRA frame of `pixel`, and how the display file shows it.
fn draw(buffer: &mut [u8], pixel: [u8; 3]) -> Vec<u8> {
    let [b, g, r] = pixel;
    buffer.copy_from_slice(&[b, g, r, 0xff].repeat((W * H) as usize));
    [b, g, r, 0].repeat((W * H) as usize)
}

fn unref(dev: &mut VirtioPciGpu, mem: &mut TestMem, id: u32) {
    let mut unref = ctrl_req(VIRTIO_GPU_CMD_RESOURCE_UNREF);
    unref.extend_from_slice(&id.to_le_bytes());
    unref.extend_from_slice(&0u32.to_le_bytes());
    command(dev, mem, &unref);
}

#[test]
fn blob_flush_publishes_only_its_rect_with_that_damage() {
    let Guest {
        mut dev,
        mut mem,
        mut buffers,
        backend: _backend,
    } = guest_with_blobs(&[40]);
    let path = fb_path();
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    flip(&mut dev, &mut mem, 40);
    command(&mut dev, &mut mem, &flush_req(40, rect(0, 0, W, H)));

    // The guest draws two pixels of row 1 and flushes just those.
    for x in 1..3 {
        let at = (STRIDE + x * 4) as usize;
        buffers[0][at..at + 4].copy_from_slice(&[0x99, 0x88, 0x77, 0xff]);
    }
    let before = dev.gpu.scanout.clone();
    command(&mut dev, &mut mem, &flush_req(40, rect(1, 1, 2, 1)));

    let file = std::fs::read(&path).unwrap();
    let sequence = u64::from_le_bytes(file[24..32].try_into().unwrap());
    let tag = u32::from_le_bytes(
        file[DAMAGE_TAG_OFFSET..DAMAGE_TAG_OFFSET + 4]
            .try_into()
            .unwrap(),
    );
    let damage: Vec<u16> = file[DAMAGE_RECT_OFFSET..DAMAGE_RECT_OFFSET + 8]
        .chunks_exact(2)
        .map(|word| u16::from_le_bytes([word[0], word[1]]))
        .collect();
    assert_eq!((sequence, tag), (4, 4), "the second frame's own damage");
    assert_eq!(
        damage,
        [1, 1, 2, 1],
        "the flushed rect, not the whole frame"
    );
    let mut expected: Vec<u8> = [1, 0x22, 0x33, 0].repeat((W * H) as usize);
    for x in 1..3 {
        let at = (STRIDE + x * 4) as usize;
        expected[at..at + 4].copy_from_slice(&[0x99, 0x88, 0x77, 0]);
    }
    assert_eq!(&file[64..64 + SIZE], expected.as_slice());
    assert_eq!(
        dev.gpu.scanout, before,
        "the flush itself copies nothing here"
    );
    assert_eq!(
        dev.scanout().unwrap().bytes,
        expected.as_slice(),
        "readers catch up"
    );
    std::fs::remove_file(path).unwrap();
}

#[test]
fn a_blob_flush_copies_on_the_queue_thread_and_completes_at_its_finish() {
    let Guest {
        mut dev,
        backend,
        mut mem,
        mut buffers,
    } = guest_with_blobs(&[45]);
    let path = fb_path();
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    flip(&mut dev, &mut mem, 45);
    command(&mut dev, &mut mem, &flush_req(45, rect(0, 0, W, H)));
    let old = published(&path);
    start_queue_thread(&mut dev);

    let new = draw(&mut buffers[0], [0x44, 0x55, 0x66]);
    let used = used_idx(&mem);
    kick_then_pass(&mut dev, &mut mem, &flush_req(45, rect(0, 0, W, H)));
    let mut copy = dev
        .take_copy()
        .expect("the blob flush left its copy for the queue thread");
    assert_eq!(published(&path), old, "nothing copied under the lock");
    copy.run(&mem);
    assert_eq!(published(&path), new, "the unlocked copy published it");
    assert_eq!(used_idx(&mem), used, "the flush completes at the finish");
    dev.finish_copy(copy, &mut mem);
    assert_eq!(used_idx(&mem), used + 1);
    assert_eq!(
        read_le_u32(&mem.read(0x4000_9000, 4), 0),
        Some(VIRTIO_GPU_RESP_OK_NODATA)
    );
    assert!(dev.take_copy().is_none());
    assert_eq!(
        dev.scanout().unwrap().bytes,
        new.as_slice(),
        "readers catch up"
    );

    // A device reset between the take and the finish.
    draw(&mut buffers[0], [0x77, 0x88, 0x99]);
    kick_then_pass(&mut dev, &mut mem, &flush_req(45, rect(0, 0, W, H)));
    let mut copy = dev.take_copy().expect("the second flush's copy");
    pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
    assert_eq!(
        backend.lock().unwrap().unmapped,
        [45],
        "the reset released it"
    );
    // The renderer's reset freed the blob; its memory holds something else.
    buffers[0].fill(0xee);
    copy.run(&mem);
    dev.finish_copy(copy, &mut mem);
    assert_eq!(used_idx(&mem), used + 1, "the old chain is not posted");
    assert_eq!(published(&path), new, "nothing read after the reset");
    assert!(
        dev.gpu.fb_sink.is_some(),
        "the display file's writer is back"
    );
    assert!(!dev.gpu.scanout_bound());
    std::fs::remove_file(path).unwrap();
}

#[test]
fn a_device_reset_waits_for_a_blob_copy_reading_the_mapping() {
    let Guest {
        mut dev,
        backend,
        mut mem,
        mut buffers,
    } = guest_with_blobs(&[46]);
    let path = fb_path();
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    flip(&mut dev, &mut mem, 46);
    start_queue_thread(&mut dev);
    let frame = draw(&mut buffers[0], [0x12, 0x34, 0x56]);
    // Another writer of the file, as the ramfb exporter is: holding its lock
    // stops the copy in the middle of its read.
    let other_writer = dev.gpu.fb_sink.as_ref().unwrap().share();
    let display_file_lock = other_writer.lock_shared();
    let used = used_idx(&mem);
    kick_then_pass(&mut dev, &mut mem, &flush_req(46, rect(0, 0, W, H)));
    let mut copy = dev
        .take_copy()
        .expect("the blob flush left its copy for the queue thread");
    let reset_done = AtomicBool::new(false);
    let copy = std::thread::scope(|s| {
        let queue_thread = s.spawn(move || {
            copy.run(&TestMem::new(0, 0));
            copy
        });
        let give_up = Instant::now() + Duration::from_secs(5);
        while dev.gpu.copy_epoch.try_lock().is_ok() {
            assert!(Instant::now() < give_up, "the copy never started reading");
            std::thread::yield_now();
        }
        // Another vCPU resets the device meanwhile.
        let vcpu = s.spawn(|| {
            pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
            reset_done.store(true, Ordering::SeqCst);
        });
        std::thread::sleep(Duration::from_millis(50));
        assert!(!reset_done.load(Ordering::SeqCst), "the reset waits");
        assert!(backend.lock().unwrap().unmapped.is_empty(), "still mapped");
        drop(display_file_lock);
        let copy = queue_thread.join().unwrap();
        vcpu.join().unwrap();
        copy
    });
    assert_eq!(
        backend.lock().unwrap().unmapped,
        [46],
        "unmapped after the read"
    );
    assert_eq!(published(&path), frame, "the read finished first");
    dev.finish_copy(copy, &mut mem);
    assert_eq!(used_idx(&mem), used, "the old chain is not posted");
    assert!(dev.gpu.fb_sink.is_some());
    std::fs::remove_file(path).unwrap();
}

#[test]
fn a_late_flush_of_the_old_buffer_does_not_show_the_new_one_early() {
    for new_height in [H, H - 1] {
        let Guest {
            mut dev,
            mut mem,
            mut buffers,
            backend: _backend,
        } = guest_with_blobs(&[47, 48]);
        let path = fb_path();
        dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
        flip(&mut dev, &mut mem, 47);
        command(&mut dev, &mut mem, &flush_req(47, rect(0, 0, W, H)));
        let shown = std::fs::read(&path).unwrap();
        // The new buffer is bound, maybe in a new mode, but not drawn yet.
        buffers[1].fill(0);
        dev.request_display_resolution(W, new_height);
        bind(&mut dev, &mut mem, 48, new_height, RGB10A2);
        command(&mut dev, &mut mem, &flush_req(47, rect(0, 0, W, H)));
        assert_eq!(std::fs::read(&path).unwrap(), shown, "height {new_height}");
        // Its own flush shows it.
        let want = draw_format(&mut buffers[1], RGB10A2, 0x30);
        command(&mut dev, &mut mem, &flush_req(48, rect(0, 0, W, H)));
        let len = (STRIDE * new_height) as usize;
        assert_eq!(published(&path)[..len], want[..len]);
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn a_blob_that_replaces_another_kind_of_scanout_is_published_whole() {
    let Guest {
        mut dev,
        mut mem,
        mut buffers,
        backend: _backend,
    } = guest_with_blobs(&[58, 59]);
    let path = fb_path();
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    let mut show =
        |dev: &mut VirtioPciGpu, mem: &mut TestMem, buffer: usize, format, seed, area| {
            let want = draw_format(&mut buffers[buffer], format, seed);
            let id = 58 + buffer as u32;
            bind(dev, mem, id, H, format);
            command(dev, mem, &flush_req(id, area));
            want
        };
    let (whole, part) = (rect(0, 0, W, H), rect(1, 1, 2, 1));
    let first = show(&mut dev, &mut mem, 0, FORMAT_B8G8R8A8_UNORM, 0x10, whole);
    assert_eq!(published(&path), first);
    // A flip in the same layout changes what the guest says it changed.
    let flipped = show(&mut dev, &mut mem, 1, FORMAT_B8G8R8A8_UNORM, 0x40, part);
    let changed = (STRIDE + 4) as usize..(STRIDE + 12) as usize;
    let mut want = first;
    want[changed.clone()].copy_from_slice(&flipped[changed]);
    assert_eq!(published(&path), want);
    // Another format, then a display that was off: nothing on it is this blob's.
    let ten_bit = show(&mut dev, &mut mem, 0, RGB10A2, 0x70, part);
    assert_eq!(published(&path), ten_bit, "another format");
    flip(&mut dev, &mut mem, 0);
    let back = show(&mut dev, &mut mem, 1, RGB10A2, 0xa0, part);
    assert_eq!(published(&path), back, "after no scanout");
    assert_eq!(dev.scanout().unwrap().bytes, back, "a screen capture");
    // The guest skips a buffer: what changed since it is not what changed here.
    bind(&mut dev, &mut mem, 58, H, RGB10A2);
    let after = show(&mut dev, &mut mem, 1, RGB10A2, 0xc0, part);
    assert_eq!(published(&path), after, "after a buffer never shown");
    std::fs::remove_file(path).unwrap();
}

#[test]
fn a_whole_screen_flush_publishes_only_the_rows_that_changed() {
    for format in BLOB_FORMATS {
        let Guest {
            mut dev,
            mut mem,
            mut buffers,
            backend: _backend,
        } = guest_with_blobs(&[60, 61]);
        let path = fb_path();
        dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
        let mut want = draw_format(&mut buffers[0], format, 0x10);
        draw_format(&mut buffers[1], format, 0x10);
        let mut flip = |dev: &mut VirtioPciGpu, id| {
            bind(dev, &mut mem, id, H, format);
            command(dev, &mut mem, &flush_req(id, rect(0, 0, W, H)));
            let file = std::fs::read(&path).unwrap();
            let sequence = u64::from_le_bytes(file[24..32].try_into().unwrap());
            let row = |at: usize| u16::from_le_bytes(file[at..at + 2].try_into().unwrap());
            let rows = (row(DAMAGE_RECT_OFFSET + 2), row(DAMAGE_RECT_OFFSET + 6));
            (sequence, rows, file)
        };
        let (sequence, rows, first) = flip(&mut dev, 60);
        assert_eq!((sequence, rows), (2, (0, H as u16)), "the first frame");
        // The next buffer holds the same picture: the file stays as it is, and
        // the display still belongs to the device, not to ramfb.
        let shown = |dev: &VirtioPciGpu| {
            let sink = dev.gpu.fb_sink.as_ref().unwrap();
            let newest = sink.lock_shared().newest;
            newest.unwrap().1
        };
        let before = shown(&dev);
        assert!(flip(&mut dev, 61).2 == first, "format {format}: rewritten");
        assert!(shown(&dev) > before);
        // One pixel of the middle row (the bottom goes in blocks), then the
        // first and the last rows.
        let mut other = vec![0; SIZE];
        let next = draw_format(&mut other, format, 0x90);
        for (id, changed, rows) in [
            (60, vec![(STRIDE + 8) as usize], (1, 2)),
            (61, vec![(STRIDE + 8) as usize, 0, SIZE - 4], (0, 3)),
        ] {
            for at in changed {
                buffers[id as usize - 60][at..at + 4].copy_from_slice(&other[at..at + 4]);
                want[at..at + 4].copy_from_slice(&next[at..at + 4]);
            }
            let (_, damage, file) = flip(&mut dev, id);
            assert_eq!(damage, rows, "format {format}");
            assert_eq!(file[64..64 + SIZE], want);
            assert_eq!(dev.scanout().unwrap().bytes, want, "a screen capture");
        }
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn flipping_between_two_blobs_and_back_maps_each_once() {
    let Guest {
        mut dev,
        backend,
        mut mem,
        // The mock reads these buffers through raw pointers: keep them alive.
        buffers: _buffers,
    } = guest_with_blobs(&[41, 42]);
    for id in [41, 42, 41, 42] {
        flip(&mut dev, &mut mem, id);
        command(&mut dev, &mut mem, &flush_req(id, rect(0, 0, W, H)));
    }

    let backend = backend.lock().unwrap();
    assert_eq!(backend.scanout_maps, [41, 42]);
    assert!(backend.unmapped.is_empty(), "{:?}", backend.unmapped);
}

#[test]
fn unref_releases_a_kept_mapping_and_disable_releases_the_rest() {
    let Guest {
        mut dev,
        backend,
        mut mem,
        // The mock reads these buffers through raw pointers: keep them alive.
        buffers: _buffers,
    } = guest_with_blobs(&[43, 44]);
    flip(&mut dev, &mut mem, 43);
    flip(&mut dev, &mut mem, 44);
    assert!(backend.lock().unwrap().unmapped.is_empty());

    unref(&mut dev, &mut mem, 43);
    assert_eq!(backend.lock().unwrap().unmapped, [43]);
    assert!(dev.gpu.scanout_bound(), "the bound blob stays");

    flip(&mut dev, &mut mem, 0);
    assert_eq!(backend.lock().unwrap().unmapped, [43, 44]);
    assert!(!dev.gpu.scanout_bound());
}

const RGBA8: u32 = 67;
const RGBX8: u32 = 134;
const RGB10A2: u32 = 8;
const XRGB8: u32 = 4;
const BLOB_FORMATS: [u32; 5] = [FORMAT_B8G8R8A8_UNORM, RGBA8, RGBX8, RGB10A2, XRGB8];

/// Pixel `i` of frame `seed`: red, green and blue always differ, so an
/// exchanged pair of channels cannot pass.
fn colour(seed: u8, i: usize) -> [u8; 3] {
    let v = seed.wrapping_add(i as u8 * 5);
    [v, v ^ 0x80, v.wrapping_add(0x33)]
}

/// Draw frame `seed` into a guest buffer of `format`; returns it as XRGB8888.
fn draw_format(buffer: &mut [u8], format: u32, seed: u8) -> Vec<u8> {
    let mut shown = Vec::new();
    for (i, pixel) in buffer.chunks_exact_mut(4).enumerate() {
        let [r, g, b] = colour(seed, i);
        let ten = |v: u8| (u32::from(v) * 1023 + 127) / 255;
        pixel.copy_from_slice(&match format {
            RGBA8 | RGBX8 => [r, g, b, 0xff],
            XRGB8 => [0xff, r, g, b],
            RGB10A2 => (ten(r) | ten(g) << 10 | ten(b) << 20 | 3 << 30).to_le_bytes(),
            _ => [b, g, r, 0xff],
        });
        shown.extend([b, g, r, 0]);
    }
    shown
}

fn bind(dev: &mut VirtioPciGpu, mem: &mut TestMem, id: u32, height: u32, format: u32) {
    let set = set_scanout_blob_req(id, W, height, format, STRIDE, 0);
    command(dev, mem, &set);
}

#[test]
fn every_scanout_format_is_shown_in_its_own_colours() {
    for format in BLOB_FORMATS {
        for unlocked in [false, true] {
            let Guest {
                mut dev,
                mut mem,
                mut buffers,
                backend: _backend,
            } = guest_with_blobs(&[50]);
            let path = fb_path();
            dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
            let mut want = draw_format(&mut buffers[0], format, 0x10);
            bind(&mut dev, &mut mem, 50, H, format);
            if unlocked {
                start_queue_thread(&mut dev);
            }
            let mut flush = |dev: &mut VirtioPciGpu, region| {
                let request = flush_req(50, region);
                if !unlocked {
                    return command(dev, &mut mem, &request);
                }
                kick_then_pass(dev, &mut mem, &request);
                let mut copy = dev.take_copy().expect("an unlocked copy");
                copy.run(&mem);
                dev.finish_copy(copy, &mut mem);
            };
            flush(&mut dev, rect(0, 0, W, H));
            assert_eq!(published(&path), want, "format {format} {unlocked}");
            assert_eq!(dev.scanout().unwrap().bytes, want, "a screen capture");
            // The next frame is flushed only where it changed.
            let next = draw_format(&mut buffers[0], format, 0x90);
            flush(&mut dev, rect(1, 1, 2, 1));
            let changed = (STRIDE + 4) as usize..(STRIDE + 12) as usize;
            want[changed.clone()].copy_from_slice(&next[changed]);
            assert_eq!(published(&path), want, "format {format} {unlocked} damage");
            let screen = dev.scanout().unwrap();
            assert_eq!(screen.bytes, want, "a screen capture");
            assert_eq!(screen.fourcc, crate::ramfb::DRM_FORMAT_XRGB8888);
            let file = std::fs::read(&path).unwrap();
            assert_eq!(
                read_le_u32(&file, 20),
                Some(crate::ramfb::DRM_FORMAT_XRGB8888)
            );
            std::fs::remove_file(path).unwrap();
        }
    }
}

#[test]
fn a_flip_between_formats_reads_each_blob_in_its_own() {
    for first in BLOB_FORMATS {
        for second in BLOB_FORMATS {
            let Guest {
                mut dev,
                mut mem,
                mut buffers,
                backend: _backend,
            } = guest_with_blobs(&[51, 52]);
            let path = fb_path();
            dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
            let old = draw_format(&mut buffers[0], first, 0x20);
            let new = draw_format(&mut buffers[1], second, 0xa0);
            bind(&mut dev, &mut mem, 51, H, first);
            command(&mut dev, &mut mem, &flush_req(51, rect(0, 0, W, H)));
            assert_eq!(published(&path), old);
            // Covering blob: published directly, `scanout` lags the old one.
            bind(&mut dev, &mut mem, 52, H, second);
            command(&mut dev, &mut mem, &flush_req(52, rect(0, 0, W, H)));
            assert_eq!(published(&path), new, "{first} to {second}");
            assert_eq!(dev.scanout().unwrap().bytes, new);
            // A shorter blob is a smaller display.
            command(&mut dev, &mut mem, &flush_req(52, rect(0, 0, W, H)));
            bind(&mut dev, &mut mem, 51, H - 1, first);
            command(&mut dev, &mut mem, &flush_req(51, rect(0, 0, W, H)));
            let covered = (STRIDE * (H - 1)) as usize;
            let short = &old[..covered];
            assert_eq!(
                &published(&path)[..covered],
                short,
                "{second} to a short {first}"
            );
            // Unbinding, a checkpoint and a reset keep or clear those pixels.
            command(&mut dev, &mut mem, &flush_req(51, rect(0, 0, W, H)));
            flip(&mut dev, &mut mem, 0);
            assert_eq!(dev.gpu.scanout, short);
            bind(&mut dev, &mut mem, 52, H, second);
            command(&mut dev, &mut mem, &flush_req(52, rect(0, 0, W, H)));
            let state = dev.snapshot_state();
            assert_eq!(dev.gpu.scanout, new, "checkpointed as shown");
            pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
            assert!(dev.gpu.scanout.iter().all(|&byte| byte == 0));
            dev.restore_state(&state);
            assert_eq!(published(&path), new, "restored as shown");
            std::fs::remove_file(path).unwrap();
        }
    }
}

#[test]
fn a_mode_set_to_another_format_shows_the_new_size() {
    for format in BLOB_FORMATS {
        let Guest {
            mut dev,
            mut mem,
            mut buffers,
            backend: _backend,
        } = guest_with_blobs(&[53, 54]);
        let path = fb_path();
        dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
        flip(&mut dev, &mut mem, 53);
        command(&mut dev, &mut mem, &flush_req(53, rect(0, 0, W, H)));
        assert!(dev.request_display_resolution(W, H - 1));
        let want = draw_format(&mut buffers[1], format, 0x40);
        bind(&mut dev, &mut mem, 54, H - 1, format);
        command(&mut dev, &mut mem, &flush_req(54, rect(0, 0, W, H - 1)));
        let len = (STRIDE * (H - 1)) as usize;
        assert_eq!(published(&path)[..len], want[..len], "format {format}");
        assert_eq!(dev.scanout().unwrap().bytes, &want[..len]);
        std::fs::remove_file(path).unwrap();
    }
}

#[test]
fn a_guest_memory_blob_is_converted_too() {
    for format in BLOB_FORMATS {
        let (mut dev, _mock) = dev_with_mock();
        let mut mem = TestMem::new(0x4000_0000, 0x30000);
        let mut pixels = vec![0u8; SIZE];
        let want = draw_format(&mut pixels, format, 0x60);
        // Split inside a row: it falls back to single pixels.
        mem.write(0x4001_0000, &pixels[..20]);
        mem.write(0x4001_1000, &pixels[20..]);
        let entries = [(0x4001_0000, 20), (0x4001_1000, SIZE as u32 - 20)];
        let blob = virtio_gpu_3d::VIRTIO_GPU_BLOB_MEM_GUEST;
        command(
            &mut dev,
            &mut mem,
            &create_blob_req(55, blob, SIZE as u64, &entries),
        );
        bind(&mut dev, &mut mem, 55, H, format);
        command(&mut dev, &mut mem, &flush_req(55, rect(0, 0, W, H)));
        let stride = dev.gpu.width as usize * 4;
        for y in 0..H as usize {
            let row = STRIDE as usize;
            assert_eq!(
                dev.gpu.scanout[y * stride..y * stride + row],
                want[y * row..(y + 1) * row],
                "format {format} row {y}"
            );
        }
    }
}

#[test]
fn a_blob_scanout_the_device_cannot_show_right_is_refused() {
    let Guest {
        mut dev,
        mut mem,
        buffers: _buffers,
        backend: _backend,
    } = guest_with_blobs(&[56]);
    let mut accepted = |format, height, stride, offset| {
        let set = set_scanout_blob_req(56, W, height, format, stride, offset);
        let reply = submit_control(&mut dev, &mut mem, &set, 24);
        read_le_u32(&reply, 0) == Some(VIRTIO_GPU_RESP_OK_NODATA)
    };
    // Half float, other channel orders, sRGB, depth and nonsense.
    for format in [0, 5, 7, 9, 68, 94, 100, 104, 121, u32::MAX] {
        assert!(!accepted(format, H, STRIDE, 0), "format {format}");
    }
    for format in BLOB_FORMATS {
        assert!(accepted(format, H, STRIDE, 0), "format {format}");
        assert!(!accepted(format, H, STRIDE - 1, 0));
        assert!(!accepted(format, H, STRIDE, 1));
        assert!(!accepted(format, H, u32::MAX, u32::MAX));
    }
}

/// Create HOST3D blob `id` of `size` bytes whose mapping holds `mapped`, then
/// try to scan out a whole `W`x`H` frame of it.
fn bind_blob_of(size: usize, mapped: usize) -> (Guest, u32) {
    let mut guest = guest_with_blobs(&[]);
    let mut pixels = vec![0x55u8; SIZE];
    guest.backend.lock().unwrap().mapped.insert(
        57,
        virtio_gpu_3d::MappedBlob {
            host_ptr: pixels.as_mut_ptr(),
            size: mapped,
            map_info: 0,
        },
    );
    guest.buffers.push(pixels);
    let create = create_blob_req(57, VIRTIO_GPU_BLOB_MEM_HOST3D, size as u64, &[]);
    command(&mut guest.dev, &mut guest.mem, &create);
    let set = set_scanout_blob_req(57, W, H, FORMAT_B8G8R8A8_UNORM, STRIDE, 0);
    let reply = submit_control(&mut guest.dev, &mut guest.mem, &set, 24);
    (guest, read_le_u32(&reply, 0).unwrap())
}

#[test]
fn a_blob_mapped_shorter_than_its_size_is_not_scanned_out() {
    assert_eq!(bind_blob_of(SIZE, SIZE).1, VIRTIO_GPU_RESP_OK_NODATA);
    let (guest, reply) = bind_blob_of(SIZE, SIZE - 1);
    assert_eq!(reply, VIRTIO_GPU_RESP_ERR_UNSPEC);
    assert!(!guest.dev.gpu.scanout_bound());
    let backend = guest.backend.lock().unwrap();
    assert_eq!(backend.scanout_maps, [57], "refused for its mapping");
    assert_eq!(backend.unmapped, [57], "and the mapping is released");
}

#[test]
fn a_frame_larger_than_its_blob_is_refused_before_mapping_it() {
    // The mapping alone would hold the frame.
    let (guest, reply) = bind_blob_of(SIZE - 1, SIZE);
    assert_eq!(reply, VIRTIO_GPU_RESP_ERR_UNSPEC);
    assert!(!guest.dev.gpu.scanout_bound());
    assert!(guest.backend.lock().unwrap().scanout_maps.is_empty());
}
