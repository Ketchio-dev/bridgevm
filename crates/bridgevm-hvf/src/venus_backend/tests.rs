use super::*;
use crate::virtio_gpu_3d::{CapsetInfo, Create3dArgs, VirtioGpu3dBackend};
use std::time::{Duration, Instant};

/// Capset (max_version, max_size) as a renderer reports it.
fn renderer(table: &[(u32, u32, u32)]) -> impl FnMut(u32) -> (u32, u32) + '_ {
    move |capset_id| {
        table
            .iter()
            .find(|(id, ..)| *id == capset_id)
            .map_or((0, 0), |&(_, version, size)| (version, size))
    }
}

fn ids(capsets: &[CapsetInfo]) -> Vec<u32> {
    capsets.iter().map(|info| info.capset_id).collect()
}

/// The fork renderer: all four capsets have a size.
const NEPTUNE_RENDERER: &[(u32, u32, u32)] = &[
    (VIRTIO_GPU_CAPSET_VENUS, 0, 160),
    (VIRTIO_GPU_CAPSET_VIRGL, 1, 308),
    (VIRTIO_GPU_CAPSET_VIRGL2, 2, 1136),
    (VIRTIO_GPU_CAPSET_NEPTUNE, 0, 8),
];

/// Upstream virglrenderer: capset 7 reports size 0.
const OLD_RENDERER: &[(u32, u32, u32)] = &[
    (VIRTIO_GPU_CAPSET_VENUS, 0, 160),
    (VIRTIO_GPU_CAPSET_VIRGL, 1, 308),
    (VIRTIO_GPU_CAPSET_VIRGL2, 2, 1136),
];

#[test]
fn capset_index_skips_a_size_zero_middle_capset() {
    let table = [
        (VIRTIO_GPU_CAPSET_VENUS, 0, 160),
        (VIRTIO_GPU_CAPSET_VIRGL, 1, 0),
        (VIRTIO_GPU_CAPSET_VIRGL2, 2, 1136),
    ];
    let capsets = advertised_capsets(false, renderer(&table));
    // Index 1 must name VIRGL2: the guest reads count=2 and asks for 0 and 1.
    assert_eq!(
        ids(&capsets),
        [VIRTIO_GPU_CAPSET_VENUS, VIRTIO_GPU_CAPSET_VIRGL2]
    );
    assert_eq!(capsets[1].max_version, 2);
    assert_eq!(capsets[1].max_size, 1136);
}

#[test]
fn neptune_capset_is_last_and_only_when_initialized_with_it() {
    assert_eq!(
        ids(&advertised_capsets(true, renderer(NEPTUNE_RENDERER))),
        [
            VIRTIO_GPU_CAPSET_VENUS,
            VIRTIO_GPU_CAPSET_VIRGL,
            VIRTIO_GPU_CAPSET_VIRGL2,
            VIRTIO_GPU_CAPSET_NEPTUNE,
        ]
    );
    // The fork still reports capset 7 after an init without Neptune.
    assert_eq!(
        ids(&advertised_capsets(false, renderer(NEPTUNE_RENDERER))),
        [
            VIRTIO_GPU_CAPSET_VENUS,
            VIRTIO_GPU_CAPSET_VIRGL,
            VIRTIO_GPU_CAPSET_VIRGL2,
        ]
    );
}

#[test]
fn windows_status_follows_the_final_capsets_not_the_initial_neptune_probe() {
    let venus = VirtioGpuRendererProtocol::Venus;
    let flags = venus.init_flags_for(8);
    let status = |neptune| {
        windows_renderer_status(
            false,
            true,
            &advertised_capsets(neptune, renderer(NEPTUNE_RENDERER)),
        )
    };
    let started = init_with_retry(venus, flags, |_| 0).unwrap();
    assert_eq!(
        status(started).unwrap(),
        Some("virtio-gpu: D3D11 forwarding advertised")
    );

    let mut attempts = Vec::new();
    let retried = init_with_retry(venus, flags, |attempt| {
        attempts.push(attempt);
        if attempt == flags {
            -1
        } else {
            0
        }
    })
    .unwrap();
    assert_eq!(attempts, [flags, venus.init_flags()]);
    let vulkan_only = Some("virtio-gpu: D3D11 forwarding not advertised; Vulkan only");
    assert_eq!(status(retried).unwrap(), vulkan_only);
    assert!(init_with_retry(venus, flags, |_| -1).is_err());

    let plain = advertised_capsets(false, renderer(OLD_RENDERER));
    assert_eq!(
        windows_renderer_status(false, true, &plain).unwrap(),
        vulkan_only
    );
    assert_eq!(windows_renderer_status(false, false, &plain).unwrap(), None);
    assert_eq!(windows_renderer_status(true, true, &plain).unwrap(), None);
    assert!(windows_renderer_status(false, true, &[]).is_err());
}

#[test]
fn old_renderer_keeps_todays_flags_and_capsets() {
    let venus = VirtioGpuRendererProtocol::Venus;
    // THREAD_SYNC | ASYNC_FENCE_CB: proxy fences retire on the renderer's
    // per-context sync threads, not in a poll.
    let todays_flags = VIRGL_RENDERER_USE_EXTERNAL_BLOB
        | VIRGL_RENDERER_VENUS
        | VIRGL_RENDERER_RENDER_SERVER
        | VIRGL_RENDERER_USE_GUEST_VRAM
        | VIRGL_RENDERER_THREAD_SYNC
        | VIRGL_RENDERER_ASYNC_FENCE_CB;
    assert_eq!(venus.init_flags_for(0), todays_flags);
    assert_eq!(
        ids(&advertised_capsets(false, renderer(OLD_RENDERER))),
        [
            VIRTIO_GPU_CAPSET_VENUS,
            VIRTIO_GPU_CAPSET_VIRGL,
            VIRTIO_GPU_CAPSET_VIRGL2,
        ]
    );
    // A renderer with capset 7 adds exactly the Neptune flag.
    assert_eq!(
        venus.init_flags_for(8),
        todays_flags | VIRGL_RENDERER_NEPTUNE
    );
}

#[test]
fn only_neptune_contexts_fence_on_event_rings() {
    assert!(fence_ring_allowed(0, 0));
    assert!(fence_ring_allowed(0, VIRTIO_GPU_CAPSET_NEPTUNE));
    assert!(!fence_ring_allowed(1, 0));
    assert!(fence_ring_allowed(1, VIRTIO_GPU_CAPSET_VENUS));
    assert!(!fence_ring_allowed(2, VIRTIO_GPU_CAPSET_VENUS));
    assert!(!fence_ring_allowed(32, VIRTIO_GPU_CAPSET_VENUS));
    for ring in [32, 47, 63] {
        assert!(
            fence_ring_allowed(ring, VIRTIO_GPU_CAPSET_NEPTUNE),
            "ring {ring}"
        );
        assert!(!fence_ring_allowed(ring, 0), "ring {ring}");
    }
    for ring in [1, 31, 64, 255] {
        assert!(
            !fence_ring_allowed(ring, VIRTIO_GPU_CAPSET_NEPTUNE),
            "ring {ring}"
        );
    }
}

#[test]
fn only_virgl_contexts_are_made_current_for_their_fence() {
    for capset in [VIRTIO_GPU_CAPSET_VIRGL, VIRTIO_GPU_CAPSET_VIRGL2] {
        assert!(is_virgl_capset(capset));
        // Recording the capset leaves the ring policy as it was without one.
        for ring in 0..=u8::MAX {
            assert_eq!(
                fence_ring_allowed(ring, capset),
                fence_ring_allowed(ring, 0),
                "capset {capset} ring {ring}"
            );
        }
    }
    for capset in [0, VIRTIO_GPU_CAPSET_VENUS, VIRTIO_GPU_CAPSET_NEPTUNE, 3, 5] {
        assert!(!is_virgl_capset(capset), "capset {capset}");
    }
}

/// Draws in a real VirGL context and reads it back the way scanout does. A
/// renderer poll between the submit and its fence used to leave the drawing
/// unflushed, so the read returned the old pixels.
#[test]
#[ignore = "needs a Mac GPU and the pinned 3D host stack; run with --ignored"]
fn a_virgl_fence_after_a_poll_covers_the_submitted_drawing() {
    const SIZE: u32 = 64;
    const SURFACE: u32 = 100;
    // virgl_protocol.h: command | object << 8 | dwords << 16.
    let create_surface = |resource| [1 | 8 << 8 | 5 << 16, SURFACE, resource, 2, 0, 0];
    let set_framebuffer = [5 | 3 << 16, 1, 0, SURFACE];
    let clear = |green: bool| {
        let (r, g) = if green { (0.0, 1.0) } else { (1.0, 0.0) };
        let [r, g, a] = [r, g, 1.0f32].map(f32::to_bits);
        [7 | 8 << 16, 1 << 2, r, g, 0, a, 0, 0, 0]
    };
    let bytes = |words: &[u32]| -> Vec<u8> { words.iter().flat_map(|w| w.to_le_bytes()).collect() };

    let mut backend = VenusBackend::new().unwrap();
    for (ctx, capset) in [(2, VIRTIO_GPU_CAPSET_VIRGL), (3, VIRTIO_GPU_CAPSET_VIRGL2)] {
        let resource = 10 + ctx;
        assert!(backend.ctx_create(ctx, capset, b"test"));
        // A 2D B8G8R8X8 render target that can be a scanout, as Mesa makes it.
        assert!(backend.create_3d(Create3dArgs {
            resource_id: resource,
            target: 2,
            format: 2,
            bind: 0x14000a,
            width: SIZE,
            height: SIZE,
            depth: 1,
            array_size: 1,
            last_level: 0,
            nr_samples: 0,
            flags: 1,
        }));
        backend.ctx_attach_resource(ctx, resource);
        let setup = [&create_surface(resource)[..], &set_framebuffer].concat();
        assert!(backend.submit_3d(ctx, &bytes(&setup)).accepted);

        let mut frame = vec![0; (SIZE * SIZE * 4) as usize];
        for fence in 1..=20 {
            let green = fence % 2 == 0;
            assert!(backend.submit_3d(ctx, &bytes(&clear(green))).accepted);
            backend.poll_fences();
            assert!(backend.create_fence(ctx, 0, fence));
            assert!(backend.scanout_read(resource, SIZE, SIZE, &mut frame));
            let want: [u8; 3] = if green { [0, 255, 0] } else { [0, 0, 255] };
            assert!(
                frame.chunks_exact(4).all(|bgrx| bgrx[..3] == want),
                "capset {capset} frame {fence}: {:?}, not {want:?}",
                &frame[..3]
            );
        }
        // The fences still retire.
        let deadline = Instant::now() + Duration::from_secs(5);
        while backend.outstanding_fences[&ctx] != 0 {
            assert!(Instant::now() < deadline, "a VirGL fence never retired");
            backend.poll_fences();
            backend.drain_completed_fences();
        }
        backend.destroy_resource(resource);
        backend.ctx_destroy(ctx);
        assert!(!backend.fence_capsets.contains_key(&ctx));
    }
}

/// A packed VirGL transfer must begin at SET_SCANOUT's source origin, not
/// at the texture origin. Check each row against both the upload and a full read.
#[test]
#[ignore = "needs a Mac GPU and the pinned 3D host stack; run with --ignored"]
fn virgl_reads_the_selected_scanout_box() {
    use crate::virtio_gpu_3d::ScanoutSource;
    let mut backend = VenusBackend::new().unwrap();
    for flags in [0, 1] {
        // Without and with VIRGL_RESOURCE_Y_0_TOP.
        let resource = 42 + flags;
        assert!(backend.create_3d(Create3dArgs {
            resource_id: resource,
            target: 2,
            format: 2,
            bind: 0x14000a,
            width: 20,
            height: 19,
            depth: 1,
            array_size: 1,
            last_level: 0,
            nr_samples: 0,
            flags,
        }));
        let mut input: Vec<u8> = (0..19u8)
            .flat_map(|y| (0..20u8).flat_map(move |x| [x, y, (x * 7) ^ y, 255]))
            .collect();
        let mut area = virgl_box {
            x: 0,
            y: 0,
            z: 0,
            width: 20,
            height: 19,
            depth: 1,
        };
        let mut src = iovec {
            iov_base: input.as_mut_ptr().cast(),
            iov_len: input.len(),
        };
        // The iovec borrows the complete texture for this synchronous upload.
        unsafe {
            virgl_renderer_force_ctx_0();
            assert_eq!(
                virgl_renderer_transfer_write_iov(
                    resource,
                    0,
                    0,
                    80,
                    80 * 19,
                    &mut area,
                    0,
                    &mut src,
                    1
                ),
                0
            );
        }
        let mut full = vec![0; input.len()];
        assert!(backend.scanout_read(resource, 20, 19, &mut full));
        for (x, y, width, height) in [
            (2, 1, 16, 16),
            (3, 4, 9, 12),
            (19, 18, 1, 1),
            (0, 0, 16, 16),
        ] {
            let source = ScanoutSource {
                x,
                y,
                width,
                height,
            };
            let len = (width * height * 4) as usize;
            let mut packed = vec![0xdd; len + 64];
            assert!(backend.scanout_read_box(resource, source, &mut packed[..len]));
            assert_eq!(&packed[len..], &[0xdd; 64]);
            for row in 0..height {
                for col in 0..width {
                    let dst = ((row * width + col) * 4) as usize;
                    let at = (((row + y) * 20 + col + x) * 4) as usize;
                    // X in B8G8R8X8 is not part of the visible color.
                    let pixel = &packed[dst..dst + 3];
                    assert_eq!(
                        pixel,
                        &input[at..at + 3],
                        "flags={flags}, {source:?}, ({col},{row})"
                    );
                    assert_eq!(pixel, &full[at..at + 3]);
                }
            }
        }
        backend.destroy_resource(resource);
    }
}

#[test]
fn venus_renderer_keeps_virgl_enabled_for_wddm_present() {
    let flags = VirtioGpuRendererProtocol::Venus.init_flags();
    assert_ne!(flags & VIRGL_RENDERER_VENUS, 0);
    assert_ne!(flags & VIRGL_RENDERER_RENDER_SERVER, 0);
    assert_eq!(flags & VIRGL_RENDERER_NO_VIRGL, 0);
}
