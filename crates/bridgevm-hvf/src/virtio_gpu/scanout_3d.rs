//! 3D scanout presentation: renderer readback pacing and deferred flushes.

use super::scanout_readback::{full_frame_readback, readback_to_blue_first};
use super::*;
use crate::virtio_gpu_3d::ScanoutSource;
use std::fmt::Write as _;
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

    // SET_SCANOUT validated the view against the resource.
    pub(super) fn readback_source(&self, width: u32, height: u32) -> ScanoutSource {
        match self.last_set_scanout_rect {
            Some(view) if view.x != 0 || view.y != 0 => {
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
            Some(view) => clip_to_view(rect, self.visible_view(view)),
            _ => Some(rect),
        }
    }

    pub(super) fn readback_damage(&self, rect: Rect) -> Option<Rect> {
        // Only a visible flush can trigger recovery. A cancelled read from
        // a previous view contributes just its still-visible damage.
        let visible = self.visible_cpu_damage(rect)?;
        match self.missed_3d_damage {
            Some(missed) => Some(union_rect(missed, visible)),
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
        if !self.scanout_async_present {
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
        // The readback is the display. Keep the latest damage here
        // until it can actually be copied: a worker completion restarts the pacing interval,
        // so promoting a queued replacement immediately would dispatch it with no output.
        if self.scanout_async_present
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
        match self.try_3d_scanout_readback(resource_id, rect, true) {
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
            Some(&mut self.scanout_readback_scratch),
        );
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
            if present.readback_ok == Some(false) {
                self.failed_cpu_readback(rect);
                return ScanoutReadbackOutcome::NoFrame;
            }
        }
        ScanoutReadbackOutcome::Done
    }
}
