//! Routing a decoded command to the responsible handler.

use super::*;
use crate::fwcfg::GuestMemoryMut;

impl VirtioGpu3d {
    /// Runs one command and returns its response.
    pub fn handle(
        &mut self,
        mem: Option<&dyn GuestMemoryMut>,
        request: &[u8],
        hdr: CtrlHdr3d,
    ) -> Vec<u8> {
        let mut out = Vec::new();
        response_hdr_into(&mut out, VIRTIO_GPU_RESP_OK_NODATA, Some(hdr));
        if let Err(error) = self.execute(mem, request, hdr, &mut out) {
            response_hdr_into(&mut out, error, Some(hdr));
        }
        if let Some((mem, copy)) = mem.zip(self.queued_copy.take()) {
            copy.run(mem);
            self.finish_local_copy(copy);
        }
        out
    }

    /// Runs one command. The caller has already written an OK_NODATA response to
    /// `out`; a handler with a payload replaces it, and an error is the response
    /// type to send instead.
    pub(crate) fn execute(
        &mut self,
        mem: Option<&dyn GuestMemoryMut>,
        request: &[u8],
        hdr: CtrlHdr3d,
        out: &mut Vec<u8>,
    ) -> Result<(), u32> {
        match hdr.typ {
            VIRTIO_GPU_CMD_GET_CAPSET_INFO => self.get_capset_info(request, hdr, out),
            VIRTIO_GPU_CMD_GET_CAPSET => self.get_capset(request, hdr, out),
            VIRTIO_GPU_CMD_RESOURCE_CREATE_BLOB => self.resource_create_blob(mem, request, hdr),
            VIRTIO_GPU_CMD_CTX_CREATE => self.ctx_create(request, hdr),
            VIRTIO_GPU_CMD_CTX_DESTROY => self.ctx_destroy(hdr),
            VIRTIO_GPU_CMD_CTX_ATTACH_RESOURCE => self.ctx_attach_resource(request, hdr),
            VIRTIO_GPU_CMD_CTX_DETACH_RESOURCE => self.ctx_detach_resource(request, hdr),
            VIRTIO_GPU_CMD_RESOURCE_CREATE_3D => self.resource_create_3d(request),
            VIRTIO_GPU_CMD_TRANSFER_TO_HOST_3D => self.transfer_3d(request, hdr, true),
            VIRTIO_GPU_CMD_TRANSFER_FROM_HOST_3D => self.transfer_3d(request, hdr, false),
            VIRTIO_GPU_CMD_SUBMIT_3D => self.submit_3d(request, hdr),
            VIRTIO_GPU_CMD_RESOURCE_MAP_BLOB => self.resource_map_blob(request, hdr, out),
            VIRTIO_GPU_CMD_RESOURCE_UNMAP_BLOB => self.resource_unmap_blob(request),
            _ => Err(VIRTIO_GPU_RESP_ERR_UNSPEC),
        }
    }
}
