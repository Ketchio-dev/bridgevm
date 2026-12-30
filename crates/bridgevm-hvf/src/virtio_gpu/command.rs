use super::scanout::full_rect;
use super::unlocked_copy::CopyWork;
use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_gpu_3d::VIRTIO_GPU_CMD_CTX_DESTROY;

impl VirtioGpu {
    pub(crate) fn handle_cursor_request_into(&mut self, request: &[u8], out: &mut Vec<u8>) {
        let hdr = CtrlHdr::parse(request);
        match hdr.map(|h| h.typ) {
            Some(typ @ (VIRTIO_GPU_CMD_UPDATE_CURSOR | VIRTIO_GPU_CMD_MOVE_CURSOR)) => {
                self.cursor.command(typ, request, &self.resources);
                // The guest can move the cursor without painting another frame.
                #[cfg(target_os = "macos")]
                if let Some(sink) = &self.fb_sink {
                    sink.wake_display();
                }
                response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
            }
            _ => response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr),
        }
    }

    pub(crate) fn handle_control_request_into(
        &mut self,
        mem: &dyn GuestMemoryMut,
        request: &[u8],
        out: &mut Vec<u8>,
    ) {
        let Some(hdr) = CtrlHdr::parse(request) else {
            response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, None);
            return;
        };
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, Some(hdr));
        let result = match hdr.typ {
            VIRTIO_GPU_CMD_GET_DISPLAY_INFO => {
                self.response_display_info_into(hdr, out);
                Ok(())
            }
            VIRTIO_GPU_CMD_GET_EDID => {
                self.response_edid_into(hdr, out);
                Ok(())
            }
            VIRTIO_GPU_CMD_RESOURCE_CREATE_2D => self.resource_create_2d(request),
            VIRTIO_GPU_CMD_RESOURCE_UNREF => self.resource_unref(request),
            VIRTIO_GPU_CMD_RESOURCE_ATTACH_BACKING => self.attach_backing(mem, request),
            VIRTIO_GPU_CMD_RESOURCE_DETACH_BACKING => self.detach_backing(request),
            VIRTIO_GPU_CMD_SET_SCANOUT => self.set_scanout(request),
            VIRTIO_GPU_CMD_SET_SCANOUT_BLOB => self.set_scanout_blob(request),
            VIRTIO_GPU_CMD_TRANSFER_TO_HOST_2D => self.transfer_to_host_2d(mem, request),
            VIRTIO_GPU_CMD_RESOURCE_FLUSH => self.resource_flush(mem, request),
            _ => {
                self.record_3d_command(hdr.typ);
                if hdr.typ == VIRTIO_GPU_CMD_CTX_DESTROY {
                    let ctx_resources: Vec<u32> = self
                        .blob_scanout
                        .iter()
                        .map(|scanout| scanout.resource_id)
                        .chain(self.scanout_mappings.keys().copied())
                        .filter(|&id| self.three_d.ctx_has_resource(hdr.ctx_id, id))
                        .collect();
                    for resource_id in ctx_resources {
                        self.release_scanout_blob(resource_id);
                    }
                }
                let result = self.three_d.execute(Some(mem), request, hdr, out);
                if let Some(copy) = self.three_d.queued_copy.take() {
                    self.start_copy(full_rect(0, 0), CopyWork::Local(copy), mem);
                }
                result
            }
        };
        if let Err(error) = result {
            response_hdr_into(out, error, Some(hdr));
        }
    }
}
