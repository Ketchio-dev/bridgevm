//! The display takes the size of the scanout the guest binds.

use super::*;
use crate::virtio_gpu::display::MAX_SCANOUT_DIMENSION;

/// Whether `rect` is a mode the display can take from a `width` x `height`
/// resource.
pub(super) fn shows_mode(rect: Rect, width: u32, height: u32) -> bool {
    let fits = |start: u32, size: u32, end: u32| {
        (1..=MAX_SCANOUT_DIMENSION).contains(&size)
            && start.checked_add(size).is_some_and(|last| last <= end)
    };
    fits(rect.x, rect.width, width) && fits(rect.y, rect.height, height)
}

impl VirtioGpu {
    /// The guest binds a scanout of this size: a mode the host asked for, or one
    /// it picked itself (Settings, a full-screen game, the mode Windows starts in).
    pub(super) fn adopt_scanout_size(&mut self, width: u32, height: u32) {
        if width == self.width && height == self.height {
            return;
        }
        self.width = width;
        self.height = height;
        // A new buffer, not `clear` + `resize`: those wrote every byte of the
        // grown buffer under the platform lock, 1.4-1.5 ms at 3456x2234
        // (SET_SCANOUT in the virtio-gpu trace). `vec![0; n]` is calloc, whose
        // fresh pages are zeroed as the next flush, unlocked, first writes them.
        self.scanout = vec![0; scanout_len(width, height)];
        self.scanout_lag = None;
        self.invalidate_fb_damage_base();
    }
}
