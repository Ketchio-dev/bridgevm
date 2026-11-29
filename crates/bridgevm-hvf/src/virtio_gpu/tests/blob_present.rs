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
