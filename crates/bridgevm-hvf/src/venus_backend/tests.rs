use super::*;
use crate::virtio_gpu_3d::CapsetInfo;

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
fn venus_renderer_keeps_virgl_enabled_for_wddm_present() {
    let flags = VirtioGpuRendererProtocol::Venus.init_flags();
    assert_ne!(flags & VIRGL_RENDERER_VENUS, 0);
    assert_ne!(flags & VIRGL_RENDERER_RENDER_SERVER, 0);
    assert_eq!(flags & VIRGL_RENDERER_NO_VIRGL, 0);
}
