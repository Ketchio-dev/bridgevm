//! Scanout binding and flush: SET_SCANOUT, blob scanout, RESOURCE_FLUSH, framebuffer publish.

use super::fb_sink_write::clip_to_frame;
use super::unlocked_copy::{CopyWork, FlushSource};
use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::ramfb::DRM_FORMAT_XRGB8888;
use crate::virtio_gpu_3d::VIRTIO_GPU_BLOB_MEM_GUEST;
use crate::virtio_gpu_3d::VIRTIO_GPU_BLOB_MEM_HOST3D;

mod resize;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct VirtioGpuScanout<'a> {
    pub bytes: &'a [u8],
    pub width: u32,
    pub height: u32,
    pub stride: u32,
    pub fourcc: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct BlobScanout {
    pub(crate) resource_id: u32,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) format: u32,
    pub(crate) stride: u32,
    pub(crate) offset: u32,
    pub(crate) mapping: Option<BlobScanoutMapping>,
    /// Flushed since it was bound, so it is what the display shows.
    pub(crate) flushed: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct BlobScanoutMapping {
    pub(crate) ptr: *const u8,
    pub(crate) len: usize,
}

unsafe impl Send for BlobScanoutMapping {}

pub(crate) fn blob_surface_footprint(
    width: u32,
    height: u32,
    stride: u32,
    offset: u32,
) -> Option<u64> {
    u64::from(offset)
        .checked_add(u64::from(height.saturating_sub(1)).checked_mul(u64::from(stride))?)?
        .checked_add(u64::from(width).checked_mul(4)?)
}

pub(crate) fn scanout_len(width: u32, height: u32) -> usize {
    u64::from(width)
        .checked_mul(u64::from(height))
        .and_then(|pixels| pixels.checked_mul(4))
        .and_then(|bytes| usize::try_from(bytes).ok())
        .expect("virtio-gpu scanout size overflow")
}

/// The mapping of `blob`, which SET_SCANOUT_BLOB checked holds the whole frame.
fn host_blob_pixels(blob: &BlobScanout) -> Option<&[u8]> {
    // SAFETY: the mapping stays valid while it is in `scanout_mappings`; a
    // device reset waits for an unlocked copy's read (unlocked_copy.rs).
    blob.mapping
        .map(|mapping| unsafe { std::slice::from_raw_parts(mapping.ptr, mapping.len) })
}

/// Copy `rect`, within the mapped `blob`, into an XRGB8888 `frame` of its size.
fn copy_host_blob_rect(blob: &BlobScanout, frame: &mut [u8], rect: Rect) {
    let Some(pixels) = host_blob_pixels(blob) else {
        return;
    };
    let row_bytes = rect.width as usize * 4;
    for y in rect.y as usize..(rect.y + rect.height) as usize {
        let x = rect.x as usize * 4;
        let from = blob.offset as usize + y * blob.stride as usize + x;
        let to = y * blob.width as usize * 4 + x;
        convert_row_to_xrgb(
            &pixels[from..from + row_bytes],
            &mut frame[to..to + row_bytes],
            blob.format,
        );
    }
}

/// Publish `changed` of the mapped `blob` into the display file. Windows flushes
/// the whole screen whatever it drew, so only the rows that differ are written.
/// Returns what was written: the file can need the whole frame (its newest
/// frame is another writer's).
pub(crate) fn write_blob_flush(sink: &mut FbSink, blob: &BlobScanout, changed: Rect) -> Rect {
    let (width, height) = (blob.width, blob.height);
    let fill = |frame: &mut [u8], region| copy_host_blob_rect(blob, frame, region);
    let shows = |frame_row: &[u8], y| {
        let at = blob.offset as usize + y as usize * blob.stride as usize;
        host_blob_pixels(blob).is_some_and(|pixels| {
            row_shows(&pixels[at..at + frame_row.len()], frame_row, blob.format)
        })
    };
    let stride = width * 4;
    let fourcc = DRM_FORMAT_XRGB8888;
    sink.write_damage_with(width, height, stride, fourcc, changed, shows, fill)
        .unwrap_or(changed)
}

impl VirtioGpu {
    /// The bound scanout's pixels. While a 2D flush copies without the lock
    /// (unlocked_copy.rs) `bytes` is empty; readers check its length. A blob
    /// flush copying meanwhile reaches `bytes` after its finish.
    pub fn scanout(&mut self) -> Option<VirtioGpuScanout<'_>> {
        self.sync_scanout_lag();
        self.scanout_bound().then_some(VirtioGpuScanout {
            bytes: &self.scanout,
            width: self.width,
            height: self.height,
            stride: self.width * 4,
            fourcc: DRM_FORMAT_XRGB8888,
        })
    }

    /// Whether a scanout is bound, without bringing its pixels up to date.
    pub fn scanout_bound(&self) -> bool {
        self.scanout_resource.is_some() || self.blob_scanout.is_some()
    }

    /// Copy what direct blob flushes published since the last read into `scanout`.
    pub(crate) fn sync_scanout_lag(&mut self) {
        let Some(lag) = self.scanout_lag.take() else {
            return;
        };
        debug_assert!(self.blob_scanout.is_some(), "lag outlived its blob");
        if let Some(blob) = self.blob_scanout.as_ref() {
            copy_host_blob_rect(blob, &mut self.scanout, lag);
        }
    }

    pub(crate) fn set_scanout(&mut self, request: &[u8]) -> Result<(), u32> {
        let rect = read_rect(request, 24).unwrap_or(Rect {
            x: 0,
            y: 0,
            width: 0,
            height: 0,
        });
        let scanout_id = read_le_u32(request, 40).unwrap_or(u32::MAX);
        let resource_id = read_le_u32(request, 44).unwrap_or(0);
        if scanout_id != 0 {
            return Ok(());
        }
        if resource_id == 0 {
            self.discard_scanout_readback();
            self.scanout_resource = None;
            self.unbind_blob_scanout();
        } else {
            let size = match self.resources.get(&resource_id) {
                Some(resource) => Some((resource.width, resource.height)),
                None => self
                    .three_d
                    .scanout_3d_info(resource_id)
                    .filter(|info| format_supported(info.format))
                    .map(|info| (info.width, info.height)),
            };
            if !size.is_some_and(|(width, height)| resize::shows_mode(rect, width, height)) {
                return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
            }
            self.unbind_blob_scanout();
            let geometry = (self.width, self.height);
            self.adopt_scanout_size(rect.width, rect.height);
            // Reasserting the same CPU scanout must not cancel in-flight damage:
            // the next flush may cover a completely different part of the frame.
            let same_cpu_display = geometry == (self.width, self.height);
            let same_cpu_view = same_cpu_display && self.last_set_scanout_rect == Some(rect);
            if !same_cpu_view || self.scanout_resource != Some(resource_id) {
                // Damage is relative to the guest's previous flip. A drain can
                // discard its outstanding work before the new flush arrives,
                // and a new size starts from an empty frame.
                self.missed_3d_damage = if geometry != (self.width, self.height) {
                    Some(rect)
                } else if same_cpu_display
                    && self.three_d.is_3d_resource(resource_id)
                    && self.three_d.local_3d_backing(resource_id).is_none()
                {
                    self.rebind_cpu_damage(resource_id, rect)
                } else {
                    None
                };
                self.discard_scanout_readback();
            }
            self.last_set_scanout_rect = Some(rect);
            self.scanout_resource = Some(resource_id);
        }
        Ok(())
    }

    pub(crate) fn set_scanout_blob(&mut self, request: &[u8]) -> Result<(), u32> {
        if request.len() < SET_SCANOUT_BLOB_LEN {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }
        let scanout_id = read_le_u32(request, 40).unwrap_or(u32::MAX);
        let resource_id = read_le_u32(request, 44).unwrap_or(0);
        if scanout_id != 0 {
            return Ok(());
        }
        if resource_id == 0 {
            self.unbind_blob_scanout();
            self.scanout_resource = None;
            return Ok(());
        }

        let width = read_le_u32(request, 48).unwrap_or(0);
        let height = read_le_u32(request, 52).unwrap_or(0);
        let format = read_le_u32(request, 56).unwrap_or(0);
        let stride = read_le_u32(request, 64).unwrap_or(0);
        let offset = read_le_u32(request, 80).unwrap_or(0);
        if !resize::shows_mode(full_rect(width, height), width, height)
            || !blob_format_supported(format)
            || stride < width.saturating_mul(4)
        {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }

        let Some(info) = self.three_d.blob_resources.get(&resource_id) else {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        };
        let blob_mem = info.blob_mem;
        let blob_size = info.size;
        if blob_mem != VIRTIO_GPU_BLOB_MEM_GUEST && blob_mem != VIRTIO_GPU_BLOB_MEM_HOST3D {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }
        let Some(footprint) = blob_surface_footprint(width, height, stride, offset) else {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        };
        if footprint > blob_size {
            return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
        }

        self.discard_scanout_readback();
        let mapping = if blob_mem == VIRTIO_GPU_BLOB_MEM_HOST3D {
            let mapping = self
                .scanout_mapping(resource_id)
                .filter(|mapping| mapping.len as u64 >= footprint);
            if mapping.is_none() {
                self.unbind_blob_scanout();
                return Err(VIRTIO_GPU_RESP_ERR_UNSPEC);
            }
            mapping
        } else {
            None
        };
        if mapping.is_none() {
            self.sync_scanout_lag();
        }
        self.adopt_scanout_size(width, height);
        if let Some(lag) = &mut self.scanout_lag {
            // `scanout` lags the previous blob, whose pixels this one's replace.
            *lag = full_rect(width, height);
        }
        // A flip keeps the previous blob mapped (scanout_mappings).
        let previous = self.blob_scanout.take();
        self.scanout_resource = None;
        let blob = BlobScanout {
            resource_id,
            width,
            height,
            format,
            stride,
            offset,
            mapping,
            flushed: false,
        };
        // The guest says what changed since the frame it showed before. Only a
        // flip from such a frame in the same layout has one; else show it all.
        let layout = |blob: &BlobScanout| (blob.width, blob.height, blob.format);
        if !previous.is_some_and(|old| old.flushed && layout(&old) == layout(&blob)) {
            self.invalidate_fb_damage_base();
        }
        self.blob_scanout = Some(blob);
        Ok(())
    }

    /// The host mapping of HOST3D blob `resource_id`, mapped on first use.
    fn scanout_mapping(&mut self, resource_id: u32) -> Option<BlobScanoutMapping> {
        if let Some(mapping) = self.scanout_mappings.get(&resource_id) {
            return Some(*mapping);
        }
        let mapped = self.three_d.scanout_map_blob(resource_id)?;
        if mapped.host_ptr.is_null() {
            self.three_d.scanout_unmap_blob(resource_id);
            return None;
        }
        let mapping = BlobScanoutMapping {
            ptr: mapped.host_ptr,
            len: mapped.size,
        };
        self.scanout_mappings.insert(resource_id, mapping);
        Some(mapping)
    }

    /// Publish a flush of a HOST3D blob straight from its mapping to the display
    /// file: only the flushed rect, with its damage. `scanout` catches up when
    /// something reads it.
    fn start_blob_flush(&mut self, blob: BlobScanout, rect: Rect, mem: &dyn GuestMemoryMut) {
        let work = CopyWork::BlobFlush {
            blob,
            fb_sink: self.fb_sink.take(),
        };
        self.start_copy(clip_to_frame(rect, blob.width, blob.height), work, mem);
    }

    /// `changed` reached the display file but not `scanout` yet.
    pub(crate) fn lag_scanout(&mut self, changed: Rect) {
        self.scanout_lag = match self.scanout_lag {
            Some(lag) => Some(union_rect(lag, changed)),
            None => (changed.width > 0 && changed.height > 0).then_some(changed),
        };
    }

    pub(crate) fn resource_flush(
        &mut self,
        mem: &dyn GuestMemoryMut,
        request: &[u8],
    ) -> Result<(), u32> {
        let rect = read_rect(request, 24).unwrap_or(Rect {
            x: 0,
            y: 0,
            width: 0,
            height: 0,
        });
        let resource_id = read_le_u32(request, 40).unwrap_or(0);
        if self.scanout_resource == Some(resource_id) {
            let view = self.last_set_scanout_rect;
            if let Some(resource) = self.resources.remove(&resource_id) {
                // A restored scanout has no view.
                let view = view.unwrap_or(full_rect(self.width, self.height));
                self.start_flush(
                    FlushSource::Resource(resource_id, resource),
                    view,
                    rect,
                    mem,
                );
            } else if let Some((info, view)) = self.three_d.scanout_3d_info(resource_id).zip(view) {
                self.scanout_3d_flush_count = self.scanout_3d_flush_count.saturating_add(1);
                if let Some(backing) = self.three_d.local_3d_backing.get(&resource_id) {
                    let surface = GuestSurface {
                        backing: backing.clone(),
                        format: info.format,
                        stride: info.width * 4,
                        offset: 0,
                    };
                    self.start_flush(FlushSource::Guest(surface), view, rect, mem);
                } else {
                    self.defer_3d_scanout(resource_id, rect);
                }
            }
        } else if let Some(blob) = self
            .blob_scanout
            .as_mut()
            .filter(|blob| blob.resource_id == resource_id)
        {
            blob.flushed = true;
            let blob = *blob;
            if blob.mapping.is_some() {
                self.start_blob_flush(blob, rect, mem);
            } else if let Some(info) = self.three_d.blob_resources.get(&resource_id) {
                let surface = GuestSurface {
                    backing: info.backing.clone(),
                    format: blob.format,
                    stride: blob.stride,
                    offset: blob.offset,
                };
                let view = full_rect(blob.width, blob.height);
                self.start_flush(FlushSource::Guest(surface), view, rect, mem);
            }
        }
        // Else not on screen: a flush after the guest flipped away. The bound
        // buffer may not be drawn yet; its own flush publishes it.
        Ok(())
    }

    /// The scanout stops being a blob: bring `scanout` up to date, then
    /// release every blob mapping kept for flips.
    pub(crate) fn unbind_blob_scanout(&mut self) {
        self.sync_scanout_lag();
        self.blob_scanout = None;
        for resource_id in std::mem::take(&mut self.scanout_mappings).into_keys() {
            self.three_d.scanout_unmap_blob(resource_id);
        }
    }

    /// `resource_id` is going away (unref, or its context is destroyed).
    pub(crate) fn release_scanout_blob(&mut self, resource_id: u32) {
        if self
            .blob_scanout
            .as_ref()
            .is_some_and(|scanout| scanout.resource_id == resource_id)
        {
            self.unbind_blob_scanout();
        } else if self.scanout_mappings.remove(&resource_id).is_some() {
            self.three_d.scanout_unmap_blob(resource_id);
        }
    }
}

pub(super) fn full_rect(width: u32, height: u32) -> Rect {
    Rect {
        x: 0,
        y: 0,
        width,
        height,
    }
}
