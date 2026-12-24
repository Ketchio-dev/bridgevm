//! Showing a 3D scanout whose pixels live in the renderer: a flush only notes
//! its damage, and the queue thread reads the scanout back into the frame, one
//! read at a time and no faster than the readback interval.

use super::*;
use crate::virtio_gpu_3d::{ScanoutRead, ScanoutSource};
use std::sync::mpsc::TryRecvError;
use std::time::{Duration, Instant};

/// The read the renderer is working on.
#[derive(Debug)]
pub(crate) struct ScanoutReadback {
    read: ScanoutRead,
    resource_id: u32,
    source: ScanoutSource,
    /// In resource coordinates, within `source`.
    damage: Rect,
    /// The scanout changed since: the pixels are not for this frame.
    stale: bool,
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

/// The renderer reads a resource back in its own byte order; the scanout is
/// blue first. The other formats a 3D scanout can have already are.
fn readback_to_blue_first(pixels: &mut [u8], format: u32) {
    if matches!(format, FORMAT_A8R8G8B8_UNORM | FORMAT_X8R8G8B8_UNORM) {
        for pixel in pixels.chunks_exact_mut(4) {
            pixel.reverse();
        }
    }
}

impl VirtioGpu {
    pub fn set_3d_scanout_readback_interval(&mut self, interval: Duration) {
        self.scanout_readback_interval = interval;
        self.last_3d_scanout_readback = None;
    }

    /// The scanout changed: a read still running is of the frame before.
    pub(crate) fn discard_scanout_readback(&mut self) {
        if let Some(readback) = &mut self.scanout_readback {
            readback.stale = true;
        }
    }

    pub(super) fn rebind_cpu_damage(&self, resource_id: u32, view: Rect) -> Option<Rect> {
        let bound = self.scanout_resource?;
        let old = self.last_set_scanout_rect?;
        let cancelled = self
            .scanout_readback
            .as_ref()
            .filter(|read| !read.stale && read.resource_id == bound)
            .map(|read| read.damage);
        if bound == resource_id {
            // The new view rejects the old pixels, not their damage.
            // An undispatched flush is still pending and clips at dispatch.
            let missed = cancelled.or(self.missed_3d_damage)?;
            return clip_to_view(missed, view);
        }
        // On a page flip the replacement image covers the previous frame.
        let pending = matches!(self.pending_3d_scanout, Some((id, r))
            if id == bound && clip_to_view(r, view).is_some());
        (old == view && (pending || cancelled.is_some() || self.missed_3d_damage.is_some()))
            .then_some(view)
    }

    /// A flush of the bound `resource_id`: the read follows on the queue thread,
    /// so the flush answers without waiting for the renderer.
    pub(crate) fn defer_3d_scanout(&mut self, resource_id: u32, rect: Rect) {
        let Some(view) = self.last_set_scanout_rect else {
            return;
        };
        // Clip before union: two off-view flushes can bound a visible region.
        let Some(rect) = clip_to_view(rect, view) else {
            return;
        };
        let rect = match self.pending_3d_scanout {
            // A same-resource rebind may have moved or shrunk the view.
            Some((id, pending)) if id == resource_id => {
                clip_to_view(pending, view).map_or(rect, |pending| union_rect(pending, rect))
            }
            // Another resource's frame is superseded, not unioned.
            _ => rect,
        };
        self.pending_3d_scanout = Some((resource_id, rect));
    }

    /// Show a finished read and start the one waiting. Runs on the queue thread,
    /// even when the guest is asleep: the renderer wakes it when a read is
    /// done, so only the interval needs a timer, whose deadline this returns.
    pub(crate) fn service_scanout_readback(&mut self) -> Option<Instant> {
        self.collect_scanout_readback();
        if self.scanout_readback.is_some() {
            return None;
        }
        let (resource_id, damage) = self.pending_3d_scanout?;
        if self.scanout_resource == Some(resource_id) {
            let due = self
                .last_3d_scanout_readback
                .and_then(|last| last.checked_add(self.scanout_readback_interval));
            if due.is_some_and(|due| due > Instant::now()) {
                return due;
            }
            self.start_scanout_readback(resource_id, damage);
            // A renderer without a thread of its own has answered already.
            self.collect_scanout_readback();
        }
        self.pending_3d_scanout = None;
        None
    }

    fn start_scanout_readback(&mut self, resource_id: u32, damage: Rect) {
        let Some(view) = self.last_set_scanout_rect else {
            return;
        };
        // Only a visible flush can trigger recovery of what a failed or
        // cancelled read left out.
        let Some(damage) = clip_to_view(damage, view) else {
            return;
        };
        let damage = self
            .missed_3d_damage
            .map_or(damage, |missed| union_rect(missed, damage));
        let source = ScanoutSource {
            x: view.x,
            y: view.y,
            width: view.width,
            height: view.height,
        };
        let mut pixels = std::mem::take(&mut self.scanout_readback_scratch);
        pixels.resize(scanout_len(view.width, view.height), 0);
        let read = self.three_d.start_scanout_read(resource_id, source, pixels);
        self.scanout_readback = read.map(|read| ScanoutReadback {
            read,
            resource_id,
            source,
            damage,
            stale: false,
        });
    }

    fn collect_scanout_readback(&mut self) {
        let Some(readback) = self.scanout_readback.take() else {
            return;
        };
        let (ok, mut pixels) = match readback.read.answer() {
            Ok(answer) => answer,
            Err(TryRecvError::Empty) => {
                self.scanout_readback = Some(readback);
                return;
            }
            Err(TryRecvError::Disconnected) => return,
        };
        if !readback.stale && self.scanout_resource == Some(readback.resource_id) {
            if ok {
                self.show_scanout_readback(&readback, &mut pixels);
            } else {
                // Missed pixels, not pending work: only a guest flush should
                // cause another read.
                self.missed_3d_damage = Some(readback.damage);
            }
        }
        self.scanout_readback_scratch = pixels;
    }

    fn show_scanout_readback(&mut self, readback: &ScanoutReadback, pixels: &mut Vec<u8>) {
        let Some(info) = self.three_d.scanout_3d_info(readback.resource_id) else {
            return;
        };
        readback_to_blue_first(pixels, info.format);
        let damage = Rect {
            x: readback.damage.x - readback.source.x,
            y: readback.damage.y - readback.source.y,
            ..readback.damage
        };
        if damage == full_rect(self.width, self.height) {
            std::mem::swap(&mut self.scanout, pixels);
        } else {
            let row_bytes = damage.width as usize * 4;
            for y in damage.y..damage.y + damage.height {
                let at = (y as usize * self.width as usize + damage.x as usize) * 4;
                self.scanout[at..at + row_bytes].copy_from_slice(&pixels[at..at + row_bytes]);
            }
        }
        self.missed_3d_damage = None;
        self.last_3d_scanout_readback = Some(Instant::now());
        self.publish_scanout_fb_damage(damage);
    }
}
