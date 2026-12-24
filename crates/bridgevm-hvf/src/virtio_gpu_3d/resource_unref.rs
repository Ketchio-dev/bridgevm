//! Resource unref: renderer destruction and per-context detach.

use super::*;

impl VirtioGpu3d {
    pub fn unref_resource(&mut self, resource_id: u32) {
        // virgl_renderer_resource_unref detaches the resource from every
        // context, so a reused id stays unattached until the guest attaches it.
        for resources in self.ctx_resources.values_mut() {
            resources.remove(&resource_id);
        }
        self.resource_2d_ids.remove(&resource_id);
        let mut destroy_backend_resource = self.resource_3d_ids.remove(&resource_id);
        if self.local_3d_backing.remove(&resource_id).is_some() {
            destroy_backend_resource = false;
        }
        self.resource_3d_info.remove(&resource_id);
        self.typed_blobs.remove(&resource_id);
        if self.blob_resources.contains_key(&resource_id) {
            self.unmap_blob_resource(resource_id);
            self.blob_resources.remove(&resource_id);
            destroy_backend_resource = true;
        }
        if destroy_backend_resource {
            if let Some(backend) = self.backend.as_mut() {
                backend.destroy_resource(resource_id);
            }
        }
    }
}
