//! Scanout presentation: blob map and CPU readback.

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

    pub fn present_3d_scanout(
        &mut self,
        resource_id: u32,
        source: ScanoutSource,
        readback: Option<&mut [u8]>,
    ) -> ScanoutPresentResult {
        let Some(info) = self.scanout_3d_info(resource_id) else {
            return ScanoutPresentResult::default();
        };
        if !source.fits(info.width, info.height) {
            return ScanoutPresentResult::default();
        }
        self.backend
            .as_mut()
            .map_or_else(ScanoutPresentResult::default, |backend| {
                backend.scanout_present(resource_id, source, readback)
            })
    }

    /// Start a present the renderer executes off the caller's thread.
    /// `None` means the backend has no asynchronous path.
    pub fn scanout_present_start(
        &mut self,
        resource_id: u32,
        source: ScanoutSource,
        readback: Option<Vec<u8>>,
    ) -> Option<ScanoutPresentPending> {
        let info = self.scanout_3d_info(resource_id)?;
        if !source.fits(info.width, info.height) {
            return None;
        }
        self.backend
            .as_mut()
            .and_then(|backend| backend.scanout_present_start(resource_id, source, readback))
    }

    pub fn scanout_present_poll(
        &mut self,
        pending: &mut ScanoutPresentPending,
        block: bool,
    ) -> Option<(ScanoutPresentResult, Option<Vec<u8>>)> {
        self.backend
            .as_mut()
            .and_then(|backend| backend.scanout_present_poll(pending, block))
    }
}
