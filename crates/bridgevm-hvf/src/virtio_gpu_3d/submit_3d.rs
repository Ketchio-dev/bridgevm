//! SUBMIT_3D command-buffer validation and hand-off to the renderer.

use super::*;
use crate::fwcfg::GuestMemoryMut;

impl VirtioGpu3d {
    pub(crate) fn dispatch_submit(&mut self, cmdbuf: &[u8], hdr: CtrlHdr3d) -> Result<(), u32> {
        let Some(backend) = self.backend.as_mut() else {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        };
        let result = backend.submit_3d(hdr.ctx_id, cmdbuf);
        self.last_submit_diagnostic = result.diagnostic;
        if !result.accepted {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }
        if let Some(wake) = &self.venus_work_wake {
            if !cmdbuf.is_empty()
                && self
                    .live_contexts
                    .get(&hdr.ctx_id)
                    .is_some_and(|&capset| capset_wakes_vcpu(capset))
            {
                wake.submitted();
            }
        }
        self.submits = self.submits.saturating_add(1);
        Ok(())
    }

    pub(crate) fn submit_3d(
        &mut self,
        mem: Option<&dyn GuestMemoryMut>,
        request: &[u8],
        hdr: CtrlHdr3d,
    ) -> Result<(), u32> {
        self.last_submit_diagnostic = None;
        if self.backend.is_none() {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        if request.len() < SUBMIT_3D_LEN {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        let size = read_le_u32(request, 24).unwrap_or(0) as usize;
        // The Windows VirGL driver uses an empty context-0 submit as a queue
        // synchronization no-op. It has no renderer payload or context state to
        // validate, so acknowledge it without calling virglrenderer.
        if size == 0 && hdr.ctx_id == 0 {
            return Ok(());
        }
        if size > MAX_SUBMIT_3D_BYTES || request.len().saturating_sub(SUBMIT_3D_LEN) < size {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        let cmdbuf = &request[SUBMIT_3D_LEN..SUBMIT_3D_LEN + size];
        // Copies between guest-backed surfaces never reach the renderer, with or
        // without a live context. The 2026 neptune-era KMD wraps its GDI
        // shadow->primary blt in a real virgl context (CTX_CREATE
        // "virgl-gdi-blt" + SUBMIT RESOURCE_COPY_REGION); the primary lives in
        // guest backing as a local scanout resource that virglrenderer has never
        // seen, so forwarding the copy yields "Illegal resource" (b1-kmd-094334).
        // Only buffers made entirely of such copies are claimed.
        if let Some((mem, copy)) = mem.zip(self.plan_local_copy(cmdbuf)) {
            self.start_local_copy(mem, copy?);
            self.local_copy_submits = self.local_copy_submits.saturating_add(1);
            self.submits = self.submits.saturating_add(1);
            return Ok(());
        }
        if !self.live_contexts.contains_key(&hdr.ctx_id) {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        if self.set_blob_type(cmdbuf, hdr.ctx_id).is_some() {
            return Ok(());
        }
        if let Some(mem) = mem {
            if let Some(copy) = self.plan_blob_present(cmdbuf, hdr.ctx_id) {
                self.start_local_copy(mem, copy?);
                return Ok(());
            }
        }
        self.dispatch_submit(cmdbuf, hdr)
    }
}
