//! virtio-gpu construction: 2D vs venus 3D backend, scanout readback and vblank pacing.

use super::*;
use crate::virtio_gpu::VblankWakeState;
use crate::virtio_gpu::VirtioPciGpu;
use std::sync::Arc;

pub(crate) fn make_virtio_gpu() -> VirtioPciGpu {
    let (width, height) = virtio_gpu_resolution_from_env();
    if env_flag("BRIDGEVM_VIRTIO_GPU_3D") {
        #[cfg(feature = "venus")]
        let gpu_3d = make_virtio_gpu_3d(width, height);
        #[cfg(not(feature = "venus"))]
        let gpu_3d = Err("this probe was built without the venus feature".to_string());
        return virtio_gpu_3d_or_standard(width, height, gpu_3d);
    }
    standard_virtio_gpu(width, height)
}

/// The 3D device when its renderer started. Otherwise Windows keeps running on
/// the standard display, and run.log carries one stable line the app turns into
/// a notice (`HvfGraphics3DStack.fallbackPrefix` in the macOS app).
pub(crate) fn virtio_gpu_3d_or_standard(
    width: u32,
    height: u32,
    gpu_3d: Result<VirtioPciGpu, String>,
) -> VirtioPciGpu {
    gpu_3d.unwrap_or_else(|error| {
        eprintln!("virtio-gpu: 3D graphics could not start ({error}); using the standard display");
        standard_virtio_gpu(width, height)
    })
}

fn standard_virtio_gpu(width: u32, height: u32) -> VirtioPciGpu {
    let mut gpu = VirtioPciGpu::new(width, height);
    configure_virtio_gpu_vblank(&mut gpu);
    gpu
}

/// The second display's own 2D device; its files are `display2.*` beside the first one's.
pub(crate) fn make_second_display() -> VirtioPciGpu {
    let (width, height) = virtio_gpu_resolution_from_env();
    let mut gpu = standard_virtio_gpu(width, height);
    gpu.gpu.become_second_display(
        std::env::var_os("BRIDGEVM_DISPLAY_EXPORT_FB")
            .filter(|path| !path.is_empty())
            .map(|path| std::path::PathBuf::from(path).with_file_name("display2.fb")),
    );
    gpu
}

#[cfg(feature = "venus")]
fn make_virtio_gpu_3d(width: u32, height: u32) -> Result<VirtioPciGpu, String> {
    let direct = env_flag("BRIDGEVM_VIRTIO_GPU_DIRECT_RENDERER");
    let (protocol, backend) = if direct {
        crate::venus_backend::VenusBackend::new().map(|backend| {
            let protocol = backend.protocol();
            (
                protocol,
                Box::new(backend) as Box<dyn crate::virtio_gpu_3d::VirtioGpu3dBackend>,
            )
        })
    } else {
        crate::venus_backend::ThreadedVenusBackend::new().map(|backend| {
            let protocol = backend.protocol();
            (
                protocol,
                Box::new(backend) as Box<dyn crate::virtio_gpu_3d::VirtioGpu3dBackend>,
            )
        })
    }?;
    eprintln!(
        "virtio-gpu: {} 3D backend enabled mode={}",
        protocol.label(),
        if direct { "direct-rebind" } else { "threaded" }
    );
    let mut gpu = VirtioPciGpu::with_3d_backend(width, height, backend);
    let interval = virtio_gpu_3d_scanout_readback_interval_from_value(
        std::env::var("BRIDGEVM_VIRTIO_GPU_SCANOUT_READBACK_MS")
            .ok()
            .as_deref(),
    );
    gpu.set_3d_scanout_readback_interval(interval);
    // Default ON: the async lane is the shipping display path.
    // Set the var to 0 to fall back to the synchronous lane.
    let async_scanout = env_flag_default_on("BRIDGEVM_VIRTIO_GPU_ASYNC_SCANOUT");
    if async_scanout {
        gpu.set_3d_scanout_deferred(true);
        eprintln!("virtio-gpu: 3D scanout readback deferred off the flush path");
    }
    // Requires the deferred path: the mailbox is serviced from
    // the per-exit drain, not from the flush itself.
    if env_flag_default_on("BRIDGEVM_VIRTIO_GPU_ASYNC_PRESENT") && async_scanout {
        gpu.set_3d_scanout_async_present(true);
        eprintln!(
            "virtio-gpu: 3D scanout present dispatched asynchronously (depth-1, latest-wins)"
        );
    }
    if env_flag("BRIDGEVM_VIRTIO_GPU_IOSURFACE_SCANOUT") {
        if crate::venus_backend::renderer_has_iosurface_scanout() {
            gpu.set_3d_scanout_iosurface(true, env_flag("BRIDGEVM_VIRTIO_GPU_IOSURFACE_VERIFY"));
            eprintln!("virtio-gpu: 3D scanout IOSurface GPU blit enabled");
        } else {
            eprintln!(
                "virtio-gpu: renderer lacks IOSurface scanout; using CPU readback for display"
            );
        }
    }
    configure_virtio_gpu_vblank(&mut gpu);
    eprintln!(
        "virtio-gpu: 3D scanout readback pacing={}ms",
        interval.as_millis()
    );
    Ok(gpu)
}

pub(crate) fn configure_virtio_gpu_vblank(gpu: &mut VirtioPciGpu) {
    let value = std::env::var("BRIDGEVM_VBLANK_HZ").ok();
    let interval = virtio_gpu_vblank_interval_from_value(value.as_deref());
    gpu.set_vblank_interval(interval);
    if !interval.is_zero() {
        gpu.set_vblank_wake(Arc::new(VblankWakeState::new()));
        eprintln!(
            "virtio-gpu: host vblank pacing interval={}ns",
            interval.as_nanos()
        );
    }
}
