//! LZ4 blocks for a Mac suspend. Independent blocks let the workers write
//! straight to disk without holding a second copy of the guest's memory.
//! Each entry after the device state is a file offset and byte count. Zero
//! means the block was all zero, a full count means the bytes are verbatim.

use super::{in_parallel, invalid, is_zero, File, FileExt, RAM_OFFSET, THREADS};
use std::io;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

pub(super) const MAGIC: [u8; 8] = *b"BVMSUSP2";
const BLOCK: usize = 1 << 20;
const ENTRY: usize = 12;
const LZ4_RAW: u32 = 0x101; // COMPRESSION_LZ4_RAW in compression.h

// Unlike the sparse copy, compression and decompression are CPU bound.
fn workers() -> usize {
    std::thread::available_parallelism().map_or(THREADS, usize::from)
}

#[link(name = "compression")]
unsafe extern "C" {
    fn compression_encode_buffer(
        dst: *mut u8,
        dst_size: usize,
        src: *const u8,
        src_size: usize,
        scratch: *mut std::ffi::c_void,
        algorithm: u32,
    ) -> usize;
    fn compression_decode_buffer(
        dst: *mut u8,
        dst_size: usize,
        src: *const u8,
        src_size: usize,
        scratch: *mut std::ffi::c_void,
        algorithm: u32,
    ) -> usize;
}

pub(super) fn write(
    file: &File,
    ram: &[u8],
    state: &mut Vec<u8>,
    progress: &(impl Fn(u8) + Sync),
) -> io::Result<u64> {
    let next = AtomicU64::new(RAM_OFFSET);
    let done = AtomicUsize::new(0);
    let count = ram.len().div_ceil(BLOCK);
    let step = count.div_ceil(20);
    let start = state.len();
    state.resize(start + count * ENTRY, 0);
    let pieces = count.div_ceil(workers()).max(1);
    in_parallel(
        state[start..].chunks_mut(pieces * ENTRY),
        |worker, entries| {
            let mut buf = vec![0; BLOCK];
            for (i, entry) in entries.chunks_exact_mut(ENTRY).enumerate() {
                let at = (worker * pieces + i) * BLOCK;
                let block = &ram[at..(at + BLOCK).min(ram.len())];
                if !is_zero(block) {
                    let data = compress(block, &mut buf);
                    let offset = next.fetch_add(data.len() as u64, Ordering::Relaxed);
                    file.write_all_at(data, offset)?;
                    entry[..8].copy_from_slice(&offset.to_le_bytes());
                    entry[8..].copy_from_slice(&(data.len() as u32).to_le_bytes());
                }
                let n = done.fetch_add(1, Ordering::Relaxed) + 1;
                if n < count && n % step == 0 {
                    progress((n * 100 / count) as u8);
                }
            }
            Ok(())
        },
    )?;
    Ok(next.into_inner())
}

fn compress<'a>(block: &'a [u8], buf: &'a mut [u8]) -> &'a [u8] {
    debug_assert!(!block.is_empty() && block.len() <= buf.len());
    // SAFETY: distinct in-bounds slices, scratch space allocated by the system.
    let n = unsafe {
        compression_encode_buffer(
            buf.as_mut_ptr(),
            block.len() - 1,
            block.as_ptr(),
            block.len(),
            std::ptr::null_mut(),
            LZ4_RAW,
        )
    };
    // No saving, or the encoder couldn't allocate scratch: keep the original bytes.
    if n == 0 {
        block
    } else {
        &buf[..n]
    }
}

#[derive(Debug)]
pub(super) struct Index(Vec<u8>);

impl Index {
    pub(super) fn take(state: &mut Vec<u8>, ram_len: u64, end: u64) -> io::Result<Self> {
        let count = ram_len.div_ceil(BLOCK as u64);
        let at = (state.len() as u64)
            .checked_sub(count * ENTRY as u64)
            .ok_or_else(|| invalid("missing suspend block index"))?;
        let entries = state.split_off(at as usize);
        let mut spans = Vec::new();
        for (i, entry) in entries.chunks_exact(ENTRY).enumerate() {
            let (offset, n) = location(entry);
            let left = ram_len - (i * BLOCK) as u64;
            if n > BLOCK || n as u64 > left || (n == 0 && offset != 0) {
                return Err(invalid("invalid suspend block"));
            }
            if n != 0 {
                spans.push((offset, n));
            }
        }
        // Concurrent writers may finish in any order, but their extents
        // cover the payload exactly once. A sum alone misses duplicate offsets.
        spans.sort_unstable();
        let mut next = RAM_OFFSET;
        for (offset, n) in spans {
            if offset != next {
                return Err(invalid("gap or overlap in suspended memory"));
            }
            next += n as u64;
        }
        if next != end {
            return Err(invalid("suspended memory length disagrees with its index"));
        }
        Ok(Self(entries))
    }

    pub(super) fn read(&self, file: &File, ram: &mut [u8]) -> io::Result<()> {
        let piece = ram.len().div_ceil(workers()).max(1).next_multiple_of(BLOCK);
        in_parallel(ram.chunks_mut(piece), |worker, part| {
            let mut buf = vec![0; BLOCK];
            let mut decoded = vec![0; BLOCK + 1];
            let first = worker * (piece / BLOCK);
            for (dest, entry) in part
                .chunks_mut(BLOCK)
                .zip(self.0[first * ENTRY..].chunks_exact(ENTRY))
            {
                let (offset, n) = location(entry);
                if n == 0 {
                    continue; // the guest RAM is already zero
                }
                if n == dest.len() {
                    file.read_exact_at(dest, offset)?;
                    continue;
                }
                file.read_exact_at(&mut buf[..n], offset)?;
                // A full destination can mean truncation. Leave room for one extra byte.
                // SAFETY: both sizes fit the distinct buffers, including that extra byte.
                let size = unsafe {
                    compression_decode_buffer(
                        decoded.as_mut_ptr(),
                        dest.len() + 1,
                        buf.as_ptr(),
                        n,
                        std::ptr::null_mut(),
                        LZ4_RAW,
                    )
                };
                if size != dest.len() {
                    return Err(invalid("damaged suspended memory"));
                }
                dest.copy_from_slice(&decoded[..size]);
            }
            Ok(())
        })
    }
}

fn location(entry: &[u8]) -> (u64, usize) {
    let offset = u64::from_le_bytes(entry[..8].try_into().unwrap());
    let n = u32::from_le_bytes(entry[8..].try_into().unwrap());
    (offset, n as usize)
}
