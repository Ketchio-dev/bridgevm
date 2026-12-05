//! 3D graphics that cannot start leave Windows on the standard 2D display, and
//! the PCIe layout follows the device that was actually built.

use super::super::*;
use crate::virtio_gpu::VirtioPciGpu;
use crate::virtio_gpu_3d::MockBackend;
use std::sync::{Arc, Mutex};

fn gpu_3d() -> VirtioPciGpu {
    let backend = Arc::new(Mutex::new(MockBackend::new_venus()));
    VirtioPciGpu::with_3d_backend(64, 48, Box::new(backend))
}

#[test]
fn a_3d_renderer_that_cannot_start_falls_back_to_the_standard_display() {
    let gpu = virtio_gpu_3d_or_standard(64, 48, Err("virgl_renderer_init failed".into()));
    assert!(!gpu.has_3d_backend());
    assert_eq!(gpu.display_resolution(), (64, 48));

    assert!(virtio_gpu_3d_or_standard(64, 48, Ok(gpu_3d())).has_3d_backend());
}

#[test]
fn the_pcie_layout_follows_the_gpu_that_was_built() {
    let devices = VirtPlatformDeviceConfig {
        virtio_gpu_present: true,
        ..VirtPlatformDeviceConfig::default()
    };
    assert!(
        pcie_config(&devices, Some(&gpu_3d())).virtio_gpu_3d_enabled,
        "a 3D device needs the 3D layout"
    );
    let standard = VirtioPciGpu::new(64, 48);
    assert!(
        !pcie_config(&devices, Some(&standard)).virtio_gpu_3d_enabled,
        "a 2D device must not sit behind the 3D layout"
    );
}
