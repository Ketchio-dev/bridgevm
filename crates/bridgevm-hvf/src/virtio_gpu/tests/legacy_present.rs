//! Replays the commands traced from legacy.exe (gpu-virtio-gpu.jsonl seq 1335..1543).
use super::super::*;
use super::helpers::*;
use crate::virtio_gpu_3d::{
    BlobMemEntry, MappedBlob, VIRTIO_GPU_BLOB_MEM_HOST3D, VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE,
    VIRTIO_GPU_CMD_RESOURCE_CREATE_3D, VIRTIO_GPU_CMD_SUBMIT_3D,
    VIRTIO_GPU_CMD_TRANSFER_FROM_HOST_3D,
};

const W: u32 = 320;
const H: u32 = 240;
const LEN: usize = (W * H * 4) as usize;
const PAGES: u64 = 0x4001_0000;

fn submit(words: &[u32]) -> Vec<u8> {
    let mut r = ctrl_req_ctx(VIRTIO_GPU_CMD_SUBMIT_3D, 84);
    r.extend_from_slice(&((words.len() * 4) as u32).to_le_bytes());
    r.extend_from_slice(&0u32.to_le_bytes());
    for w in words {
        r.extend_from_slice(&w.to_le_bytes());
    }
    r
}
fn words(typ: u32, ctx: u32, body: &[u32]) -> Vec<u8> {
    let mut r = ctrl_req_ctx(typ, ctx);
    for w in body {
        r.extend_from_slice(&w.to_le_bytes());
    }
    r
}
fn pattern(seed: u8) -> Vec<u8> {
    (0..W * H)
        .flat_map(|i| [seed ^ i as u8, (i >> 8) as u8, seed, 0xff])
        .collect()
}

#[test]
fn legacy_present_reaches_the_guest_staging_pages() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x8_0000);
    let mut host = vec![0u8; LEN];
    // What the real host answered: ret=22 for every submit in this context,
    // reported to the guest as OK by the threaded backend.
    backend.lock().unwrap().mapped.insert(
        59,
        MappedBlob {
            host_ptr: host.as_mut_ptr(),
            size: LEN,
            map_info: 0,
        },
    );
    let ok = |dev: &mut VirtioPciGpu, mem: &mut TestMem, name: &str, r: &[u8]| {
        let resp = submit_control(dev, mem, r, 24);
        assert_eq!(
            read_le_u32(&resp, 0),
            Some(VIRTIO_GPU_RESP_OK_NODATA),
            "{name}"
        );
    };
    ok(
        &mut dev,
        &mut mem,
        "ctx",
        &ctx_create_req(84, 2, b"virgl-shadow-win32"),
    );
    ok(
        &mut dev,
        &mut mem,
        "blob",
        &create_blob_req(59, VIRTIO_GPU_BLOB_MEM_HOST3D, LEN as u64, &[]),
    );
    ok(
        &mut dev,
        &mut mem,
        "create",
        &words(
            VIRTIO_GPU_CMD_RESOURCE_CREATE_3D,
            0,
            &[62, 2, 2, 0x4008a, W, H, 1, 1, 0, 0, 0, 0],
        ),
    );
    // 75 pages, deliberately not contiguous: entry i is page (i * 37) % 75.
    let page = |i: u64| PAGES + (i * 37 % 75) * 4096;
    let entries: Vec<BlobMemEntry> = (0..75)
        .map(|i| BlobMemEntry {
            addr: page(i),
            len: 4096,
        })
        .collect();
    assert!(dev.gpu.three_d.attach_3d_backing(&mem, 62, &entries));
    for id in [59, 62] {
        ok(
            &mut dev,
            &mut mem,
            "attach",
            &words(VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE, 84, &[id, 0]),
        );
    }
    ok(
        &mut dev,
        &mut mem,
        "set type",
        &submit(&[0x000a_0031, 59, 67, 0x0010_0002, W, H, 0, 0, 0, W * 4, 0]),
    );
    let mut lost = 0;
    for seed in [0x11u8, 0x62, 0xb3] {
        host.copy_from_slice(&pattern(seed));
        ok(
            &mut dev,
            &mut mem,
            "copy",
            &submit(&[0x000d_0011, 62, 0, 0, 0, 0, 59, 0, 0, 0, 0, W, H, 1]),
        );
        ok(
            &mut dev,
            &mut mem,
            "transfer",
            &words(
                VIRTIO_GPU_CMD_TRANSFER_FROM_HOST_3D,
                84,
                &[0, 0, 0, W, H, 1, 0, 0, 62, 0, W * 4, 0],
            ),
        );
        let mut got = Vec::new();
        for i in 0..75 {
            got.extend_from_slice(&mem.read(page(i), 4096));
        }
        let want: Vec<u8> = pattern(seed)
            .chunks(4)
            .flat_map(|p| [p[2], p[1], p[0], 0])
            .collect();
        let exact = got
            .chunks(4)
            .take((W * H) as usize)
            .zip(want.chunks(4))
            .filter(|(g, w)| g[..3] == w[..3])
            .count();
        let zero = got[..LEN].iter().all(|b| *b == 0);
        let b = backend.lock().unwrap();
        eprintln!("seed={seed:#x} exact={exact}/76800 staging_all_zero={zero} renderer: submits={} transfers={} created_3d={}", b.submits.len(), b.transfers_3d.len(), b.created_3d.len());
        if exact != 76800 {
            lost += 1;
        }
    }
    assert_eq!(
        lost, 0,
        "every command answered OK but the staging surface lacks the pixels"
    );
}

#[test]
fn an_overflowing_blob_layout_is_left_to_the_renderer() {
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x8_0000);
    let max = u32::MAX;
    for request in [
        ctx_create_req(84, 2, b"virgl-shadow-win32"),
        create_blob_req(59, VIRTIO_GPU_BLOB_MEM_HOST3D, LEN as u64, &[]),
        words(VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE, 84, &[59, 0]),
        submit(&[
            0x000a_0031,
            59,
            67,
            0x0010_0002,
            max,
            max,
            0,
            0,
            0,
            max,
            max,
        ]),
    ] {
        submit_control(&mut dev, &mut mem, &request, 24);
    }
    assert!(dev.gpu.three_d.typed_blobs.is_empty());
    assert_eq!(backend.lock().unwrap().submits.len(), 1);
}
