//! Fence creation and completed-fence draining.

use super::*;
use std::sync::OnceLock;

/// Set by the live VMM; the renderer worker calls it after it forwards retired
/// fences or posts a CPU display readback, so the device need not wait for its
/// next timer exit. The probe's hook wakes its virtio-gpu queue thread, whose
/// pass delivers the parked responses, or else asks vCPU0 to leave
/// `hv_vcpu_run` for its drain to, like `nvme::FLUSH_DONE_HOOK`. Nothing polls
/// the renderer for fences.
pub static FENCE_DONE_HOOK: OnceLock<Box<dyn Fn() + Send + Sync>> = OnceLock::new();

impl VirtioGpu3d {
    pub fn drain_completed_fences_into(&mut self, out: &mut Vec<CompletedFence>) {
        if let Some(backend) = self.backend.as_mut() {
            backend.drain_completed_fences_into(out);
        }
    }

    pub fn create_fence(&mut self, fence: CompletedFence) -> bool {
        let Some(backend) = self.backend.as_mut() else {
            return false;
        };
        backend.create_fence(fence.ctx_id, fence.ring_idx, fence.fence_id)
    }
}
