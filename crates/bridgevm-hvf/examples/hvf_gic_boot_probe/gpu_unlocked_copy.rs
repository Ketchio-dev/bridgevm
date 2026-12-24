//! virtio-gpu 2D frame copies off the platform lock (the library's
//! virtio_gpu/unlocked_copy.rs): the kicking vCPU's run of each copy between
//! two holds. The 3D device's blob flush copies run on its queue thread
//! (gpu_queue_thread.rs).

use crate::platform_lock_holds::HeldPlatform;
use crate::*;
use bridgevm_hvf::virtio_gpu::GpuCopy;

impl InterruptDrain {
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
        context: DrainContext,
    ) -> Result<(), DeliveryError> {
        while let Some(mut job) = copy.take() {
            job.run(mem);
            let pending = {
                let mut platform = lock();
                copy = platform.finish_virtio_gpu_copy(job, mem);
                self.prepare(&mut platform, mem, context)
            };
            pending.and_then(|()| self.finish(context))?;
        }
        Ok(())
    }
}
