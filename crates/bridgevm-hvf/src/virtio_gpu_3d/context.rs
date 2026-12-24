//! 3D context lifecycle and per-context resource attach/detach bookkeeping.

use super::*;

impl VirtioGpu3d {
    pub fn has_live_context(&self, ctx_id: u32) -> bool {
        self.live_contexts.contains_key(&ctx_id)
    }

    pub fn ctx_has_resource(&self, ctx_id: u32, resource_id: u32) -> bool {
        self.ctx_resources
            .get(&ctx_id)
            .is_some_and(|resources| resources.contains(&resource_id))
    }

    pub(crate) fn ctx_create(&mut self, request: &[u8], hdr: CtrlHdr3d) -> Result<(), u32> {
        let name = request.get(32..CTX_CREATE_LEN);
        let (Some(backend), Some(name)) = (self.backend.as_mut(), name) else {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        };
        let [name_len, context_init] = read_words(request, 24)?;
        if hdr.ctx_id == 0 || self.live_contexts.contains_key(&hdr.ctx_id) {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        let name = &name[..name_len.min(64) as usize];
        if !backend.ctx_create(hdr.ctx_id, context_init, name) {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }
        self.live_contexts.insert(
            hdr.ctx_id,
            context_init & VIRTIO_GPU_CONTEXT_INIT_CAPSET_MASK,
        );
        self.ctx_resources.entry(hdr.ctx_id).or_default();
        Ok(())
    }

    pub(crate) fn ctx_destroy(&mut self, hdr: CtrlHdr3d) -> Result<(), u32> {
        if self.live_contexts.remove(&hdr.ctx_id).is_none() {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        self.ctx_resources.remove(&hdr.ctx_id);
        if let Some(backend) = self.backend.as_mut() {
            backend.ctx_destroy(hdr.ctx_id);
        }
        Ok(())
    }

    pub(crate) fn ctx_attach_resource(
        &mut self,
        request: &[u8],
        hdr: CtrlHdr3d,
    ) -> Result<(), u32> {
        let resource_id = self.context_resource(request)?;
        if let Some(resources) = self.ctx_resources.get_mut(&hdr.ctx_id) {
            resources.insert(resource_id);
        }
        if let Some(backend) = self.renderer_of(resource_id) {
            backend.ctx_attach_resource(hdr.ctx_id, resource_id);
        }
        Ok(())
    }

    pub(crate) fn ctx_detach_resource(
        &mut self,
        request: &[u8],
        hdr: CtrlHdr3d,
    ) -> Result<(), u32> {
        let resource_id = self.context_resource(request)?;
        if let Some(resources) = self.ctx_resources.get_mut(&hdr.ctx_id) {
            resources.remove(&resource_id);
        }
        if let Some(backend) = self.renderer_of(resource_id) {
            backend.ctx_detach_resource(hdr.ctx_id, resource_id);
        }
        Ok(())
    }

    fn context_resource(&self, request: &[u8]) -> Result<u32, u32> {
        let [resource_id, _padding] = read_words(request, 24)?;
        if !self.resource_exists(resource_id) {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        Ok(resource_id)
    }

    /// The renderer, unless `resource_id` lives in guest backing only.
    fn renderer_of(&mut self, resource_id: u32) -> Option<&mut Box<dyn VirtioGpu3dBackend>> {
        let local = self.local_3d_backing.contains_key(&resource_id);
        self.backend.as_mut().filter(|_| !local)
    }
}
