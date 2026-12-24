//! Host-visible blob mapping into the shm window: map/unmap, interval allocation, rejection accounting.

use super::*;

impl VirtioGpu3d {
    pub(crate) fn resource_map_blob(
        &mut self,
        request: &[u8],
        hdr: CtrlHdr3d,
        out: &mut Vec<u8>,
    ) -> Result<(), u32> {
        let [resource_id, _padding] = read_words(request, 24)?;
        let shm_offset = read_le_u64(request, 32).ok_or(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)?;
        let size = self
            .blob_resources
            .get(&resource_id)
            .filter(|blob| blob.mapped.is_none() && blob.blob_mem == VIRTIO_GPU_BLOB_MEM_HOST3D)
            .map(|blob| blob.size)
            .ok_or(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)?;
        let page_size = self
            .shm_port
            .as_ref()
            .map_or(GpuShmPageSize::default(), |port| port.page_size())
            .bytes();
        // The page-rounded footprint the mapping will occupy. The guest chose
        // `size`; one within a page of u64::MAX has none. Both supported HVF
        // granules divide a macOS host page, so rounding to the selected granule
        // stays within the host page containing the end of the blob.
        let map_size = size
            .checked_next_multiple_of(page_size as u64)
            .filter(|&map_size| {
                shm_offset % page_size as u64 == 0
                    && shm_offset
                        .checked_add(map_size)
                        .is_some_and(|end| end <= self.shm_window_size)
                    && !self.interval_overlaps(shm_offset, map_size)
            })
            .ok_or(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)?;
        let backend = self
            .backend
            .as_mut()
            .ok_or(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)?;
        let mapped = backend
            .map_blob(resource_id)
            .ok_or(VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY)?;
        let mappable = !mapped.host_ptr.is_null()
            && mapped.host_ptr as usize % page_size == 0
            && mapped.size as u64 >= size;
        if !mappable
            || !self.shm_port.as_mut().is_some_and(|port| {
                port.map(mapped.host_ptr, map_size as usize, shm_offset)
                    .is_ok()
            })
        {
            backend.unmap_blob(resource_id);
            return Err(VIRTIO_GPU_RESP_ERR_OUT_OF_MEMORY);
        }
        if let Some(resource) = self.blob_resources.get_mut(&resource_id) {
            resource.mapped = Some((shm_offset, map_size as usize));
        }
        self.mapped_intervals
            .insert(shm_offset, (map_size, resource_id));
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_MAP_INFO, Some(hdr));
        out.extend_from_slice(&(mapped.map_info & VIRTIO_GPU_MAP_CACHE_MASK).to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes());
        Ok(())
    }

    pub(crate) fn resource_unmap_blob(&mut self, request: &[u8]) -> Result<(), u32> {
        let [resource_id, _padding] = read_words(request, 24)?;
        if !self.blob_resources.contains_key(&resource_id) {
            return Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER);
        }
        self.unmap_blob_resource(resource_id);
        Ok(())
    }

    pub(crate) fn unmap_blob_resource(&mut self, resource_id: u32) {
        let Some((shm_offset, mapped_size)) = self
            .blob_resources
            .get_mut(&resource_id)
            .and_then(|resource| resource.mapped.take())
        else {
            return;
        };
        if let Some(port) = self.shm_port.as_mut() {
            let _ = port.unmap(shm_offset, mapped_size);
        }
        if let Some(backend) = self.backend.as_mut() {
            backend.unmap_blob(resource_id);
        }
        self.mapped_intervals.remove(&shm_offset);
    }

    pub(crate) fn unmap_all_blobs(&mut self) {
        let ids: Vec<u32> = self.blob_resources.keys().copied().collect();
        for resource_id in ids {
            self.unmap_blob_resource(resource_id);
        }
    }

    pub(crate) fn interval_overlaps(&self, start: u64, size: u64) -> bool {
        let Some(end) = start.checked_add(size) else {
            return true;
        };
        self.mapped_intervals
            .iter()
            .any(|(other_start, (other_size, _))| {
                let other_end = other_start.saturating_add(*other_size);
                start < other_end && *other_start < end
            })
    }
}
