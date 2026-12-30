//! Pixel copies from resources and blobs into the scanout, with format conversion.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_gpu_3d;
use std::sync::Arc;

/// The part of `rect` inside `view`.
pub(super) fn clip_to_view(rect: Rect, view: Rect) -> Option<Rect> {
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

/// Copy the flushed `rect` of the `view` a scanout shows, both in the source's
/// coordinates, into the `width` pixels wide `scanout`. `copy_row(x, y, target)`
/// writes the source's pixels from `x`, `y` and says whether it had any.
/// Returns what changed in the scanout.
fn copy_view(
    scanout: &mut [u8],
    width: u32,
    view: Rect,
    rect: Rect,
    mut copy_row: impl FnMut(u32, u32, &mut [u8]) -> bool,
) -> Option<Rect> {
    let from = clip_to_view(rect, view)?;
    let damage = Rect {
        x: from.x - view.x,
        y: from.y - view.y,
        ..from
    };
    let mut copied = false;
    for row in 0..damage.height {
        let at = ((damage.y + row) as usize * width as usize + damage.x as usize) * 4;
        let target = &mut scanout[at..at + damage.width as usize * 4];
        copied |= copy_row(from.x, from.y + row, target);
    }
    copied.then_some(damage)
}

/// Drop complete unchanged rows from the top and bottom of a flush.
pub(super) fn trim_rows(mut changed: Rect, mut shows: impl FnMut(u32) -> bool) -> Rect {
    while changed.height > 0 && shows(changed.y) {
        changed.y += 1;
        changed.height -= 1;
    }
    // From the bottom in blocks: reading memory backwards is slow.
    while changed.height > 0 {
        let block = changed.height.min(16);
        let end = changed.y + changed.height;
        if !(end - block..end).all(&mut shows) {
            break;
        }
        changed.height -= block;
    }
    changed
}

pub(super) fn copy_resource_view(
    scanout: &mut [u8],
    width: u32,
    resource: &GpuResource,
    view: Rect,
    rect: Rect,
) -> Option<Rect> {
    // A guest can create a bound resource again with another size.
    let rect = clip_to_view(rect, full_rect(resource.width, resource.height))?;
    let mut rect = clip_to_view(rect, view)?;
    // Windows often flushes the whole desktop for a change to a few lines.
    // Keep full-width rows contiguous for both the scanout and the Mac view.
    if rect.width == width {
        let bytes = width as usize * 4;
        rect = trim_rows(rect, |y| {
            let from = (y as usize * resource.width as usize + rect.x as usize) * 4;
            let to = (y - view.y) as usize * bytes;
            row_shows(
                &resource.host_pixels[from..from + bytes],
                &scanout[to..to + bytes],
                resource.format,
            )
        });
        if rect.height == 0 {
            // A resize or another writer may still require a full publication.
            return Some(full_rect(0, 0));
        }
    }
    copy_view(scanout, width, view, rect, |x, y, target| {
        let at = (y as usize * resource.width as usize + x as usize) * 4;
        let source = &resource.host_pixels[at..at + target.len()];
        convert_row_to_xrgb(source, target, resource.format);
        true
    })
}

/// A scanout whose pixels are in guest memory: a guest-backed 3D resource or a
/// guest blob.
#[derive(Debug)]
pub(crate) struct GuestSurface {
    pub(crate) backing: Arc<Vec<BackingEntry>>,
    pub(crate) format: u32,
    pub(crate) stride: u32,
    pub(crate) offset: u32,
}

impl GuestSurface {
    pub(super) fn copy_view(
        &self,
        mem: &dyn GuestMemoryMut,
        scanout: &mut [u8],
        width: u32,
        view: Rect,
        rect: Rect,
    ) -> Option<Rect> {
        let mut pixels = Vec::new();
        let mut cursor = BackingReadCursor::default();
        copy_view(scanout, width, view, rect, |x, y, target| {
            let at =
                u64::from(self.offset) + u64::from(y) * u64::from(self.stride) + u64::from(x) * 4;
            pixels.resize(target.len(), 0);
            let read =
                read_from_backing_into_from(mem, &self.backing, at, &mut pixels, &mut cursor);
            if read {
                convert_row_to_xrgb(&pixels, target, self.format);
            }
            read
        })
    }
}

/// What a caller does with a row's pixel conversion, compiled for each format.
trait RowUse {
    type Out;
    fn with(self, convert: impl Fn(u32) -> u32) -> Self::Out;
}

fn with_row_conversion<U: RowUse>(format: u32, row: U) -> U::Out {
    match format {
        FORMAT_B8G8R8A8_UNORM | FORMAT_B8G8R8X8_UNORM => row.with(|v| v & 0x00ff_ffff),
        FORMAT_A8R8G8B8_UNORM | FORMAT_X8R8G8B8_UNORM => row.with(|v| v.swap_bytes() & 0x00ff_ffff),
        FORMAT_R8G8B8A8_UNORM | FORMAT_R8G8B8X8_UNORM => row.with(|v| v.swap_bytes() >> 8),
        FORMAT_R10G10B10A2_UNORM => row.with(virtio_gpu_3d::ten_bit_to_xrgb),
        _ => row.with(|_| 0),
    }
}

pub(super) fn convert_row_to_xrgb(source: &[u8], target: &mut [u8], format: u32) {
    struct Convert<'a>(&'a [u8], &'a mut [u8]);
    impl RowUse for Convert<'_> {
        type Out = ();
        fn with(self, convert: impl Fn(u32) -> u32) {
            virtio_gpu_3d::map_pixels(self.0, self.1, convert);
        }
    }
    with_row_conversion(format, Convert(source, target));
}

/// Whether `shown` is what `convert_row_to_xrgb` makes of `source`.
pub(super) fn row_shows(source: &[u8], shown: &[u8], format: u32) -> bool {
    struct Compare<'a>(&'a [u8], &'a [u8]);
    impl RowUse for Compare<'_> {
        type Out = bool;
        fn with(self, convert: impl Fn(u32) -> u32) -> bool {
            let word = |pixel: &[u8]| u32::from_le_bytes(pixel.try_into().expect("4-byte pixel"));
            // Blocks without a branch inside are vector code.
            self.0
                .chunks(1024)
                .zip(self.1.chunks(1024))
                .all(|(source, shown)| {
                    let pixels = source.chunks_exact(4).zip(shown.chunks_exact(4));
                    pixels.fold(0, |differs, (a, b)| differs | (convert(word(a)) ^ word(b))) == 0
                })
        }
    }
    with_row_conversion(format, Compare(source, shown))
}

#[cfg(test)]
pub(crate) fn to_xrgb8888(pixel: &[u8], format: u32) -> [u8; 4] {
    let mut out = [0; 4];
    convert_row_to_xrgb(&pixel[..4], &mut out, format);
    out
}

#[cfg(test)]
#[path = "compositor_tests.rs"]
mod tests;
