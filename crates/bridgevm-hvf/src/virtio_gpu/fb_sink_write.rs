//! Framebuffer mmap allocation and full or damaged-row publication.

use super::{FbShared, FbSink, Rect, Wrote};
use std::fs::OpenOptions;
use std::os::unix::io::AsRawFd;
use std::sync::atomic::Ordering;
use std::sync::Arc;
use std::time::{Duration, Instant};

const HEADER_LEN: usize = 64;
const PIXEL_BYTES: usize = 4;

impl FbSink {
    pub(crate) fn write(
        &mut self,
        width: u32,
        height: u32,
        stride: u32,
        fourcc: u32,
        bytes: &[u8],
    ) {
        let hold = Duration::ZERO;
        if let Err(err) = self.write_inner(width, height, stride, fourcc, bytes, None, hold) {
            eprintln!("virtio-gpu fb export failed: {err}");
        }
    }

    pub(crate) fn write_damage(
        &mut self,
        width: u32,
        height: u32,
        stride: u32,
        fourcc: u32,
        bytes: &[u8],
        damage: Rect,
    ) {
        let hold = Duration::ZERO;
        if let Err(err) = self.write_inner(width, height, stride, fourcc, bytes, Some(damage), hold)
        {
            eprintln!("virtio-gpu fb export failed: {err}");
        }
    }

    /// Publish `damage` with `fill` writing the pixels straight into the file:
    /// `fill(frame, rect)` writes `rect` of the `stride`-pitched frame. `rect`
    /// is `damage` clipped to the frame when the file's newest frame is this
    /// writer's with the same layout, else the whole frame. Rows of a clipped
    /// `rect` that the file already shows (`shows(row, y)`) are dropped from its
    /// top and, 16 at a time, its bottom; with none left the newest frame stays the newest and
    /// nothing is published. Returns that `rect` (empty: nothing changed), or
    /// `None` when the frame was not taken.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn write_damage_with(
        &mut self,
        width: u32,
        height: u32,
        stride: u32,
        fourcc: u32,
        damage: Rect,
        shows: impl FnMut(&[u8], u32) -> bool,
        fill: impl FnOnce(&mut [u8], Rect),
    ) -> Option<Rect> {
        let mut written = None;
        let fill = |frame: &mut [u8], rect: Rect| {
            written = Some(rect);
            fill(frame, rect);
        };
        let result = self.write_frame(
            width,
            height,
            stride,
            fourcc,
            Some(damage),
            Duration::ZERO,
            Some(shows),
            fill,
        );
        match result {
            Ok(Wrote::Frame) => Some(written.unwrap_or_else(empty_rect)),
            Ok(_) => None,
            Err(err) => {
                eprintln!("virtio-gpu fb export failed: {err}");
                None
            }
        }
    }

    /// Publish one frame under the lock every writer of the file shares,
    /// unless another writer published the file's newest frame less than
    /// `hold` ago: that check and the write are one step under the lock, so no
    /// frame lands between them. Damage is applied only on top of this
    /// writer's own previous frame; after another writer's frame the whole
    /// frame is copied. `Err`: the file could not be created, sized or mapped.
    /// Logging is the caller's choice.
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn write_inner(
        &mut self,
        width: u32,
        height: u32,
        stride: u32,
        fourcc: u32,
        bytes: &[u8],
        damage: Option<Rect>,
        hold: Duration,
    ) -> std::io::Result<Wrote> {
        let Some(frame_len) = (height as usize).checked_mul(stride as usize) else {
            return Ok(Wrote::Invalid);
        };
        if bytes.len() < frame_len {
            return Ok(Wrote::Invalid);
        }
        let copy = |frame: &mut [u8], rect: Rect| {
            if rect == full_frame(width, height) {
                frame.copy_from_slice(&bytes[..frame_len]);
                return;
            }
            let row_len = rect.width as usize * PIXEL_BYTES;
            for y in rect.y..rect.y + rect.height {
                let offset = y as usize * stride as usize + rect.x as usize * PIXEL_BYTES;
                frame[offset..offset + row_len].copy_from_slice(&bytes[offset..offset + row_len]);
            }
        };
        let shows = None::<fn(&[u8], u32) -> bool>;
        self.write_frame(width, height, stride, fourcc, damage, hold, shows, copy)
    }

    /// `write_inner` with the pixels written by `fill` (see `write_damage_with`).
    #[allow(clippy::too_many_arguments)]
    fn write_frame(
        &mut self,
        width: u32,
        height: u32,
        stride: u32,
        fourcc: u32,
        damage: Option<Rect>,
        hold: Duration,
        shows: Option<impl FnMut(&[u8], u32) -> bool>,
        fill: impl FnOnce(&mut [u8], Rect),
    ) -> std::io::Result<Wrote> {
        let Some(frame_len) = (height as usize).checked_mul(stride as usize) else {
            return Ok(Wrote::Invalid);
        };
        let Some(needed) = HEADER_LEN.checked_add(frame_len) else {
            return Ok(Wrote::Invalid);
        };
        let shared = Arc::clone(&self.shared);
        let mut shared = FbShared::lock(&shared);
        let ours = shared.is_newest(self.writer);
        if !ours && shared.newest.is_some_and(|(_, at)| at.elapsed() < hold) {
            return Ok(Wrote::Held);
        }
        let new_mapping = self.ensure_mapping(needed, &mut shared)?;
        let can_apply_damage = self.damage_base_valid
            && ours
            && !new_mapping
            && self.layout_matches(width, height, stride, fourcc);
        let mut changed = match damage.filter(|_| can_apply_damage) {
            Some(rect) => clip_to_frame(rect, width, height),
            None => full_frame(width, height),
        };
        if let Some(mut shows) = shows.filter(|_| can_apply_damage) {
            // SAFETY: as for `fill` below; only this process writes the pixels,
            // under the shared lock.
            let frame = unsafe { std::slice::from_raw_parts(self.map.add(HEADER_LEN), frame_len) };
            let shows =
                |y: u32| shows(&frame[y as usize * stride as usize..][..stride as usize], y);
            changed = super::compositor::trim_rows(changed, shows);
            if changed.height == 0 {
                shared.newest = Some((self.writer, Instant::now()));
                crate::display_fb::activity::note_frame();
                return Ok(Wrote::Frame);
            }
        }
        self.begin_frame(&mut shared.seq, width, height, stride, fourcc);
        if changed.width > 0 && changed.height > 0 {
            // SAFETY: the mapping holds the header and `frame_len` pixel bytes.
            let frame =
                unsafe { std::slice::from_raw_parts_mut(self.map.add(HEADER_LEN), frame_len) };
            fill(frame, changed);
        }
        self.stamp_damage(shared.seq, changed);
        if !ours {
            self.set_frame_request_marker(self.accepts_frame_requests);
        }
        self.finish_frame(&mut shared.seq);
        // Signal a completed frame. Even frequent flushes can leave the
        // sequence unchanged long enough for a background window to rest.
        #[cfg(target_os = "macos")]
        self.wake_display();
        self.damage_base_valid = true;
        shared.newest = Some((self.writer, Instant::now()));
        crate::display_fb::activity::note_frame();
        Ok(Wrote::Frame)
    }

    fn ensure_mapping(&mut self, needed: usize, shared: &mut FbShared) -> std::io::Result<bool> {
        if !self.map.is_null() && self.capacity >= needed {
            return Ok(false);
        }
        let mut opened = None;
        let file = if let Some(file) = &shared.file {
            file
        } else {
            if let Some(parent) = self
                .path
                .parent()
                .filter(|path| !path.as_os_str().is_empty())
            {
                std::fs::create_dir_all(parent)?;
            }
            opened.insert(
                OpenOptions::new()
                    .read(true)
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .open(&self.path)?,
            )
        };
        // Never shrink: a reader mapping the old length faults past EOF.
        let existing = file.metadata()?.len();
        if existing < needed as u64 {
            file.set_len(needed as u64)?;
        }
        let map = unsafe {
            libc::mmap(
                std::ptr::null_mut(),
                needed,
                libc::PROT_READ | libc::PROT_WRITE,
                libc::MAP_SHARED,
                file.as_raw_fd(),
                0,
            )
        };
        if map == libc::MAP_FAILED {
            return Err(std::io::Error::last_os_error());
        }
        // A failed first attempt must let both writers reopen the path on retry.
        if opened.is_some() {
            shared.file = opened;
        }
        // Keep the last frame's mapping on failure so its owner can still clear the marker.
        self.reset_mapping();
        self.map = map.cast();
        self.map_len = needed;
        self.capacity = needed;
        // Continue an earlier writer's sequence so the reader never skips our first frame.
        if shared.seq == 0
            && existing >= HEADER_LEN as u64
            && unsafe { read_u32(self.map, 0) } == 0x4256_4642
        {
            shared.seq = self.sequence().load(Ordering::Acquire) & !1;
        }
        Ok(true)
    }

    pub(super) fn reset_mapping(&mut self) {
        if !self.map.is_null() {
            unsafe { libc::munmap(self.map.cast(), self.map_len) };
        }
        self.map = std::ptr::null_mut();
        self.map_len = 0;
        self.capacity = 0;
    }

    fn layout_matches(&self, width: u32, height: u32, stride: u32, fourcc: u32) -> bool {
        unsafe {
            read_u32(self.map, 0) == 0x4256_4642
                && read_u32(self.map, 4) == 1
                && read_u32(self.map, 8) == width
                && read_u32(self.map, 12) == height
                && read_u32(self.map, 16) == stride
                && read_u32(self.map, 20) == fourcc
        }
    }

    fn begin_frame(&mut self, seq: &mut u64, width: u32, height: u32, stride: u32, fourcc: u32) {
        *seq = seq.wrapping_add(1);
        self.sequence().store(*seq, Ordering::Release);
        std::sync::atomic::fence(Ordering::Release);
        let mut header = [0u8; 24];
        for (slot, value) in
            header
                .chunks_exact_mut(4)
                .zip([0x4256_4642u32, 1, width, height, stride, fourcc])
        {
            slot.copy_from_slice(&value.to_le_bytes());
        }
        unsafe {
            std::ptr::copy_nonoverlapping(header.as_ptr(), self.map, header.len());
        }
    }

    #[cfg(target_os = "macos")]
    pub(super) fn wake_display(&self) {
        if self.map.is_null() {
            return;
        }
        use std::sync::OnceLock;
        // <os/os_sync_wait_on_address.h> on macOS 14.4+. Older tools keep polling.
        type Wake = unsafe extern "C" fn(*const u64, usize, u32) -> i32;
        static WAKE: OnceLock<Option<Wake>> = OnceLock::new();
        let wake = WAKE.get_or_init(|| {
            // SAFETY: The public symbol has the C signature declared above.
            unsafe {
                let addr = libc::dlsym(libc::RTLD_DEFAULT, c"os_sync_wake_by_address_all".as_ptr());
                (!addr.is_null()).then(|| std::mem::transmute::<*mut libc::c_void, Wake>(addr))
            }
        });
        if let Some(wake) = wake {
            // SAFETY: The aligned sequence word is mapped for the lifetime of this sink.
            const SHARED: u32 = 1;
            unsafe { wake(self.sequence().as_ptr(), 8, SHARED) };
        }
    }

    fn finish_frame(&mut self, seq: &mut u64) {
        self.stamp_publish_time();
        std::sync::atomic::fence(Ordering::Release);
        *seq = seq.wrapping_add(1);
        self.sequence().store(*seq, Ordering::Release);
    }
}

fn full_frame(width: u32, height: u32) -> Rect {
    Rect {
        x: 0,
        y: 0,
        width,
        height,
    }
}

fn empty_rect() -> Rect {
    Rect {
        x: 0,
        y: 0,
        width: 0,
        height: 0,
    }
}

/// `rect` clipped to a `width` x `height` frame; empty (0x0 at the origin) when nothing is left.
pub(crate) fn clip_to_frame(rect: Rect, width: u32, height: u32) -> Rect {
    let x0 = rect.x.min(width);
    let x1 = rect.x.saturating_add(rect.width).min(width);
    let y0 = rect.y.min(height);
    let y1 = rect.y.saturating_add(rect.height).min(height);
    if x1 <= x0 || y1 <= y0 {
        return empty_rect();
    }
    Rect {
        x: x0,
        y: y0,
        width: x1 - x0,
        height: y1 - y0,
    }
}

unsafe fn read_u32(base: *mut u8, offset: usize) -> u32 {
    unsafe { u32::from_le(std::ptr::read_unaligned(base.add(offset).cast::<u32>())) }
}

#[cfg(test)]
#[path = "fb_sink_write_tests.rs"]
mod tests;
