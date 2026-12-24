//! The VirGL 3D/2D resource registry: create, backing attach/detach, transfers, scanout classification.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use std::sync::Arc;

pub(crate) fn is_local_scanout_resource(args: Create3dArgs) -> bool {
    let display_binds = VIRGL_BIND_DISPLAY_TARGET | VIRGL_BIND_SCANOUT;
    args.target == PIPE_TEXTURE_2D
        && (1..=4).contains(&args.format)
        && args.bind & display_binds == display_binds
        && args.width > 0
        && args.height > 0
        && args.width <= MAX_LOCAL_SCANOUT_DIMENSION
        && args.height <= MAX_LOCAL_SCANOUT_DIMENSION
        && args.depth == 1
        && args.array_size == 1
        && args.last_level == 0
        && args.nr_samples == 0
}

pub(crate) const PIPE_TEXTURE_2D: u32 = 2;

pub(crate) const VIRGL_BIND_DISPLAY_TARGET: u32 = 1 << 7;

pub(crate) const VIRGL_BIND_SCANOUT: u32 = 1 << 18;

pub(crate) const MAX_LOCAL_SCANOUT_DIMENSION: u32 = 16_384;

impl VirtioGpu3d {
    pub fn register_2d_resource(&mut self, resource_id: u32) {
        if resource_id != 0 {
            self.resource_2d_ids.insert(resource_id);
        }
    }

    pub fn is_3d_resource(&self, resource_id: u32) -> bool {
        self.resource_3d_ids.contains(&resource_id)
    }

    pub fn scanout_3d_info(&self, resource_id: u32) -> Option<Create3dArgs> {
        self.resource_3d_info.get(&resource_id).copied()
    }

    pub fn local_3d_backing(&self, resource_id: u32) -> Option<&[BlobMemEntry]> {
        self.local_3d_backing
            .get(&resource_id)
            .map(|backing| backing.as_slice())
    }

    pub fn attach_3d_backing(
        &mut self,
        mem: &dyn GuestMemoryMut,
        resource_id: u32,
        backing: &[BlobMemEntry],
    ) -> bool {
        if !self.resource_3d_ids.contains(&resource_id) || backing.is_empty() {
            return false;
        }
        self.host_iovecs_scratch.clear();
        if !resolve_blob_iovecs_into(mem, backing, &mut self.host_iovecs_scratch) {
            return false;
        }
        if let Some(local_backing) = self.local_3d_backing.get_mut(&resource_id) {
            self.host_iovecs_scratch.clear();
            let info = &self.resource_3d_info[&resource_id];
            // Guest-chosen dimensions: the byte count can exceed u64.
            let required = u128::from(info.width) * u128::from(info.height) * 4;
            let available: u64 = backing.iter().map(|entry| u64::from(entry.len)).sum();
            if u128::from(available) < required {
                return false;
            }
            *local_backing = Arc::new(backing.to_vec());
            return true;
        }
        let attached = self
            .backend
            .as_mut()
            .is_some_and(|backend| backend.attach_backing(resource_id, &self.host_iovecs_scratch));
        self.host_iovecs_scratch.clear();
        attached
    }

    pub fn detach_3d_backing(&mut self, resource_id: u32) -> bool {
        if let Some(backing) = self.local_3d_backing.get_mut(&resource_id) {
            *backing = Arc::default();
            return true;
        }
        self.resource_3d_ids.contains(&resource_id)
            && self
                .backend
                .as_mut()
                .is_some_and(|backend| backend.detach_backing(resource_id))
    }

    pub(crate) fn transfer_3d(
        &mut self,
        request: &[u8],
        hdr: CtrlHdr3d,
        to_host: bool,
    ) -> Result<(), u32> {
        let [x, y, z, width, height, depth] = read_words(request, 24)?;
        let [resource_id, level, stride, layer_stride] = read_words(request, 56)?;
        let args = Transfer3dArgs {
            ctx_id: hdr.ctx_id,
            resource_id,
            x,
            y,
            z,
            width,
            height,
            depth,
            offset: read_le_u64(request, 48).unwrap(),
            level,
            stride,
            layer_stride,
        };
        if !self.resource_3d_ids.contains(&args.resource_id)
            || args.width == 0
            || args.height == 0
            || args.depth == 0
        {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        let transferred = self.local_3d_backing.contains_key(&args.resource_id)
            || self
                .backend
                .as_mut()
                .is_some_and(|backend| backend.transfer_3d(args, to_host));
        transferred.then_some(()).ok_or(VIRTIO_GPU_RESP_ERR_UNSPEC)
    }

    pub(crate) fn resource_exists(&self, resource_id: u32) -> bool {
        resource_id != 0
            && (self.resource_2d_ids.contains(&resource_id)
                || self.resource_3d_ids.contains(&resource_id)
                || self.blob_resources.contains_key(&resource_id))
    }
}
