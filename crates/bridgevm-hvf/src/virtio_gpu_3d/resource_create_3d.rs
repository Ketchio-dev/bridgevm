//! RESOURCE_CREATE_3D decode, renderer/local classification and registration.

use super::resource_3d::*;
use super::*;

impl VirtioGpu3d {
    pub(crate) fn resource_create_3d(&mut self, request: &[u8]) -> Result<(), u32> {
        let [resource_id, target, format, bind, width, height, depth, array_size, last_level, nr_samples, flags, _padding] =
            read_words(request, 24)?;
        let args = Create3dArgs {
            resource_id,
            target,
            format,
            bind,
            width,
            height,
            depth,
            array_size,
            last_level,
            nr_samples,
            flags,
        };
        if args.resource_id == 0 || self.resource_exists(args.resource_id) {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        // The Venus WDDM KMD creates its shared primary before the UMD has
        // created the context whose numeric id is used by the subsequent
        // CTX_ATTACH_RESOURCE.  Keep that narrowly identified display resource
        // in guest backing even when the renderer also supports legacy virgl
        // resources; otherwise the early attach is lost inside virglrenderer.
        // Non-scanout render targets continue through the renderer below.
        let local_scanout = self.backend.is_some() && is_local_scanout_resource(args);
        let created = local_scanout
            || self
                .backend
                .as_mut()
                .is_some_and(|backend| backend.create_3d(args));
        if !created {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }
        self.resource_3d_ids.insert(args.resource_id);
        self.resource_3d_info.insert(args.resource_id, args);
        if local_scanout {
            self.local_3d_backing
                .insert(args.resource_id, Default::default());
        }
        Ok(())
    }
}
