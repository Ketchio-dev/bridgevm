//! Replays the commands traced from legacy.exe (gpu-virtio-gpu.jsonl seq 1335..1543).
use super::super::*;
use super::helpers::*;
use crate::virtio_gpu_3d::{
    BlobMemEntry, MappedBlob, MockBackend, VIRTIO_GPU_BLOB_MEM_HOST3D,
    VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE, VIRTIO_GPU_CMD_RESOURCE_CREATE_3D,
    VIRTIO_GPU_CMD_SUBMIT_3D, VIRTIO_GPU_CMD_TRANSFER_FROM_HOST_3D,
};
use std::sync::{Arc, Mutex};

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
    replay(67, pattern, |p| [p[2], p[1], p[0]]);
}

/// Red in the low ten bits: the staging surface takes eight per channel, blue first.
#[test]
fn a_ten_bit_legacy_present_is_converted_for_the_staging_surface() {
    const LEVELS: [(u32, u8); 7] = [
        (0, 0),
        (1, 0),
        (3, 1),
        (256, 64),
        (341, 85),
        (512, 128),
        (1023, 255),
    ];
    let level =
        |seed: u8, i: u32, c: u32| LEVELS[((i >> c) + i / W + c + u32::from(seed)) as usize % 7];
    replay(
        8,
        |seed| {
            (0..W * H)
                .flat_map(|i| {
                    let [r, g, b] = [0, 1, 2].map(|c| level(seed, i, c).0);
                    (r | g << 10 | b << 20 | 3 << 30).to_le_bytes()
                })
                .collect()
        },
        |p| {
            let v = u32::from_le_bytes(p.try_into().unwrap());
            [20, 10, 0].map(|s| LEVELS.iter().find(|l| l.0 == v >> s & 1023).unwrap().1)
        },
    );
}

/// Eight bytes per pixel of linear light: the staging surface takes four, sRGB-encoded.
#[test]
fn a_half_float_legacy_present_is_converted_for_the_staging_surface() {
    // 0, 2^-10, 0.25, 0.5, 1, 2, -1, infinity, NaN.
    const LEVELS: [(u16, u8); 9] = [
        (0x0000, 0),
        (0x1400, 3),
        (0x3400, 137),
        (0x3800, 188),
        (0x3c00, 255),
        (0x4000, 255),
        (0xbc00, 0),
        (0x7c00, 255),
        (0x7e00, 0),
    ];
    let level =
        |seed: u8, i: u32, c: u32| LEVELS[((i >> c) + i / W + c + u32::from(seed)) as usize % 9];
    replay(
        94,
        |seed| {
            (0..W * H)
                .flat_map(|i| {
                    let [r, g, b] = [0, 1, 2].map(|c| level(seed, i, c).0);
                    [r, g, b, 0x3c00].into_iter().flat_map(u16::to_le_bytes)
                })
                .collect()
        },
        |p| {
            [4, 2, 0].map(|at| {
                let v = u16::from_le_bytes([p[at], p[at + 1]]);
                LEVELS.iter().find(|l| l.0 == v).unwrap().1
            })
        },
    );
}

/// The bytes of an sRGB buffer are already what the staging surface shows.
#[test]
fn an_srgb_legacy_present_copies_the_bytes() {
    replay(100, pattern, |p| [p[0], p[1], p[2]]);
    replay(104, pattern, |p| [p[2], p[1], p[0]]);
}

#[test]
fn a_present_in_a_format_without_a_conversion_goes_to_the_renderer() {
    let mut host = vec![0; LEN * 2];
    let (mut dev, backend, mut mem) = guest(236, &mut host);
    ok(&mut dev, &mut mem, "copy", &submit(&COPY));
    assert_eq!(backend.lock().unwrap().submits.len(), 1);
}

/// The staging surface's 75 pages, deliberately not contiguous.
fn page(i: u64) -> u64 {
    PAGES + (i * 37 % 75) * 4096
}

fn ok(dev: &mut VirtioPciGpu, mem: &mut TestMem, name: &str, request: &[u8]) {
    let resp = submit_control(dev, mem, request, 24);
    assert_eq!(
        read_le_u32(&resp, 0),
        Some(VIRTIO_GPU_RESP_OK_NODATA),
        "{name}"
    );
}

/// Context 84 with blob 59 over `host`, in `format`, and staging surface 62.
fn guest(format: u32, host: &mut [u8]) -> (VirtioPciGpu, Arc<Mutex<MockBackend>>, TestMem) {
    let source_len = host.len();
    let bytes = source_len as u32 / (W * H);
    let (mut dev, backend) = dev_with_mock();
    let mut mem = TestMem::new(0x4000_0000, 0x8_0000);
    // What the real host answered: ret=22 for every submit in this context,
    // reported to the guest as OK by the threaded backend.
    backend.lock().unwrap().mapped.insert(
        59,
        MappedBlob {
            host_ptr: host.as_mut_ptr(),
            size: source_len,
            map_info: 0,
        },
    );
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
        &create_blob_req(59, VIRTIO_GPU_BLOB_MEM_HOST3D, source_len as u64, &[]),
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
        &submit(&[
            0x000a_0031,
            59,
            format,
            0x0010_0002,
            W,
            H,
            0,
            0,
            0,
            W * bytes,
            0,
        ]),
    );
    (dev, backend, mem)
}

/// The whole blob into the staging surface.
const COPY: [u32; 14] = [0x000d_0011, 62, 0, 0, 0, 0, 59, 0, 0, 0, 0, W, H, 1];

/// `pixels` is one source frame; `bgr` is what one of its pixels must become.
fn replay(format: u32, pixels: impl Fn(u8) -> Vec<u8>, bgr: impl Fn(&[u8]) -> [u8; 3]) {
    let mut host = pixels(0);
    let bytes = host.len() as u32 / (W * H);
    let (mut dev, backend, mut mem) = guest(format, &mut host);
    let mut lost = 0;
    for seed in [0x11u8, 0x62, 0xb3] {
        host.copy_from_slice(&pixels(seed));
        ok(&mut dev, &mut mem, "copy", &submit(&COPY));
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
        let want: Vec<u8> = pixels(seed)
            .chunks(bytes as usize)
            .flat_map(|p| {
                let [b, g, r] = bgr(p);
                [b, g, r, 0]
            })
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
    // One damaged rectangle, at a different place in each surface.
    host.copy_from_slice(&pixels(0x2d));
    ok(
        &mut dev,
        &mut mem,
        "part",
        &submit(&[0x000d_0011, 62, 0, W - 7, H - 5, 0, 59, 0, 3, 2, 0, 7, 5, 1]),
    );
    for (x, y) in [(0, 0), (6, 4), (3, 2)] {
        let from = (((2 + y) * W + 3 + x) * bytes) as usize;
        let to = u64::from(((H - 5 + y) * W + W - 7 + x) * 4);
        assert_eq!(
            mem.read(page(to / 4096) + to % 4096, 3),
            bgr(&host[from..from + bytes as usize]),
            "({x}, {y})"
        );
    }
}

#[test]
fn a_legacy_present_copies_on_the_queue_thread_and_fences_after_it() {
    let mut host = pattern(0x11);
    let (mut dev, backend, mut mem) = guest(1, &mut host);
    assert!(dev.set_queue_wake(Arc::default()));
    dev.set_unlocked_copy(true);
    let used_idx = |mem: &TestMem| u16::from_le_bytes(mem.read(0x4000_3002, 2).try_into().unwrap());
    let used = used_idx(&mem);
    let mut present = submit(&COPY);
    let fenced = ctrl_req_fenced(VIRTIO_GPU_CMD_SUBMIT_3D, 84, 0, 7);
    present[..fenced.len()].copy_from_slice(&fenced);

    submit_control_readable_descs(&mut dev, &mut mem, &[&present], 24);
    dev.service_queue(&mut mem);
    let mut copy = dev.take_copy().expect("a copy for the queue thread");
    assert_eq!(mem.read(page(0), 4), [0; 4], "copied under the lock");
    copy.run(&mem);
    assert_eq!(mem.read(page(0), 4096), host[..4096]);
    assert_eq!(mem.read(page(74), 4096), host[LEN - 4096..]);
    assert!(backend.lock().unwrap().fences.is_empty());
    assert!(backend.lock().unwrap().unmapped.is_empty());
    dev.finish_copy(copy, &mut mem);
    assert_eq!(backend.lock().unwrap().unmapped, [59]);
    let fence = backend.lock().unwrap().fences[0];
    assert_eq!((fence.ctx_id, fence.fence_id), (84, 7));
    assert_eq!(used_idx(&mem), used, "the renderer's fence is still out");
    backend.lock().unwrap().completed.push(fence);
    dev.service_queue(&mut mem);
    assert_eq!(used_idx(&mem), used + 1);

    // A device reset between the take and the run frees the mapping.
    submit_control_readable_descs(&mut dev, &mut mem, &[&present], 24);
    dev.service_queue(&mut mem);
    let mut copy = dev.take_copy().expect("the second copy");
    pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
    host.fill(0xee);
    copy.run(&mem);
    dev.finish_copy(copy, &mut mem);
    assert_eq!(mem.read(page(0), 4), pattern(0x11)[..4], "nothing copied");
    assert_eq!(used_idx(&mem), used + 1, "the old chain is not posted");
    assert_eq!(backend.lock().unwrap().unmapped, [59]);
    assert_eq!(backend.lock().unwrap().fences.len(), 1);
}

#[test]
fn a_guest_memory_primary_is_flushed_on_the_queue_thread() {
    let mut host = pattern(0x11);
    let (mut dev, _backend, mut mem) = guest(1, &mut host);
    let path = trace_test_path("primary-flush").with_extension("fb");
    dev.gpu.fb_sink = Some(FbSink::at_path(path.clone()));
    ok(&mut dev, &mut mem, "set", &set_scanout_req(62, W, H));
    assert!(dev.set_queue_wake(Arc::default()));
    dev.set_unlocked_copy(true);
    let used_idx = |mem: &TestMem| u16::from_le_bytes(mem.read(0x4000_3002, 2).try_into().unwrap());
    let used = used_idx(&mem);
    let whole = Rect {
        x: 0,
        y: 0,
        width: W,
        height: H,
    };
    let flush = flush_req(62, whole);
    mem.write(page(0), &[1, 2, 3, 0xff]);

    submit_control_readable_descs(&mut dev, &mut mem, &[&flush], 24);
    dev.service_queue(&mut mem);
    let mut copy = dev.take_copy().expect("a copy for the queue thread");
    assert!(!path.exists(), "published under the lock");
    backing_copy_cursor::take_entry_visits();
    copy.run(&mem);
    // Not a search from the first of 75 pages for each of 240 rows.
    let visits = backing_copy_cursor::take_entry_visits();
    assert!((1..1000).contains(&visits), "{visits} page visits");
    assert_eq!(std::fs::read(&path).unwrap()[64..68], [1, 2, 3, 0]);
    assert_eq!(used_idx(&mem), used, "the flush completes at the finish");
    dev.finish_copy(copy, &mut mem);
    assert_eq!(used_idx(&mem), used + 1);
    assert_eq!(dev.scanout().unwrap().bytes[..4], [1, 2, 3, 0]);

    // A tiny blt and its flush stay in the pass.
    mem.write(page(0), &[4, 5, 6, 0xff]);
    let corner = Rect {
        width: 7,
        height: 5,
        ..whole
    };
    submit_control_readable_descs(&mut dev, &mut mem, &[&flush_req(62, corner)], 24);
    dev.service_queue(&mut mem);
    assert!(dev.take_copy().is_none(), "an unlock for 140 bytes");
    assert_eq!(used_idx(&mem), used + 2);
    assert_eq!(std::fs::read(&path).unwrap()[64..68], [4, 5, 6, 0]);
    let mut blt = COPY;
    (blt[11], blt[12]) = (7, 5);
    submit_control_readable_descs(&mut dev, &mut mem, &[&submit(&blt)], 24);
    dev.service_queue(&mut mem);
    assert!(dev.take_copy().is_none(), "an unlock for 140 bytes");
    assert_eq!(used_idx(&mem), used + 3);
    assert_eq!(mem.read(page(0), 4), host[..4]);

    // A device reset before the run: the pages are the guest's again.
    submit_control_readable_descs(&mut dev, &mut mem, &[&flush], 24);
    dev.service_queue(&mut mem);
    let mut copy = dev.take_copy().expect("the second flush's copy");
    pci_write(&mut dev, COMMON_DEVICE_STATUS, 1, 0, &mut mem);
    mem.write(page(0), &[9; 4]);
    copy.run(&mem);
    dev.finish_copy(copy, &mut mem);
    assert_eq!(std::fs::read(&path).unwrap()[64..68], [4, 5, 6, 0]);
    assert_eq!(used_idx(&mem), used + 3, "the old chain is not posted");
    assert!(dev.gpu.fb_sink.is_some());
    assert_eq!(dev.gpu.scanout, vec![0; 1280 * 800 * 4]);
    std::fs::remove_file(path).unwrap();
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
    ] {
        submit_control(&mut dev, &mut mem, &request, 24);
    }
    let mut refused = 0;
    let mut set_type = |format, width, height, stride, offset| {
        let request = submit(&[
            0x000a_0031,
            59,
            format,
            0x0010_0002,
            width,
            height,
            0,
            0,
            0,
            stride,
            offset,
        ]);
        submit_control(&mut dev, &mut mem, &request, 24);
        let kept = dev.gpu.three_d.typed_blobs.remove(&59).is_some();
        refused += usize::from(!kept);
        assert_eq!(backend.lock().unwrap().submits.len(), refused);
        kept
    };
    for format in [67, 8, 94] {
        assert!(!set_type(format, max, max, max, max));
    }
    // Four bytes per pixel would not overflow here; eight do.
    assert!(!set_type(94, max >> 1, max, max, max));
    // The blob holds the frame at four bytes per pixel, half of it at eight.
    // 236 is the buffer of a Vulkan window in GNOME.
    for (format, bytes, rows) in [(8, 4, H), (94, 8, H / 2), (236, 8, H / 2)] {
        assert!(set_type(format, W, rows, W * bytes, 0));
        assert!(!set_type(format, W, rows, W * bytes, 1));
        assert!(!set_type(format, W, rows + 1, W * bytes, 0));
        assert!(!set_type(format, W, rows, W * bytes - 1, 0));
    }
    // Only the last row's length tells four bytes per pixel from eight.
    assert!(!set_type(94, W, 1, W * 8, LEN as u32 - W * 4));
    assert!(set_type(94, W, 1, W * 8, LEN as u32 - W * 8));
}
