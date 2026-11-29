//! HOST3D blob scanouts: flushes publish straight from the mapped blob, and
//! a blob stays mapped across flips until it goes away.

use super::super::fb_sink_header::{DAMAGE_RECT_OFFSET, DAMAGE_TAG_OFFSET};
use super::super::*;
use super::helpers::*;
use crate::virtio_gpu_3d;
use crate::virtio_gpu_3d::MockBackend;
use crate::virtio_gpu_3d::VIRTIO_GPU_BLOB_MEM_HOST3D;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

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
