//! Guest-backed pre-context RESOURCE_COPY_REGION emulation and its scatter-gather pixel copy.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_gpu::{read_from_backing_into_from, BackingReadCursor};
use std::collections::BTreeMap;
use std::sync::{Arc, LazyLock};

pub(crate) fn parse_local_resource_copy_region(command: &[u8]) -> Option<LocalResourceCopyRegion> {
    if command.len() != VIRGL_RESOURCE_COPY_REGION_BYTES {
        return None;
    }
    let header = read_le_u32(command, 0)?;
    if header & 0xff != VIRGL_CCMD_RESOURCE_COPY_REGION
        || (header >> 8) & 0xff != 0
        || header >> 16 != VIRGL_RESOURCE_COPY_REGION_PAYLOAD_DWORDS
        || read_le_u32(command, 8)? != 0
        || read_le_u32(command, 20)? != 0
        || read_le_u32(command, 28)? != 0
        || read_le_u32(command, 40)? != 0
        || read_le_u32(command, 52)? != 1
    {
        return None;
    }
    Some(LocalResourceCopyRegion {
        dst_resource_id: read_le_u32(command, 4)?,
        dst_x: read_le_u32(command, 12)?,
        dst_y: read_le_u32(command, 16)?,
        src_resource_id: read_le_u32(command, 24)?,
        src_x: read_le_u32(command, 32)?,
        src_y: read_le_u32(command, 36)?,
        width: read_le_u32(command, 44)?,
        height: read_le_u32(command, 48)?,
    })
}

pub(crate) fn backing_covers_32bpp_resource(backing: &[BlobMemEntry], info: Create3dArgs) -> bool {
    let Some(required) = u64::from(info.width)
        .checked_mul(u64::from(info.height))
        .and_then(|pixels| pixels.checked_mul(4))
    else {
        return false;
    };
    let available = backing.iter().fold(0u64, |total, entry| {
        total.saturating_add(u64::from(entry.len))
    });
    available >= required
}

pub(crate) fn resource_32bpp_offset(width: u32, x: u32, y: u32) -> Option<u64> {
    u64::from(y)
        .checked_mul(u64::from(width))
        .and_then(|row| row.checked_add(u64::from(x)))
        .and_then(|pixels| pixels.checked_mul(4))
}

/// The entry where the last write into a backing began, and that entry's
/// offset. Windows backs a surface with one entry per 4 KiB page, 8,100 at 4K,
/// so rows that each search from the first entry cost more than their pixels.
#[derive(Debug, Default)]
pub(crate) struct BackingWriteCursor {
    pub(crate) index: usize,
    base: u64,
}

pub(crate) fn write_scattered_backing(
    mem: &dyn GuestMemoryMut,
    backing: &[BlobMemEntry],
    mut offset: u64,
    src: &[u8],
    cursor: &mut BackingWriteCursor,
) -> bool {
    if offset < cursor.base {
        *cursor = BackingWriteCursor::default();
    }
    offset -= cursor.base;
    let mut copied = 0usize;
    for entry in backing.get(cursor.index..).unwrap_or_default() {
        let entry_len = u64::from(entry.len);
        if offset >= entry_len {
            // Once the write began, this is only an empty entry inside it.
            if copied == 0 {
                cursor.index += 1;
                cursor.base += entry_len;
            }
            offset -= entry_len;
            continue;
        }
        let available = usize::try_from(entry_len - offset).unwrap_or(usize::MAX);
        let count = available.min(src.len().saturating_sub(copied));
        let Some(gpa) = entry.addr.checked_add(offset) else {
            return false;
        };
        let Some(host_ptr) = mem.host_ptr(gpa, count) else {
            return false;
        };
        if host_ptr.is_null() {
            return false;
        }
        // `host_ptr` is the GuestMemoryMut contract for a stable writable view
        // of this exact guest-RAM span. The source is our private scratch row
        // or a renderer's HOST3D mapping, so it cannot alias guest RAM.
        unsafe {
            std::ptr::copy_nonoverlapping(src[copied..].as_ptr(), host_ptr, count);
        }
        copied += count;
        if copied == src.len() {
            return true;
        }
        offset = 0;
    }
    copied == src.len()
}

pub(crate) const VIRGL_CCMD_RESOURCE_COPY_REGION: u32 = 17;

pub(crate) const VIRGL_RESOURCE_COPY_REGION_PAYLOAD_DWORDS: u32 = 13;

pub(crate) const VIRGL_RESOURCE_COPY_REGION_DWORDS: usize = 14;

pub(crate) const VIRGL_RESOURCE_COPY_REGION_BYTES: usize = VIRGL_RESOURCE_COPY_REGION_DWORDS * 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct LocalResourceCopyRegion {
    pub(crate) dst_resource_id: u32,
    pub(crate) dst_x: u32,
    pub(crate) dst_y: u32,
    pub(crate) src_resource_id: u32,
    pub(crate) src_x: u32,
    pub(crate) src_y: u32,
    pub(crate) width: u32,
    pub(crate) height: u32,
}

/// RESOURCE_COPY_REGIONs into guest-backed surfaces, checked and ready to run
/// with or without the platform lock. Its blobs stay mapped until
/// [`VirtioGpu3d::finish_local_copy`].
#[derive(Debug)]
pub(crate) struct LocalCopy {
    regions: Vec<RegionCopy>,
    mapped: BTreeMap<u32, ScanoutMappedBlob>,
}

#[derive(Debug)]
struct RegionCopy {
    region: LocalResourceCopyRegion,
    src: CopySource,
    dst_width: u32,
    dst: Arc<Vec<BlobMemEntry>>,
}

#[derive(Debug)]
enum CopySource {
    Guest {
        width: u32,
        backing: Arc<Vec<BlobMemEntry>>,
    },
    Blob {
        mapped: ScanoutMappedBlob,
        layout: TypedBlob,
        conversion: RowConversion,
    },
}

impl LocalCopy {
    pub(crate) fn bytes(&self) -> u64 {
        self.regions
            .iter()
            .map(|copy| u64::from(copy.region.width) * u64::from(copy.region.height) * 4)
            .sum()
    }

    /// Copy the pixels. The blobs must still be mapped.
    pub(crate) fn run(&self, mem: &dyn GuestMemoryMut) {
        let mut scratch = Vec::new();
        let copied = self.regions.iter().all(|copy| {
            let mut cursors = Default::default();
            (0..copy.region.height)
                .all(|y| copy.copy_row(mem, y, &mut cursors, &mut scratch).is_some())
        });
        debug_assert!(copied, "the regions were checked before the copy");
    }
}

impl RegionCopy {
    fn copy_row(
        &self,
        mem: &dyn GuestMemoryMut,
        y: u32,
        (from_cursor, to_cursor): &mut (BackingReadCursor, BackingWriteCursor),
        scratch: &mut Vec<u8>,
    ) -> Option<()> {
        let r = &self.region;
        let row = match &self.src {
            CopySource::Guest { width, backing } => {
                scratch.resize(r.width as usize * 4, 0);
                let from = resource_32bpp_offset(*width, r.src_x, r.src_y + y)?;
                if !read_from_backing_into_from(mem, backing, from, scratch, from_cursor) {
                    return None;
                }
                scratch.as_slice()
            }
            CopySource::Blob {
                mapped,
                layout,
                conversion,
            } => {
                let bytes = conversion.source_bytes_per_pixel() as usize;
                let at = layout.offset as usize
                    + (r.src_y + y) as usize * layout.stride as usize
                    + r.src_x as usize * bytes;
                // SAFETY: the blob stays mapped until the copy is finished, and
                // a device reset waits for a running copy (unlocked_copy.rs).
                let pixels = unsafe { std::slice::from_raw_parts(mapped.host_ptr, mapped.size) };
                conversion.apply(pixels.get(at..at + r.width as usize * bytes)?, scratch)
            }
        };
        let to = resource_32bpp_offset(self.dst_width, r.dst_x, r.dst_y + y)?;
        write_scattered_backing(mem, &self.dst, to, row, to_cursor).then_some(())
    }
}

/// `cmdbuf` when it is nothing but RESOURCE_COPY_REGIONs.
fn parse_copy_regions(cmdbuf: &[u8]) -> Option<Vec<LocalResourceCopyRegion>> {
    if cmdbuf.is_empty() || cmdbuf.len() % VIRGL_RESOURCE_COPY_REGION_BYTES != 0 {
        return None;
    }
    cmdbuf
        .chunks_exact(VIRGL_RESOURCE_COPY_REGION_BYTES)
        .map(parse_local_resource_copy_region)
        .collect()
}

impl LocalResourceCopyRegion {
    fn fits_src(&self, width: u32, height: u32) -> bool {
        self.fits(self.src_x, self.src_y, width, height)
    }

    fn fits_dst(&self, width: u32, height: u32) -> bool {
        self.fits(self.dst_x, self.dst_y, width, height)
    }

    fn fits(&self, x: u32, y: u32, width: u32, height: u32) -> bool {
        let fits = |at: u32, len: u32, max: u32| {
            len != 0 && at.checked_add(len).is_some_and(|end| end <= max)
        };
        fits(x, self.width, width) && fits(y, self.height, height)
    }
}

impl VirtioGpu3d {
    /// The copy `cmdbuf` asks for when it only copies between guest-backed
    /// surfaces. `None`: not that.
    pub(crate) fn plan_local_copy(&self, cmdbuf: &[u8]) -> Option<Result<LocalCopy, u32>> {
        let mut regions = Vec::new();
        let mut valid = true;
        for region in parse_copy_regions(cmdbuf)? {
            let dst_info = self.resource_3d_info.get(&region.dst_resource_id)?;
            let src_info = self.resource_3d_info.get(&region.src_resource_id)?;
            let dst = self.local_3d_backing.get(&region.dst_resource_id)?;
            let src = self.local_3d_backing.get(&region.src_resource_id)?;
            valid &= region.dst_resource_id != region.src_resource_id
                && dst_info.format == src_info.format
                && region.fits_src(src_info.width, src_info.height)
                && region.fits_dst(dst_info.width, dst_info.height)
                && backing_covers_32bpp_resource(dst, *dst_info)
                && backing_covers_32bpp_resource(src, *src_info);
            regions.push(RegionCopy {
                region,
                src: CopySource::Guest {
                    width: src_info.width,
                    backing: Arc::clone(src),
                },
                dst_width: dst_info.width,
                dst: Arc::clone(dst),
            });
        }
        Some(if valid {
            Ok(LocalCopy {
                regions,
                mapped: BTreeMap::new(),
            })
        } else {
            Err(VIRTIO_GPU_RESP_ERR_INVALID_PARAMETER)
        })
    }

    pub(crate) fn finish_local_copy(&mut self, copy: LocalCopy) {
        for resource_id in copy.mapped.into_keys() {
            self.scanout_unmap_blob(resource_id);
        }
    }
}

/// PIPE_RESOURCE_SET_TYPE of a one-plane blob.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct TypedBlob {
    pub(crate) format: u32,
    pub(crate) width: u32,
    pub(crate) height: u32,
    pub(crate) stride: u32,
    pub(crate) offset: u32,
}

const SET_TYPE_ONE_PLANE: u32 = 49 | 10 << 16;

/// How a blob row becomes a row of a 32bpp guest surface.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum RowConversion {
    Same,
    SwapRedBlue,
    /// R10G10B10A2, red in the low bits.
    TenBit,
    /// R16G16B16A16 half floats: linear light, which Windows shows sRGB-encoded.
    HalfFloat,
}

/// The RGB formats a window's buffer comes in (virgl_hw.h). `None`: not one.
fn window_bytes_per_pixel(format: u32) -> Option<u32> {
    match format {
        // 8 bits a channel, UNORM and sRGB, then 10 bits.
        1 | 2 | 67 | 134 | 100 | 101 | 104 | 230 | 8 | 131 | 233 | 308 => Some(4),
        // 16 bits a channel, UNORM and FLOAT.
        51 | 234 | 94 | 236 => Some(8),
        _ => None,
    }
}

/// `None`: not handled.
pub(crate) fn row_conversion(src: u32, dst: u32) -> Option<RowConversion> {
    // An sRGB buffer holds the bytes the display shows, as its UNORM twin does.
    let src = match src {
        100 => 1,
        101 => 2,
        104 => 67,
        230 => 134,
        other => other,
    };
    match (src, dst) {
        (1 | 2, 1 | 2) | (67 | 134, 67 | 134) => Some(RowConversion::Same),
        (1 | 2, 67 | 134) | (67 | 134, 1 | 2) => Some(RowConversion::SwapRedBlue),
        (8, 1 | 2) => Some(RowConversion::TenBit),
        (94, 1 | 2) => Some(RowConversion::HalfFloat),
        _ => None,
    }
}

impl RowConversion {
    fn source_bytes_per_pixel(self) -> u32 {
        if self == Self::HalfFloat {
            8
        } else {
            4
        }
    }

    /// The converted `row` of the source: itself, or `scratch`.
    pub(crate) fn apply<'a>(self, row: &'a [u8], scratch: &'a mut Vec<u8>) -> &'a [u8] {
        scratch.resize(row.len() / self.source_bytes_per_pixel() as usize * 4, 0);
        match self {
            Self::Same => return row,
            Self::SwapRedBlue => map_pixels(row, scratch, swap_red_blue),
            Self::TenBit => map_pixels(row, scratch, |v| ten_bit_to_xrgb(v) | 0xff00_0000),
            Self::HalfFloat => {
                let levels: &[u8; 1 << 16] = &HALF_FLOAT_TO_SRGB;
                for (pixel, out) in row.chunks_exact(8).zip(scratch.chunks_exact_mut(4)) {
                    let v = u64::from_le_bytes(pixel.try_into().expect("8-byte pixel"));
                    let level = |shift: u32| u32::from(levels[usize::from((v >> shift) as u16)]);
                    let shown = 0xff00_0000 | level(0) << 16 | level(16) << 8 | level(32);
                    out.copy_from_slice(&shown.to_le_bytes());
                }
            }
        }
        scratch
    }
}

/// Convert a row of 32-bit pixels, each read once and as a whole word, which
/// the compiler turns into vector code.
pub(crate) fn map_pixels(source: &[u8], target: &mut [u8], convert: impl Fn(u32) -> u32) {
    for (pixel, out) in source.chunks_exact(4).zip(target.chunks_exact_mut(4)) {
        let word = u32::from_le_bytes(pixel.try_into().expect("4-byte pixel"));
        out.copy_from_slice(&convert(word).to_le_bytes());
    }
}

pub(crate) fn swap_red_blue(v: u32) -> u32 {
    v.swap_bytes().rotate_right(8)
}

/// An R10G10B10A2 pixel, red in its low bits, as X8R8G8B8.
pub(crate) fn ten_bit_to_xrgb(v: u32) -> u32 {
    // Bits 16..24 are exactly (level * 255 + 511) / 1023 for all 1,024 levels.
    let level = |shift: u32| (v >> shift & 1023) * 16336 + 32768;
    (level(0) & 0x00ff_0000) | (level(10) >> 8 & 0xff00) | level(20) >> 16
}

/// The 8-bit sRGB level of every half float; negative and NaN are black.
static HALF_FLOAT_TO_SRGB: LazyLock<Box<[u8; 1 << 16]>> = LazyLock::new(|| {
    (0..=u16::MAX)
        .map(|bits| {
            let (exponent, fraction) = (i32::from(bits >> 10 & 31), f32::from(bits & 1023));
            let linear = match exponent {
                _ if bits >> 15 != 0 => 0.0,
                0 => fraction * 2f32.powi(-24),
                31 if fraction != 0.0 => 0.0,
                _ => ((1024.0 + fraction) * 2f32.powi(exponent - 25)).min(1.0),
            };
            let encoded = if linear <= 0.003_130_8 {
                linear * 12.92
            } else {
                1.055 * linear.powf(1.0 / 2.4) - 0.055
            };
            (encoded * 255.0).round() as u8
        })
        .collect::<Box<[u8]>>()
        .try_into()
        .expect("one level per half float")
});

impl VirtioGpu3d {
    /// Keep the layout `cmdbuf` gives a HOST3D blob. `None`: not that.
    pub(crate) fn set_blob_type(&mut self, cmdbuf: &[u8], ctx_id: u32) -> Option<()> {
        let word = |at: usize| read_le_u32(cmdbuf, at * 4);
        if cmdbuf.len() != 44 || word(0)? != SET_TYPE_ONE_PLANE {
            return None;
        }
        let id = word(1)?;
        let blob = self.blob_resources.get(&id)?;
        if blob.blob_mem != VIRTIO_GPU_BLOB_MEM_HOST3D || !self.ctx_has_resource(ctx_id, id) {
            return None;
        }
        let typed = TypedBlob {
            format: word(2)?,
            width: word(4)?,
            height: word(5)?,
            stride: word(9)?,
            offset: word(10)?,
        };
        let bytes = window_bytes_per_pixel(typed.format)?;
        let row = u64::from(typed.width) * u64::from(bytes);
        // Guest values: only this sum can exceed u64.
        let end = (u64::from(typed.height.checked_sub(1)?) * u64::from(typed.stride))
            .checked_add(u64::from(typed.offset) + row)?;
        if row > u64::from(typed.stride) || end > blob.size {
            return None;
        }
        let size = blob.size;
        self.typed_blobs.insert(id, typed);
        if let Some(backend) = self.backend.as_mut() {
            backend.import_blob(ctx_id, id, typed, size);
        }
        Some(())
    }

    /// The Windows KMD's redirected blt present: a HOST3D blob copied into a
    /// guest-backed surface the renderer never saw. `None`: not that.
    pub(crate) fn plan_blob_present(
        &mut self,
        cmdbuf: &[u8],
        ctx_id: u32,
    ) -> Option<Result<LocalCopy, u32>> {
        let parsed = parse_copy_regions(cmdbuf)?;
        for r in &parsed {
            let layout = self.typed_blobs.get(&r.src_resource_id)?;
            let dst_info = self.resource_3d_info.get(&r.dst_resource_id)?;
            if row_conversion(layout.format, dst_info.format).is_none()
                || !self.local_3d_backing.contains_key(&r.dst_resource_id)
                || !self.ctx_has_resource(ctx_id, r.src_resource_id)
                || !self.ctx_has_resource(ctx_id, r.dst_resource_id)
            {
                return None;
            }
        }
        let mut copy = LocalCopy {
            regions: Vec::new(),
            mapped: BTreeMap::new(),
        };
        for region in parsed {
            let Some(planned) = self.plan_blob_region(region, &mut copy.mapped) else {
                self.finish_local_copy(copy);
                return Some(Err(VIRTIO_GPU_RESP_ERR_UNSPEC));
            };
            copy.regions.push(planned);
        }
        Some(Ok(copy))
    }

    fn plan_blob_region(
        &mut self,
        region: LocalResourceCopyRegion,
        blobs: &mut BTreeMap<u32, ScanoutMappedBlob>,
    ) -> Option<RegionCopy> {
        let id = region.src_resource_id;
        let layout = *self.typed_blobs.get(&id)?;
        let dst_info = *self.resource_3d_info.get(&region.dst_resource_id)?;
        let dst = Arc::clone(self.local_3d_backing.get(&region.dst_resource_id)?);
        let conversion = row_conversion(layout.format, dst_info.format)?;
        if !region.fits_src(layout.width, layout.height)
            || !region.fits_dst(dst_info.width, dst_info.height)
            || !backing_covers_32bpp_resource(&dst, dst_info)
        {
            return None;
        }
        let mapped = match blobs.get(&id) {
            Some(mapped) => *mapped,
            None => {
                let mapped = self.scanout_map_blob(id)?;
                blobs.insert(id, mapped);
                mapped
            }
        };
        let end = u64::from(region.src_y + region.height - 1) * u64::from(layout.stride)
            + u64::from(layout.offset)
            + u64::from(region.src_x + region.width)
                * u64::from(conversion.source_bytes_per_pixel());
        (!mapped.host_ptr.is_null() && end <= mapped.size as u64).then_some(RegionCopy {
            region,
            src: CopySource::Blob {
                mapped,
                layout,
                conversion,
            },
            dst_width: dst_info.width,
            dst,
        })
    }
}
