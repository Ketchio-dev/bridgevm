//! Apply a completed asynchronous present to the display and evidence feed.

use super::scanout_readback::{full_frame_readback, readback_to_blue_first};
use super::*;
use crate::virtio_gpu_3d::ScanoutPresentResult;
use std::fmt::Write as _;
use std::time::Instant;

impl VirtioGpu {
    pub(super) fn apply_async_present(
        &mut self,
        request: PresentRequest,
        rect: Rect,
        result: &ScanoutPresentResult,
    ) {
        let (width, height) = (request.source.width, request.source.height);
        if let Some(surface_id) = result.surface_id {
            self.record_3d_scanout_blit(
                request.resource_id,
                surface_id,
                width,
                height,
                result.blit_duration_ns,
            );
            self.pending_3d_scanout_blitted = true;
        }
        if result.readback_ok != Some(true) {
            if result.readback_ok == Some(false) && !self.scanout_iosurface {
                self.failed_cpu_readback(rect);
            }
            return;
        }
        let len = scanout_len(width, height);
        if self.scanout_readback_scratch.len() < len {
            return;
        }
        if let Some(info) = self.three_d.scanout_3d_info(request.resource_id) {
            readback_to_blue_first(&mut self.scanout_readback_scratch, info.format);
        }
        let rect = request.source.local_damage(rect);
        let swap_readback = full_frame_readback(width, height, self.width, self.height, rect);
        let composited = swap_readback
            || composite_host_3d_to_scanout(
                &self.scanout_readback_scratch,
                width,
                height,
                &mut self.scanout,
                self.width,
                self.height,
                rect,
            );
        if !composited {
            return;
        }
        if swap_readback {
            std::mem::swap(&mut self.scanout, &mut self.scanout_readback_scratch);
        }
        self.missed_3d_damage = None;
        self.last_3d_scanout_readback = Some(Instant::now());
        self.scanout_readback_count = self.scanout_readback_count.saturating_add(1);
        let bytes = u64::from(width)
            .saturating_mul(u64::from(height))
            .saturating_mul(4);
        self.scanout_readback_bytes = self.scanout_readback_bytes.saturating_add(bytes);
        let count = self.scanout_readback_count;
        let resource_id = request.resource_id;
        let transfer_ns = result.readback_duration_ns;
        self.record_trace_fields("scanout_readback", |fields| {
            let _ = write!(
                fields,
                ",\"resource_id\":{resource_id},\"width\":{width},\"height\":{height},\"bytes\":{bytes},\"duration_ns\":{transfer_ns},\"transfer_ns\":{transfer_ns},\"composite_ns\":0,\"deferred\":1,\"count\":{count}"
            );
        });
        self.publish_scanout_fb();
    }
}
