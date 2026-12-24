//! Pixel compositing from resources and blobs into the scanout buffer, with format conversion.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_gpu_3d;
use crate::virtio_gpu_3d::BlobMemEntry;
use crate::virtio_gpu_3d::Create3dArgs;

pub(crate) fn composite_host_3d_to_scanout(
    pixels: &[u8],
    resource_width: u32,
    resource_height: u32,
    scanout: &mut [u8],
    scanout_width: u32,
    scanout_height: u32,
    rect: Rect,
) -> bool {
    if pixels.len() < scanout_len(resource_width, resource_height)
        || scanout.len() < scanout_len(scanout_width, scanout_height)
    {
        return false;
    }
    let x_end = rect
        .x
        .saturating_add(rect.width)
        .min(resource_width)
        .min(scanout_width);
    let y_end = rect
        .y
        .saturating_add(rect.height)
        .min(resource_height)
        .min(scanout_height);
    if x_end <= rect.x || y_end <= rect.y {
        return false;
    }

    let row_bytes = ((x_end - rect.x) as usize) * 4;
    for y in rect.y..y_end {
        let src = ((y as usize) * (resource_width as usize) + (rect.x as usize)) * 4;
        let dst = ((y as usize) * (scanout_width as usize) + (rect.x as usize)) * 4;
        scanout[dst..dst + row_bytes].copy_from_slice(&pixels[src..src + row_bytes]);
    }
    true
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn composite_local_3d_to_scanout(
    mem: &dyn GuestMemoryMut,
    backing: &[BlobMemEntry],
    info: Create3dArgs,
    scanout: &mut [u8],
    scanout_width: u32,
    scanout_height: u32,
    view: Rect,
    rect: Rect,
) -> Option<Rect> {
    if backing.is_empty() || !format_supported(info.format) {
        return None;
    }
    // SET_SCANOUT validated the view within this resource. Intersect in
    // resource coordinates before translating to the active display.
    let x = rect.x.max(view.x);
    let y = rect.y.max(view.y);
    let x_end = rect
        .x
        .saturating_add(rect.width)
        .min(view.x + view.width.min(scanout_width));
    let y_end = rect
        .y
        .saturating_add(rect.height)
        .min(view.y + view.height.min(scanout_height));
    if x_end <= x || y_end <= y {
        return None;
    }
    let damage = Rect {
        x: x - view.x,
        y: y - view.y,
        width: x_end - x,
        height: y_end - y,
    };
    let resource_stride = u64::from(info.width) * 4;
    let row_bytes = damage.width as usize * 4;
    let mut row_pixels = vec![0; row_bytes];
    let mut cursor = BackingReadCursor::default();
    let mut copied_any = false;
    for row in 0..damage.height {
        let row_offset = u64::from(y + row) * resource_stride + u64::from(x) * 4;
        let dst = ((damage.y + row) as usize * scanout_width as usize + damage.x as usize) * 4;
        let target = &mut scanout[dst..dst + row_bytes];
        // A row (even a single pixel) may span guest memory entries.
        if read_from_backing_into_from(mem, backing, row_offset, &mut row_pixels, &mut cursor) {
            convert_row_to_xrgb(&row_pixels, target, info.format);
            copied_any = true;
            continue;
        }
        let mut pixels = BackingReadCursor::default();
        for (col, out) in target.chunks_exact_mut(4).enumerate() {
            let offset = row_offset + col as u64 * 4;
            let mut pixel = [0u8; 4];
            if !read_from_backing_into_from(mem, backing, offset, &mut pixel, &mut pixels) {
                continue;
            }
            out.copy_from_slice(&to_xrgb8888(&pixel, info.format));
            copied_any = true;
        }
    }
    copied_any.then_some(damage)
}

pub(crate) struct GuestBlobComposite<'a> {
    pub(crate) mem: &'a dyn GuestMemoryMut,
    pub(crate) backing: &'a [virtio_gpu_3d::BlobMemEntry],
    pub(crate) scanout: &'a mut [u8],
    pub(crate) scanout_width: u32,
    pub(crate) blob: &'a BlobScanout,
    pub(crate) row_pixels: &'a mut Vec<u8>,
}

pub(crate) fn composite_guest_blob_to_scanout(
    composite: GuestBlobComposite<'_>,
    rect: Rect,
    x_end: u32,
    y_end: u32,
) {
    composite.row_pixels.clear();
    if x_end <= rect.x || y_end <= rect.y {
        return;
    }
    let row_bytes = ((x_end - rect.x) as usize) * 4;
    composite.row_pixels.resize(row_bytes, 0);
    for y in rect.y..y_end {
        let row_src = u64::from(composite.blob.offset)
            + u64::from(y) * u64::from(composite.blob.stride)
            + u64::from(rect.x) * 4;
        if read_from_blob_backing_into(
            composite.mem,
            composite.backing,
            row_src,
            composite.row_pixels,
        ) {
            let dst = ((y as usize) * (composite.scanout_width as usize) + (rect.x as usize)) * 4;
            convert_row_to_xrgb(
                composite.row_pixels,
                &mut composite.scanout[dst..dst + row_bytes],
                composite.blob.format,
            );
            continue;
        }
        for x in rect.x..x_end {
            let src = u64::from(composite.blob.offset)
                + u64::from(y) * u64::from(composite.blob.stride)
                + u64::from(x) * 4;
            let mut pixel = [0u8; 4];
            if !read_from_blob_backing_into(composite.mem, composite.backing, src, &mut pixel) {
                continue;
            }
            let dst = ((y as usize) * (composite.scanout_width as usize) + (x as usize)) * 4;
            composite.scanout[dst..dst + 4]
                .copy_from_slice(&to_xrgb8888(&pixel, composite.blob.format));
        }
    }
    composite.row_pixels.clear();
}

pub(crate) fn composite_host_blob_to_scanout(
    pixels: &[u8],
    scanout: &mut [u8],
    scanout_width: u32,
    blob: &BlobScanout,
    rect: Rect,
    x_end: u32,
    y_end: u32,
) {
    let row_bytes = (x_end.saturating_sub(rect.x) as usize) * 4;
    if row_bytes == 0 {
        return;
    }
    for y in rect.y..y_end {
        let src = (blob.offset as usize)
            .saturating_add((y as usize).saturating_mul(blob.stride as usize))
            .saturating_add((rect.x as usize).saturating_mul(4));
        let Some(source) = pixels.get(src..) else {
            break;
        };
        let available = row_bytes.min(source.len() / 4 * 4);
        if available == 0 {
            break;
        }
        let dst = ((y as usize) * (scanout_width as usize) + (rect.x as usize)) * 4;
        convert_row_to_xrgb(
            &source[..available],
            &mut scanout[dst..dst + available],
            blob.format,
        );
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

pub(crate) fn to_xrgb8888(pixel: &[u8], format: u32) -> [u8; 4] {
    let mut out = [0; 4];
    convert_row_to_xrgb(&pixel[..4], &mut out, format);
    out
}

pub(crate) fn read_from_blob_backing_into(
    mem: &dyn GuestMemoryMut,
    backing: &[virtio_gpu_3d::BlobMemEntry],
    offset: u64,
    dst: &mut [u8],
) -> bool {
    let mut base = 0u64;
    let Ok(len_u64) = u64::try_from(dst.len()) else {
        return false;
    };
    for entry in backing {
        let Some(entry_end) = base.checked_add(u64::from(entry.len)) else {
            return false;
        };
        if offset >= base
            && offset
                .checked_add(len_u64)
                .is_some_and(|range_end| range_end <= entry_end)
        {
            let rel = offset - base;
            return mem.read_into(entry.addr + rel, dst);
        }
        base = entry_end;
    }
    false
}
