//! 3D scanout presentation: GL readback pacing, IOSurface blit and verify, deferred flush.

use super::scanout_readback::{fnv1a64, full_frame_readback, readback_to_blue_first};
use super::*;
use crate::virtio_gpu_3d::ScanoutSource;
use std::fmt::Write as _;
use std::path::PathBuf;
use std::time::Duration;
use std::time::Instant;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum ScanoutReadbackOutcome {
    Done,
    NotDue,
    NoFrame,
}

// Keep pending, cancelled and failed damage in resource coordinates until
// compositing, so a rebind can clip it against the new source rectangle.
fn clip_to_view(rect: Rect, view: Rect) -> Option<Rect> {
    let x = rect.x.max(view.x);
    let y = rect.y.max(view.y);
    let right = rect
        .x
        .saturating_add(rect.width)
        .min(view.x.saturating_add(view.width));
    let bottom = rect
        .y
        .saturating_add(rect.height)
        .min(view.y.saturating_add(view.height));
    (right > x && bottom > y).then(|| Rect {
        x,
        y,
        width: right - x,
        height: bottom - y,
    })
}

impl ScanoutSource {
    pub(super) fn local_damage(self, rect: Rect) -> Rect {
        Rect {
            x: rect.x - self.x,
            y: rect.y - self.y,
            ..rect
        }
    }
}

impl VirtioGpu {
    pub fn set_3d_scanout_readback_interval(&mut self, interval: Duration) {
        self.scanout_readback_interval = interval;
        self.last_3d_scanout_readback = None;
    }

    pub fn set_3d_scanout_deferred(&mut self, deferred: bool) {
        self.scanout_3d_deferred = deferred;
        if !deferred {
            self.pending_3d_scanout = None;
            self.pending_3d_scanout_fresh = false;
        }
    }

    pub fn set_3d_scanout_iosurface(&mut self, enabled: bool, verify: bool) {
        self.scanout_iosurface = enabled;
        self.scanout_iosurface_verify = enabled && verify;
        if enabled {
            self.forget_published_iosurface();
        }
    }

    /// The app shows the surface the file names for as long as the file stays, and keeps that surface
    /// alive itself: a new helper (a Windows restart) or a device reset removes it, so the boot screens
    /// in the plain framebuffer show until Windows draws through 3D again. They stayed frozen on the
    /// last desktop, through updates and recovery screens.
    pub(crate) fn forget_published_iosurface(&mut self) {
        self.scanout_iosurface_id = None;
        if let Some(path) = &self.published_iosurface {
            let _ = std::fs::remove_file(path);
        }
    }

    pub(crate) fn scanout_readback_due(&self, now: Instant) -> bool {
        self.last_3d_scanout_readback.is_none_or(|last| {
            now.saturating_duration_since(last) >= self.scanout_readback_interval
        })
    }

    /// Remember missed pixels, not pending work: only a guest flush should
    /// cause another read. Async completions have already passed the epoch check.
    pub(super) fn failed_cpu_readback(&mut self, rect: Rect) {
        self.missed_3d_damage = Some(rect);
    }

    fn visible_view(&self, view: Rect) -> Rect {
        Rect {
            width: view.width.min(self.width),
            height: view.height.min(self.height),
            ..view
        }
    }

    // SET_SCANOUT validated the view against the resource. Keep the existing
    // transfer dimensions for unshifted reads and IOSurface verification.
    pub(super) fn readback_source(&self, width: u32, height: u32) -> ScanoutSource {
        match self.last_set_scanout_rect {
            Some(view) if !self.scanout_iosurface && (view.x != 0 || view.y != 0) => {
                let view = self.visible_view(view);
                ScanoutSource {
                    x: view.x,
                    y: view.y,
                    width: view.width,
                    height: view.height,
                }
            }
            _ => ScanoutSource::origin(width.min(self.width), height.min(self.height)),
        }
    }

    fn visible_cpu_damage(&self, rect: Rect) -> Option<Rect> {
        match self.last_set_scanout_rect {
            Some(view) if !self.scanout_iosurface => clip_to_view(rect, self.visible_view(view)),
            _ => Some(rect),
        }
    }

    pub(super) fn readback_damage(&self, rect: Rect) -> Option<Rect> {
        // Only a visible flush can trigger recovery. A cancelled read from
        // a previous view contributes just its still-visible damage.
        let visible = self.visible_cpu_damage(rect)?;
        match self.missed_3d_damage {
            Some(missed) if !self.scanout_iosurface => Some(union_rect(missed, visible)),
            _ => Some(visible),
        }
    }

    pub(super) fn rebind_cpu_damage(&self, resource_id: u32, view: Rect) -> Option<Rect> {
        let bound = self.scanout_resource?;
        let old = self.last_set_scanout_rect?;
        let visible = self.visible_view(view);
        let cancelled = self.async_present_pending.as_ref().and_then(|(_, req, r)| {
            self.async_present
                .resolve_completion(*req, Some(bound))
                .ok()?;
            Some(*r)
        });
        if bound == resource_id {
            // The epoch change rejects the old pixels, not their damage.
            // An undispatched flush is still pending and clips at dispatch.
            let missed = cancelled.or(self.missed_3d_damage)?;
            return clip_to_view(missed, visible);
        }
        // On a page flip the replacement image covers the previous frame.
        let pending = matches!(self.pending_3d_scanout, Some((id, r))
            if id == bound && clip_to_view(r, visible).is_some());
        (old == view && (pending || cancelled.is_some() || self.missed_3d_damage.is_some()))
            .then_some(visible)
    }

    pub(crate) fn defer_3d_scanout(&mut self, resource_id: u32, rect: Rect) {
        // Clip before union: two off-view flushes can bound a visible region.
        let Some(rect) = self.visible_cpu_damage(rect) else {
            return;
        };
        self.deferred_scanout_flush_count = self.deferred_scanout_flush_count.saturating_add(1);
        let pending = match self.pending_3d_scanout.take() {
            Some((pending_id, pending_rect)) if pending_id == resource_id => {
                // A same-resource rebind may have moved or shrunk the view.
                let pending = self.visible_cpu_damage(pending_rect);
                (resource_id, pending.map_or(rect, |r| union_rect(r, rect)))
            }
            // A different resource means the scanout switched; the stale
            // pending frame is superseded, not unioned.
            _ => (resource_id, rect),
        };
        self.pending_3d_scanout = Some(pending);
        self.pending_3d_scanout_fresh = true;
        self.pending_3d_scanout_blitted = false;
        if self.deferred_scanout_flush_count <= 8 {
            let count = self.deferred_scanout_flush_count;
            self.record_trace_fields("scanout_readback_deferred", |fields| {
                let _ = write!(fields, ",\"resource_id\":{resource_id},\"count\":{count}");
            });
        }
    }

    /// Service deferred CPU display work on the queue thread, even when the guest
    /// is asleep. The renderer notifies us on completion; only pacing needs a timer.
    pub(crate) fn queue_scanout_deadline(&mut self) -> Option<Instant> {
        if !self.scanout_async_present || self.scanout_iosurface {
            return None;
        }
        self.service_deferred_3d_scanout();
        self.pending_3d_scanout?;
        if self.async_present_pending.is_some() {
            return None;
        }
        Some(
            self.last_3d_scanout_readback
                .and_then(|last| last.checked_add(self.scanout_readback_interval))
                .unwrap_or_else(Instant::now),
        )
    }

    /// Service a flush-deferred 3D scanout readback from a drain or queue pass.
    /// The fresh flag skips the drain pass of the exit that armed the flush,
    /// so the guest sees its RESOURCE_FLUSH response and the vCPU resumes
    /// before this thread pays for the GL readback. A pacing-not-due pending
    /// frame is kept (delayed), never dropped.
    pub fn service_deferred_3d_scanout(&mut self) {
        // A present started on an earlier drain may have finished; applying it
        // is worthwhile even when no new frame is pending.
        self.collect_async_present();
        let Some((resource_id, rect)) = self.pending_3d_scanout else {
            return;
        };
        if self.pending_3d_scanout_fresh {
            self.pending_3d_scanout_fresh = false;
            return;
        }
        if self.scanout_resource != Some(resource_id) || !self.three_d.is_3d_resource(resource_id) {
            self.pending_3d_scanout = None;
            return;
        }
        // Without an IOSurface the readback is the display. Keep the latest damage here
        // until it can actually be copied: a worker completion restarts the pacing interval,
        // so promoting a queued replacement immediately would dispatch it with no output.
        if self.scanout_async_present
            && !self.scanout_iosurface
            && (self.async_present_pending.is_some() || !self.scanout_readback_due(Instant::now()))
        {
            return;
        }
        let Some(rect) = self.readback_damage(rect) else {
            self.pending_3d_scanout = None;
            return;
        };
        if self.service_async_present(resource_id, rect) {
            self.pending_3d_scanout = None;
            return;
        }
        let readback_due = self.scanout_readback_due(Instant::now());
        let blit_with_readback = readback_due
            && self.scanout_iosurface
            && (!self.pending_3d_scanout_blitted || self.scanout_iosurface_verify);
        if !readback_due && (!self.pending_3d_scanout_blitted || self.scanout_iosurface_verify) {
            // A pacing-held frame must still reach the interactive display.
            // Only the later due readback is withheld.
            self.blit_3d_scanout_iosurface(resource_id);
            self.pending_3d_scanout_blitted = true;
        }
        match self.try_3d_scanout_readback(resource_id, rect, true, blit_with_readback) {
            ScanoutReadbackOutcome::NotDue => {}
            ScanoutReadbackOutcome::NoFrame => {
                self.pending_3d_scanout = None;
            }
            ScanoutReadbackOutcome::Done => {
                self.pending_3d_scanout = None;
                self.deferred_scanout_serviced_count =
                    self.deferred_scanout_serviced_count.saturating_add(1);
                self.publish_scanout_fb();
            }
        }
    }

    pub(crate) fn try_3d_scanout_readback(
        &mut self,
        resource_id: u32,
        rect: Rect,
        deferred: bool,
        blit_iosurface: bool,
    ) -> ScanoutReadbackOutcome {
        if !self.scanout_readback_due(Instant::now()) {
            return ScanoutReadbackOutcome::NotDue;
        }
        self.scanout_readback_attempt_count = self.scanout_readback_attempt_count.saturating_add(1);
        let started = Instant::now();
        let Some(info) = self.three_d.scanout_3d_info(resource_id) else {
            return ScanoutReadbackOutcome::NoFrame;
        };
        let source = self.readback_source(info.width, info.height);
        let (readback_width, readback_height) = (source.width, source.height);
        let readback_len = scanout_len(readback_width, readback_height);
        self.scanout_readback_scratch.resize(readback_len, 0);
        let present = self.three_d.present_3d_scanout(
            resource_id,
            source,
            blit_iosurface,
            Some(&mut self.scanout_readback_scratch),
        );
        if let Some(surface_id) = present.surface_id {
            self.record_3d_scanout_blit(
                resource_id,
                surface_id,
                readback_width,
                readback_height,
                present.blit_duration_ns,
            );
            self.pending_3d_scanout_blitted = true;
        }
        let transfer_ok = present.readback_ok.unwrap_or(false);
        let transfer_ns = present.readback_duration_ns;
        let composite_started = Instant::now();
        if transfer_ok {
            readback_to_blue_first(&mut self.scanout_readback_scratch, info.format);
        }
        let damage = source.local_damage(rect);
        let swap_readback = transfer_ok
            && full_frame_readback(
                readback_width,
                readback_height,
                self.width,
                self.height,
                damage,
            );
        let readback_ok = transfer_ok
            && (swap_readback
                || composite_host_3d_to_scanout(
                    &self.scanout_readback_scratch,
                    readback_width,
                    readback_height,
                    &mut self.scanout,
                    self.width,
                    self.height,
                    damage,
                ));
        let composite_ns = composite_started
            .elapsed()
            .as_nanos()
            .min(u128::from(u64::MAX)) as u64;
        let elapsed = started.elapsed();
        let duration_ns = elapsed.as_nanos().min(u128::from(u64::MAX)) as u64;
        self.scanout_readback_nanoseconds = self
            .scanout_readback_nanoseconds
            .saturating_add(duration_ns);
        if readback_ok && self.scanout_iosurface_verify {
            // Hash four orientations to identify the GPU blit's transform.
            let scratch = &self.scanout_readback_scratch[..readback_len];
            let row_bytes = readback_width as usize * 4;
            let rows = readback_height as usize;
            let cpu_checksum = fnv1a64(scratch);
            let mut flip = 0xcbf2_9ce4_8422_2325u64;
            let mut swap = 0xcbf2_9ce4_8422_2325u64;
            let mut flip_swap = 0xcbf2_9ce4_8422_2325u64;
            let fnv_byte = |hash: &mut u64, byte: u8| {
                *hash ^= u64::from(byte);
                *hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
            };
            for y in 0..rows {
                let row = &scratch[y * row_bytes..(y + 1) * row_bytes];
                let flipped_row = &scratch[(rows - 1 - y) * row_bytes..(rows - y) * row_bytes];
                for x in (0..row_bytes).step_by(4) {
                    for (hash, src) in [(&mut swap, row), (&mut flip_swap, flipped_row)] {
                        fnv_byte(hash, src[x + 2]);
                        fnv_byte(hash, src[x + 1]);
                        fnv_byte(hash, src[x]);
                        fnv_byte(hash, src[x + 3]);
                    }
                }
                for &byte in flipped_row {
                    fnv_byte(&mut flip, byte);
                }
            }
            if let Some(gpu_checksum) = self.three_d.scanout_iosurface_checksum() {
                let matched = cpu_checksum == gpu_checksum;
                let matched_flip = flip == gpu_checksum;
                let matched_swap = swap == gpu_checksum;
                let matched_flip_swap = flip_swap == gpu_checksum;
                let any_match = matched || matched_flip || matched_swap || matched_flip_swap;
                if !(any_match || self.scanout_iosurface_dumped) {
                    // First unexplained mismatch: dump both buffers beside
                    // the trace JSONL for offline inspection.
                    self.scanout_iosurface_dumped = true;
                    if let Some(dir) = std::env::var("BRIDGEVM_VIRTIO_GPU_TRACE_JSONL")
                        .ok()
                        .and_then(|p| std::path::Path::new(&p).parent().map(PathBuf::from))
                    {
                        let _ = self
                            .three_d
                            .scanout_iosurface_dump(&dir.join("iosurface-gpu.bin"));
                        let mut cpu_dump = Vec::with_capacity(8 + scratch.len());
                        cpu_dump.extend_from_slice(&readback_width.to_le_bytes());
                        cpu_dump.extend_from_slice(&readback_height.to_le_bytes());
                        cpu_dump.extend_from_slice(scratch);
                        let _ = std::fs::write(dir.join("iosurface-cpu.bin"), &cpu_dump);
                    }
                }
                self.record_trace_fields("scanout_iosurface_verify", |fields| {
                    let _ = write!(
                        fields,
                        ",\"matched\":{matched},\"matched_flip\":{matched_flip},\"matched_swap\":{matched_swap},\"matched_flip_swap\":{matched_flip_swap},\"cpu\":{cpu_checksum},\"gpu\":{gpu_checksum}"
                    );
                });
            }
        }
        if swap_readback {
            std::mem::swap(&mut self.scanout, &mut self.scanout_readback_scratch);
        }
        if readback_ok {
            self.missed_3d_damage = None;
            self.last_3d_scanout_readback = Some(Instant::now());
            self.scanout_readback_count = self.scanout_readback_count.saturating_add(1);
            let bytes = u64::from(readback_width)
                .saturating_mul(u64::from(readback_height))
                .saturating_mul(4);
            self.scanout_readback_bytes = self.scanout_readback_bytes.saturating_add(bytes);
            let count = self.scanout_readback_count;
            let width = readback_width;
            let height = readback_height;
            let deferred_flag = u8::from(deferred);
            self.record_trace_fields("scanout_readback", |fields| {
                let _ = write!(
                    fields,
                    ",\"resource_id\":{resource_id},\"width\":{width},\"height\":{height},\"bytes\":{bytes},\"duration_ns\":{duration_ns},\"transfer_ns\":{transfer_ns},\"composite_ns\":{composite_ns},\"deferred\":{deferred_flag},\"count\":{count}"
                );
            });
        } else {
            let flush_count = self.scanout_3d_flush_count;
            if flush_count <= 8 {
                self.record_trace_fields("scanout_readback_failed", |fields| {
                    let _ = write!(
                        fields,
                        ",\"resource_id\":{resource_id},\"width\":{readback_width},\"height\":{readback_height},\"count\":{flush_count}"
                    );
                });
            }
            if present.readback_ok == Some(false) && !self.scanout_iosurface {
                self.failed_cpu_readback(rect);
                return ScanoutReadbackOutcome::NoFrame;
            }
        }
        ScanoutReadbackOutcome::Done
    }
}
