//! Backend fence retirement and the responses parked on it.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_gpu_3d::CompletedFence;
use crate::virtio_gpu_3d::VIRTIO_GPU_FLAG_FENCE;

#[derive(Debug, Clone)]
pub(crate) struct PendingFencedResponse {
    pub(crate) queue_index: usize,
    pub(crate) queue: VirtioGpuQueue,
    pub(crate) head: u16,
    pub(crate) descs: Vec<Descriptor>,
    pub(crate) response: Vec<u8>,
    pub(crate) fence: CompletedFence,
}

impl VirtioGpu {
    /// Hold a control-queue chain, taking its buffers, until the renderer
    /// retires its fence. `false`: it completes now.
    ///
    /// Defer only commands that can leave GPU work in flight. Resource/context
    /// lifecycle, capset, and map operations are complete when their backend
    /// call returns, so their fence is already satisfied. In particular,
    /// RESOURCE_CREATE_3D normally carries ctx_id=0; trying to create a context
    /// fence for it is invalid in virglrenderer and floods the host log.
    pub(crate) fn park_on_fence(
        &mut self,
        queue: &VirtioGpuQueue,
        head: u16,
        hdr: CtrlHdr,
        descs: &mut Vec<Descriptor>,
        response: &mut Vec<u8>,
    ) -> bool {
        // The WDDM KMD uses numeric context ids for its display-copy path
        // before any UMD VIOGPU_CTX_INIT/CTX_CREATE. Those commands are
        // handled synchronously by the local scanout path and have no
        // renderer context on which virglrenderer could create a fence.
        if hdr.flags & VIRTIO_GPU_FLAG_FENCE == 0
            || hdr.ctx_id == 0
            || !self.three_d.has_backend()
            || !self.three_d.has_live_context(hdr.ctx_id)
            || !command_requires_backend_fence(hdr.typ)
        {
            return false;
        }
        let fence = CompletedFence {
            ctx_id: hdr.ctx_id,
            ring_idx: hdr.ring_idx,
            fence_id: hdr.fence_id,
        };
        // If virgl rejects the requested timeline, the command response is
        // still delivered; there is no backend fence that can retire it.
        let created = self.three_d.create_fence(fence);
        self.trace_fence_create(fence, created, if created { "parked" } else { "immediate" });
        if created {
            self.pending_fenced.push_back(PendingFencedResponse {
                queue_index: QUEUE_CONTROL,
                queue: *queue,
                head,
                descs: std::mem::take(descs),
                response: std::mem::take(response),
                fence,
            });
        }
        created
    }

    pub fn drain_completed_fences(&mut self, mem: &mut dyn GuestMemoryMut) {
        // Per-exit poll runs ~10k/s. With no fence awaiting a guest response
        // there is nothing to deliver, and in direct renderer mode each poll
        // is a renderer call on this vCPU.
        if self.pending_fenced.is_empty() {
            return;
        }
        self.drain_completed_fences_inner(mem, false);
    }

    pub(crate) fn drain_completed_fences_after_queue(&mut self, mem: &mut dyn GuestMemoryMut) {
        self.drain_completed_fences_inner(mem, true);
    }

    pub(crate) fn drain_completed_fences_inner(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        after_queue: bool,
    ) {
        let mut completed = std::mem::take(&mut self.completed_fences_scratch);
        completed.clear();
        if after_queue {
            self.three_d
                .drain_completed_fences_after_queue_into(&mut completed);
        } else {
            self.three_d.drain_completed_fences_into(&mut completed);
        }
        if completed.is_empty() || self.pending_fenced.is_empty() {
            for fence in &completed {
                self.trace_fence_complete(*fence);
            }
            completed.clear();
            self.completed_fences_scratch = completed;
            return;
        }
        for fence in &completed {
            self.trace_fence_complete(*fence);
        }
        for _ in 0..self.pending_fenced.len() {
            let pending_response = self.pending_fenced.pop_front().unwrap();
            let ready = completed.iter().any(|completed| {
                completed.ctx_id == pending_response.fence.ctx_id
                    && completed.ring_idx == pending_response.fence.ring_idx
                    && completed.fence_id >= pending_response.fence.fence_id
            });
            if !ready {
                self.pending_fenced.push_back(pending_response);
                continue;
            }

            let used_len =
                Self::scatter_write(mem, &pending_response.descs, &pending_response.response);
            self.trace_fence_delivery(pending_response.fence, used_len);
            Self::write_used(
                mem,
                &pending_response.queue,
                pending_response.head,
                used_len,
            );
            self.pci.mark_queue_interrupt(pending_response.queue_index);
            self.recycle_parked_response_buffers(pending_response.descs, pending_response.response);
        }
        completed.clear();
        self.completed_fences_scratch = completed;
    }
}
