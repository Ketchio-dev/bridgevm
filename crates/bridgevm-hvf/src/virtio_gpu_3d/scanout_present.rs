//! Scanout pixels: blob mappings and renderer reads.

use super::*;

impl VirtioGpu3d {
    pub fn scanout_map_blob(&mut self, resource_id: u32) -> Option<ScanoutMappedBlob> {
        self.backend.as_mut()?.scanout_map(resource_id)
    }

    pub fn scanout_unmap_blob(&mut self, resource_id: u32) {
        if let Some(backend) = self.backend.as_mut() {
            backend.scanout_unmap(resource_id);
        }
    }

    /// Start reading `source` of the 3D resource into `pixels`.
    pub fn start_scanout_read(
        &mut self,
        resource_id: u32,
        source: ScanoutSource,
        pixels: Vec<u8>,
    ) -> Option<ScanoutRead> {
        let info = self.scanout_3d_info(resource_id)?;
        if !source.fits(info.width, info.height) {
            return None;
        }
        let backend = self.backend.as_mut()?;
        Some(backend.scanout_read_start(resource_id, source, pixels))
    }
}
