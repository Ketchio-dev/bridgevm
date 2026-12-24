//! Guest-backed pre-context RESOURCE_COPY_REGION emulation and its scatter-gather pixel copy.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use std::sync::LazyLock;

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

pub(crate) fn read_scattered_backing_into(
    mem: &dyn GuestMemoryMut,
    backing: &[BlobMemEntry],
    mut offset: u64,
    dst: &mut [u8],
) -> bool {
    let mut copied = 0usize;
    for entry in backing {
        let entry_len = u64::from(entry.len);
        if offset >= entry_len {
            offset -= entry_len;
            continue;
        }
        let available = usize::try_from(entry_len - offset).unwrap_or(usize::MAX);
        let count = available.min(dst.len().saturating_sub(copied));
        let Some(gpa) = entry.addr.checked_add(offset) else {
            return false;
        };
        if !mem.read_into(gpa, &mut dst[copied..copied + count]) {
            return false;
        }
        copied += count;
        if copied == dst.len() {
            return true;
        }
        offset = 0;
    }
    copied == dst.len()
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum LocalResourceCopyResult {
    NotApplicable,
    Invalid,
    Copied { regions: usize },
}

impl VirtioGpu3d {
    pub(crate) fn try_local_resource_copies(
        &mut self,
        mem: &dyn GuestMemoryMut,
        cmdbuf: &[u8],
    ) -> LocalResourceCopyResult {
        if cmdbuf.is_empty() || cmdbuf.len() % VIRGL_RESOURCE_COPY_REGION_BYTES != 0 {
            return LocalResourceCopyResult::NotApplicable;
        }

        let mut regions = 0usize;
        for command in cmdbuf.chunks_exact(VIRGL_RESOURCE_COPY_REGION_BYTES) {
            let Some(region) = parse_local_resource_copy_region(command) else {
                return LocalResourceCopyResult::NotApplicable;
            };
            let Some(dst_info) = self.resource_3d_info.get(&region.dst_resource_id) else {
                return LocalResourceCopyResult::NotApplicable;
            };
            let Some(src_info) = self.resource_3d_info.get(&region.src_resource_id) else {
                return LocalResourceCopyResult::NotApplicable;
            };
            let Some(dst_backing) = self.local_3d_backing.get(&region.dst_resource_id) else {
                return LocalResourceCopyResult::NotApplicable;
            };
            let Some(src_backing) = self.local_3d_backing.get(&region.src_resource_id) else {
                return LocalResourceCopyResult::NotApplicable;
            };

            let compatible = region.dst_resource_id != region.src_resource_id
                && dst_info.format == src_info.format
                && matches!(dst_info.format, 1..=4)
                && dst_info.depth == 1
                && src_info.depth == 1
                && region.width != 0
                && region.height != 0
                && region
                    .dst_x
                    .checked_add(region.width)
                    .is_some_and(|right| right <= dst_info.width)
                && region
                    .dst_y
                    .checked_add(region.height)
                    .is_some_and(|bottom| bottom <= dst_info.height)
                && region
                    .src_x
                    .checked_add(region.width)
                    .is_some_and(|right| right <= src_info.width)
                && region
                    .src_y
                    .checked_add(region.height)
                    .is_some_and(|bottom| bottom <= src_info.height)
                && backing_covers_32bpp_resource(dst_backing, *dst_info)
                && backing_covers_32bpp_resource(src_backing, *src_info);
            if !compatible {
                return LocalResourceCopyResult::Invalid;
            }
            regions = regions.saturating_add(1);
        }

        for command in cmdbuf.chunks_exact(VIRGL_RESOURCE_COPY_REGION_BYTES) {
            let region = parse_local_resource_copy_region(command)
                .expect("local copy command was validated in the first pass");
            if !self.copy_local_resource_region(mem, region) {
                return LocalResourceCopyResult::Invalid;
            }
        }
        LocalResourceCopyResult::Copied { regions }
    }

    pub(crate) fn copy_local_resource_region(
        &mut self,
        mem: &dyn GuestMemoryMut,
        region: LocalResourceCopyRegion,
    ) -> bool {
        let Some(dst_info) = self.resource_3d_info.get(&region.dst_resource_id).copied() else {
            return false;
        };
        let Some(src_info) = self.resource_3d_info.get(&region.src_resource_id).copied() else {
            return false;
        };
        let Some(dst_backing) = self.local_3d_backing.get(&region.dst_resource_id) else {
            return false;
        };
        let Some(src_backing) = self.local_3d_backing.get(&region.src_resource_id) else {
            return false;
        };
        let Some(row_bytes) = usize::try_from(region.width)
            .ok()
            .and_then(|width| width.checked_mul(4))
        else {
            return false;
        };
        self.local_copy_scratch.resize(row_bytes, 0);

        let mut cursor = BackingWriteCursor::default();
        for row in 0..region.height {
            let Some(src_offset) = resource_32bpp_offset(
                src_info.width,
                region.src_x,
                region.src_y.saturating_add(row),
            ) else {
                return false;
            };
            let Some(dst_offset) = resource_32bpp_offset(
                dst_info.width,
                region.dst_x,
                region.dst_y.saturating_add(row),
            ) else {
                return false;
            };
            if !read_scattered_backing_into(
                mem,
                src_backing,
                src_offset,
                &mut self.local_copy_scratch,
            ) || !write_scattered_backing(
                mem,
                dst_backing,
                dst_offset,
                &self.local_copy_scratch,
                &mut cursor,
            ) {
                return false;
            }
        }
        true
    }
}

/// PIPE_RESOURCE_SET_TYPE of a one-plane blob.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct TypedBlob {
    format: u32,
    width: u32,
    height: u32,
    stride: u32,
    offset: u32,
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

/// `None`: not handled.
pub(crate) fn row_conversion(src: u32, dst: u32) -> Option<RowConversion> {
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
    /// The Windows KMD's redirected blt present: a HOST3D blob copied into a
    /// guest-backed surface the renderer never saw. `None`: not that.
    pub(crate) fn present_blob_to_local(
        &mut self,
        mem: Option<&dyn GuestMemoryMut>,
        cmdbuf: &[u8],
        ctx_id: u32,
    ) -> Option<bool> {
        let word = |at: usize| read_le_u32(cmdbuf, at * 4);
        let attached = |gpu: &Self, id| {
            gpu.ctx_resources
                .get(&ctx_id)
                .is_some_and(|ids| ids.contains(&id))
        };
        if cmdbuf.len() == 44 && word(0)? == SET_TYPE_ONE_PLANE {
            let id = word(1)?;
            let blob = self.blob_resources.get(&id)?;
            if blob.blob_mem != VIRTIO_GPU_BLOB_MEM_HOST3D || !attached(self, id) {
                return None;
            }
            let typed = TypedBlob {
                format: word(2)?,
                width: word(4)?,
                height: word(5)?,
                stride: word(9)?,
                offset: word(10)?,
            };
            let bytes = row_conversion(typed.format, 2)?.source_bytes_per_pixel();
            let row = u64::from(typed.width) * u64::from(bytes);
            // Guest values: only this sum can exceed u64.
            let end = (u64::from(typed.height.checked_sub(1)?) * u64::from(typed.stride))
                .checked_add(u64::from(typed.offset) + row)?;
            if row > u64::from(typed.stride) || end > blob.size {
                return None;
            }
            self.typed_blobs.insert(id, typed);
            return Some(true);
        }
        if cmdbuf.is_empty() || cmdbuf.len() % VIRGL_RESOURCE_COPY_REGION_BYTES != 0 {
            return None;
        }
        let mut regions = Vec::new();
        for command in cmdbuf.chunks_exact(VIRGL_RESOURCE_COPY_REGION_BYTES) {
            let r = parse_local_resource_copy_region(command)?;
            let src = *self.typed_blobs.get(&r.src_resource_id)?;
            self.local_3d_backing.get(&r.dst_resource_id)?;
            if !attached(self, r.src_resource_id) || !attached(self, r.dst_resource_id) {
                return None;
            }
            regions.push((r, src));
        }
        Some(mem.is_some_and(|mem| {
            regions
                .iter()
                .all(|(r, src)| self.copy_blob_region(mem, *r, *src))
        }))
    }

    fn copy_blob_region(
        &mut self,
        mem: &dyn GuestMemoryMut,
        r: LocalResourceCopyRegion,
        src: TypedBlob,
    ) -> bool {
        let Some(dst) = self.resource_3d_info.get(&r.dst_resource_id).copied() else {
            return false;
        };
        let Some(conversion) = row_conversion(src.format, dst.format) else {
            return false;
        };
        let fits = |at: u32, len: u32, max: u32| {
            len != 0 && at.checked_add(len).is_some_and(|end| end <= max)
        };
        if !fits(r.src_x, r.width, src.width)
            || !fits(r.src_y, r.height, src.height)
            || !fits(r.dst_x, r.width, dst.width)
            || !fits(r.dst_y, r.height, dst.height)
        {
            return false;
        }
        let Some(mapped) = self.scanout_map_blob(r.src_resource_id) else {
            return false;
        };
        let bytes = conversion.source_bytes_per_pixel() as usize;
        let row_bytes = r.width as usize * bytes;
        let mut scratch = std::mem::take(&mut self.local_copy_scratch);
        let mut cursor = BackingWriteCursor::default();
        let backing = &self.local_3d_backing[&r.dst_resource_id];
        let copied = !mapped.host_ptr.is_null() && {
            // SAFETY: the mapping lives until the unmap below.
            let pixels = unsafe { std::slice::from_raw_parts(mapped.host_ptr, mapped.size) };
            (0..r.height).all(|y| {
                let at = src.offset as usize
                    + (r.src_y + y) as usize * src.stride as usize
                    + r.src_x as usize * bytes;
                let Some(row) = pixels.get(at..at + row_bytes) else {
                    return false;
                };
                let row = conversion.apply(row, &mut scratch);
                resource_32bpp_offset(dst.width, r.dst_x, r.dst_y + y)
                    .is_some_and(|to| write_scattered_backing(mem, backing, to, row, &mut cursor))
            })
        };
        self.local_copy_scratch = scratch;
        self.scanout_unmap_blob(r.src_resource_id);
        copied
    }
}
