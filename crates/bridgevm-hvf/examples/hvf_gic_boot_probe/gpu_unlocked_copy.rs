//! virtio-gpu 2D frame copies off the platform lock (the library's
//! virtio_gpu/unlocked_copy.rs): the setting, and the kicking vCPU's run of
//! each copy between two holds. The 3D device's blob flush copies take the
//! same setting once its queue thread starts (gpu_queue_thread.rs).

use crate::platform_lock_holds::HeldPlatform;
use crate::*;
use bridgevm_hvf::virtio_gpu::GpuCopy;

/// On for the 2D device unless `BRIDGEVM_VIRTIO_GPU_UNLOCKED_COPY=0`.
pub(crate) fn configure_gpu_unlocked_copy(platform: &mut VirtPlatform) {
    if platform.virtio_gpu_stats().is_none() {
        return;
    }
    let wanted = unlocked_copy_setting();
    let on = platform.set_virtio_gpu_unlocked_copy(wanted);
    println!(
        "virtio-gpu 2D copies: {}",
        if on {
            "unlocked (the kicking vCPU copies without the platform lock; BRIDGEVM_VIRTIO_GPU_UNLOCKED_COPY=0 opts out)"
        } else if wanted {
            "under the platform lock (3D device)"
        } else {
            "under the platform lock (BRIDGEVM_VIRTIO_GPU_UNLOCKED_COPY=0)"
        }
    );
}

fn unlocked_copy_setting() -> bool {
    std::env::var("BRIDGEVM_VIRTIO_GPU_UNLOCKED_COPY").as_deref() != Ok("0")
}

/// The 3D device's blob flush copies, on its queue thread: whether they run
/// without the platform lock.
pub(crate) fn configure_gpu_blob_copy(platform: &mut VirtPlatform) -> bool {
    platform.set_virtio_gpu_unlocked_copy(unlocked_copy_setting())
}

impl RunLoopDrainStats {
    /// Run the 2D copy a virtio-gpu kick queued, which the exit took under
    /// its first hold, with the platform unlocked. Then `lock` again: the
    /// finish posts the command's completion and runs the queues that waited,
    /// whose own copy, if they queued one, runs the same way; this hold's
    /// drain delivers the MSI-X.
    pub(crate) fn run_gpu_copies<'a>(
        &mut self,
        mut copy: Option<GpuCopy>,
        mut lock: impl FnMut() -> HeldPlatform<'a>,
        mem: &mut dyn GuestMemoryMut,
        trace: DrainTrace,
        context: DrainContext,
    ) -> Result<(), InterruptDeliveryError> {
        while let Some(mut job) = copy.take() {
            job.run(mem);
            let pending = {
                let mut platform = lock();
                copy = platform.finish_virtio_gpu_copy(job, mem);
                self.prepare_pending_delivery(&mut platform, mem, trace, context)
            };
            self.finish_prepared_interrupt_delivery(pending, trace)?;
        }
        Ok(())
    }
}
