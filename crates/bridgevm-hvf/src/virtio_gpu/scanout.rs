//! Scanout binding and flush: SET_SCANOUT, blob scanout, RESOURCE_FLUSH, framebuffer publish.

use super::compositor_2d::composite_resource_to_scanout;
use super::fb_sink_write::clip_to_frame;
use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::ramfb::DRM_FORMAT_XRGB8888;
use crate::virtio_gpu_3d::VIRTIO_GPU_BLOB_MEM_GUEST;
use crate::virtio_gpu_3d::VIRTIO_GPU_BLOB_MEM_HOST3D;
use std::fmt::Write as _;
use std::time::Instant;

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

/// A HOST3D blob covering the whole display publishes its flushes straight to
/// the display file (`publish_blob_flush`).
fn publishes_direct(blob: &BlobScanout, width: u32, height: u32) -> bool {
    blob.mapping.is_some() && blob.width >= width && blob.height >= height
}

/// Copy `rect` (within `width` x `frame height`) of the mapped `blob` into an
/// XRGB8888 `frame` that is `width` pixels wide.
fn copy_host_blob_rect(blob: &BlobScanout, frame: &mut [u8], width: u32, rect: Rect) {
    let Some(mapping) = blob.mapping else {
        return;
    };
    // SAFETY: the mapping stays valid while it is in `scanout_mappings`; a
    // device reset waits for an unlocked copy's read (unlocked_copy.rs).
    let pixels = unsafe { std::slice::from_raw_parts(mapping.ptr, mapping.len) };
    let x_end = rect.x.saturating_add(rect.width).min(blob.width);
    let y_end = rect.y.saturating_add(rect.height).min(blob.height);
    composite_host_blob_to_scanout(pixels, frame, width, blob, rect, x_end, y_end);
}

/// Publish `changed` of the mapped `blob`, which covers the `width` x
/// `height` display, into the display file. Returns what was written: the
/// file can need the whole frame (its newest frame is another writer's).
pub(crate) fn write_blob_flush(
    sink: &mut FbSink,
    blob: &BlobScanout,
    width: u32,
    height: u32,
    changed: Rect,
) -> Rect {
    let fill = |frame: &mut [u8], region| copy_host_blob_rect(blob, frame, width, region);
    sink.write_damage_with(width, height, width * 4, DRM_FORMAT_XRGB8888, changed, fill)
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
            copy_host_blob_rect(blob, &mut self.scanout, self.width, lag);
        }
    }

    pub(crate) fn set_scanout_into(
        &mut self,
        request: &[u8],
        hdr: Option<CtrlHdr>,
        out: &mut Vec<u8>,
    ) {
        let rect = read_rect(request, 24).unwrap_or(Rect {
            x: 0,
            y: 0,
            width: 0,
            height: 0,
        });
        let scanout_id = read_le_u32(request, 40).unwrap_or(u32::MAX);
        let resource_id = read_le_u32(request, 44).unwrap_or(0);
        if scanout_id != 0 {
            response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
            return;
        }
        if resource_id == 0 {
            self.bump_present_epoch();
            self.scanout_resource = None;
            self.unbind_blob_scanout();
        } else {
            let valid_resource = self.resources.contains_key(&resource_id)
                || self
                    .three_d
                    .scanout_3d_info(resource_id)
                    .is_some_and(|info| {
                        format_supported(info.format)
                            && self.scanout_geometry_in_range(rect.width, rect.height)
                            && rect
                                .x
                                .checked_add(rect.width)
                                .is_some_and(|end| end <= info.width)
                            && rect
                                .y
                                .checked_add(rect.height)
                                .is_some_and(|end| end <= info.height)
                    });
            if !valid_resource {
                response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
                return;
            }
            self.unbind_blob_scanout();
            let geometry = (self.width, self.height);
            self.adopt_requested_display_resolution(rect.width, rect.height);
            // Reasserting the same CPU scanout must not cancel in-flight damage:
            // the next flush may cover a completely different part of the frame.
            // Leave the IOSurface mailbox's replacement policy unchanged.
            let same_cpu_display = !self.scanout_iosurface && geometry == (self.width, self.height);
            let same_cpu_view = same_cpu_display && self.last_set_scanout_rect == Some(rect);
            if !same_cpu_view || self.scanout_resource != Some(resource_id) {
                // Damage is relative to the guest's previous flip. A drain can
                // discard its outstanding work before the new flush arrives.
                self.missed_3d_damage = if same_cpu_display
                    && rect.x == 0
                    && rect.y == 0
                    && self.three_d.is_3d_resource(resource_id)
                    && self.three_d.local_3d_backing(resource_id).is_none()
                {
                    self.rebind_cpu_damage(resource_id, rect)
                } else {
                    None
                };
                self.bump_present_epoch();
            }
            self.last_set_scanout_rect = Some(rect);
            self.scanout_resource = Some(resource_id);
        }
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
    }

    pub(crate) fn set_scanout_blob_into(
        &mut self,
        request: &[u8],
        hdr: Option<CtrlHdr>,
        out: &mut Vec<u8>,
    ) {
        if request.len() < SET_SCANOUT_BLOB_LEN {
            response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
            return;
        }
        let scanout_id = read_le_u32(request, 40).unwrap_or(u32::MAX);
        let resource_id = read_le_u32(request, 44).unwrap_or(0);
        if scanout_id != 0 {
            response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
            return;
        }
        if resource_id == 0 {
            self.unbind_blob_scanout();
            self.scanout_resource = None;
            response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
            return;
        }

        let width = read_le_u32(request, 48).unwrap_or(0);
        let height = read_le_u32(request, 52).unwrap_or(0);
        let format = read_le_u32(request, 56).unwrap_or(0);
        let stride = read_le_u32(request, 64).unwrap_or(0);
        let offset = read_le_u32(request, 80).unwrap_or(0);
        if !self.scanout_geometry_in_range(width, height)
            || !format_supported(format)
            || stride < width.saturating_mul(4)
        {
            response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
            return;
        }

        let Some(info) = self.three_d.blob_resource_info_ref(resource_id) else {
            response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
            return;
        };
        let blob_mem = info.blob_mem;
        let blob_size = info.size;
        if blob_mem != VIRTIO_GPU_BLOB_MEM_GUEST && blob_mem != VIRTIO_GPU_BLOB_MEM_HOST3D {
            response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
            return;
        }
        let Some(footprint) = blob_surface_footprint(width, height, stride, offset) else {
            response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
            return;
        };
        if footprint > blob_size {
            response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
            return;
        }

        self.bump_present_epoch();
        let mapping = if blob_mem == VIRTIO_GPU_BLOB_MEM_HOST3D {
            let mapping = self
                .scanout_mapping(resource_id)
                .filter(|mapping| mapping.len as u64 >= footprint);
            if mapping.is_none() {
                self.unbind_blob_scanout();
                response_hdr_into(out, VIRTIO_GPU_RESP_ERR_UNSPEC, hdr);
                return;
            }
            mapping
        } else {
            None
        };
        // A flip keeps the previous blob mapped (scanout_mappings).
        let previous = self.blob_scanout.take();
        let lag = self.scanout_lag.take();
        let geometry = (self.width, self.height);
        self.adopt_requested_display_resolution(width, height);
        self.scanout_resource = None;
        let blob = BlobScanout {
            resource_id,
            width,
            height,
            format,
            stride,
            offset,
            mapping,
        };
        // `scanout` still lags the previous blob. A resize cleared it; a new
        // blob that covers the display stands in for the old one's pixels;
        // otherwise catch up from the old blob before it is replaced.
        if let (Some(lag), Some(previous)) = (lag, previous) {
            if geometry == (self.width, self.height) {
                if publishes_direct(&blob, self.width, self.height) {
                    self.scanout_lag = Some(full_rect(self.width, self.height));
                } else {
                    copy_host_blob_rect(&previous, &mut self.scanout, self.width, lag);
                }
            }
        }
        self.blob_scanout = Some(blob);
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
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

    /// Publish a flush of a blob that covers the display straight from its
    /// mapping to the display file: only the flushed rect, with its damage.
    /// `scanout` catches up when something reads it. On the 3D device's queue
    /// thread the copy runs without the platform lock (unlocked_copy.rs).
    /// `false`: not such a blob.
    fn publish_blob_flush(&mut self, rect: Rect) -> bool {
        let (width, height) = (self.width, self.height);
        let Some(blob) = self
            .blob_scanout
            .filter(|blob| publishes_direct(blob, width, height))
        else {
            return false;
        };
        let changed = clip_to_frame(rect, width, height);
        if self.queue_blob_flush(blob, changed) {
            return true;
        }
        let written = match self.fb_sink.as_mut() {
            Some(sink) => write_blob_flush(sink, &blob, width, height, changed),
            None => changed,
        };
        self.lag_scanout(written);
        true
    }

    /// `changed` reached the display file but not `scanout` yet.
    pub(crate) fn lag_scanout(&mut self, changed: Rect) {
        self.scanout_lag = match self.scanout_lag {
            Some(lag) => Some(union_rect(lag, changed)),
            None => (changed.width > 0 && changed.height > 0).then_some(changed),
        };
    }

    pub(crate) fn resource_flush_into(
        &mut self,
        mem: &dyn GuestMemoryMut,
        request: &[u8],
        hdr: Option<CtrlHdr>,
        out: &mut Vec<u8>,
    ) {
        let rect = read_rect(request, 24).unwrap_or(Rect {
            x: 0,
            y: 0,
            width: 0,
            height: 0,
        });
        let resource_id = read_le_u32(request, 40).unwrap_or(0);
        if self.scanout_resource == Some(resource_id) {
            if self.queue_flush(resource_id, rect) {
                response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
                return;
            }
            if let Some(resource) = self.resources.get(&resource_id) {
                if let Some(damage) = composite_resource_to_scanout(
                    &mut self.scanout,
                    self.width,
                    self.height,
                    resource,
                    self.last_set_scanout_rect,
                    rect,
                ) {
                    self.publish_scanout_fb_damage(damage);
                }
                response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
                return;
            } else if self.three_d.is_3d_resource(resource_id) {
                self.scanout_3d_flush_count = self.scanout_3d_flush_count.saturating_add(1);
                let flush_count = self.scanout_3d_flush_count;
                if flush_count <= 8 {
                    let info = self.three_d.scanout_3d_info(resource_id);
                    let local_backing = self.three_d.local_3d_backing(resource_id).is_some();
                    let display_width = self.width;
                    let display_height = self.height;
                    self.record_trace_fields("scanout_3d_flush", |fields| {
                        let _ = write!(
                            fields,
                            ",\"resource_id\":{resource_id},\"resource_width\":{},\"resource_height\":{},\"display_width\":{},\"display_height\":{},\"local_backing\":{local_backing},\"count\":{flush_count}",
                            info.map_or(0, |info| info.width),
                            info.map_or(0, |info| info.height),
                            display_width,
                            display_height
                        );
                    });
                }
                let local_readback = self
                    .three_d
                    .scanout_3d_info(resource_id)
                    .zip(self.three_d.local_3d_backing(resource_id))
                    .map(|(info, backing)| {
                        let started = Instant::now();
                        let view = self
                            .last_set_scanout_rect
                            .unwrap_or_else(|| full_rect(info.width, info.height));
                        let damage = composite_local_3d_to_scanout(
                            mem,
                            backing,
                            info,
                            &mut self.scanout,
                            self.width,
                            self.height,
                            view,
                            rect,
                            &mut self.blob_row_scratch,
                        );
                        (damage, started.elapsed())
                    });
                if let Some((damage, elapsed)) = local_readback {
                    self.scanout_readback_attempt_count =
                        self.scanout_readback_attempt_count.saturating_add(1);
                    let duration_ns = elapsed.as_nanos().min(u128::from(u64::MAX)) as u64;
                    self.scanout_readback_nanoseconds = self
                        .scanout_readback_nanoseconds
                        .saturating_add(duration_ns);
                    if let Some(damage) = damage {
                        self.scanout_readback_count = self.scanout_readback_count.saturating_add(1);
                        let bytes = u64::from(damage.width)
                            .saturating_mul(u64::from(damage.height))
                            .saturating_mul(4);
                        self.scanout_readback_bytes =
                            self.scanout_readback_bytes.saturating_add(bytes);
                        let count = self.scanout_readback_count;
                        self.record_trace_fields("scanout_guest_backing", |fields| {
                            let _ = write!(
                                fields,
                                ",\"resource_id\":{resource_id},\"width\":{},\"height\":{},\"bytes\":{bytes},\"duration_ns\":{duration_ns},\"count\":{count}",
                                damage.width, damage.height
                            );
                        });
                        self.publish_scanout_fb_damage(damage);
                    }
                    response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
                    return;
                }
                if self.scanout_3d_deferred {
                    // Decouple the GL readback from the guest's flush: arm a
                    // pending readback and respond OK now; the per-exit drain
                    // services it after the vCPU has resumed at least once.
                    self.defer_3d_scanout(resource_id, rect);
                    response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
                    return;
                }
                let Some(rect) = self.readback_damage(rect) else {
                    response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
                    return;
                };
                match self.try_3d_scanout_readback(resource_id, rect, false, self.scanout_iosurface)
                {
                    ScanoutReadbackOutcome::Done => {}
                    ScanoutReadbackOutcome::NoFrame => {
                        response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
                        return;
                    }
                    ScanoutReadbackOutcome::NotDue => {
                        self.scanout_readback_throttled_count =
                            self.scanout_readback_throttled_count.saturating_add(1);
                        let throttled = self.scanout_readback_throttled_count;
                        let width = self.width;
                        let height = self.height;
                        self.record_trace_fields("scanout_readback_throttled", |fields| {
                            let _ = write!(
                                fields,
                                ",\"resource_id\":{resource_id},\"width\":{width},\"height\":{height},\"count\":{throttled}"
                            );
                        });
                    }
                }
            }
        } else if self
            .blob_scanout
            .as_ref()
            .is_some_and(|scanout| scanout.resource_id == resource_id)
        {
            if !self.publish_blob_flush(rect) {
                self.sync_scanout_lag();
                self.composite_blob_scanout(mem, rect);
                self.publish_scanout_fb_damage(rect);
            }
            response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
            return;
        }
        self.publish_scanout_fb();
        response_hdr_into(out, VIRTIO_GPU_RESP_OK_NODATA, hdr);
    }

    pub(crate) fn composite_blob_scanout(&mut self, mem: &dyn GuestMemoryMut, rect: Rect) {
        let Some(scanout) = self.blob_scanout.as_ref() else {
            return;
        };
        let Some(info) = self.three_d.blob_resource_info_ref(scanout.resource_id) else {
            return;
        };
        let x_end = rect
            .x
            .saturating_add(rect.width)
            .min(self.width)
            .min(scanout.width);
        let y_end = rect
            .y
            .saturating_add(rect.height)
            .min(self.height)
            .min(scanout.height);

        match info.blob_mem {
            VIRTIO_GPU_BLOB_MEM_GUEST => composite_guest_blob_to_scanout(
                GuestBlobComposite {
                    mem,
                    backing: info.backing,
                    scanout: &mut self.scanout,
                    scanout_width: self.width,
                    blob: scanout,
                    row_pixels: &mut self.blob_row_scratch,
                },
                rect,
                x_end,
                y_end,
            ),
            VIRTIO_GPU_BLOB_MEM_HOST3D => {
                let Some(mapping) = scanout.mapping else {
                    return;
                };
                let pixels = unsafe { std::slice::from_raw_parts(mapping.ptr, mapping.len) };
                composite_host_blob_to_scanout(
                    pixels,
                    &mut self.scanout,
                    self.width,
                    scanout,
                    rect,
                    x_end,
                    y_end,
                );
            }
            _ => {}
        }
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

fn full_rect(width: u32, height: u32) -> Rect {
    Rect {
        x: 0,
        y: 0,
        width,
        height,
    }
}
