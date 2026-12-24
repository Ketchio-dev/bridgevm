//! Split virtqueues: checked access to the rings and descriptors the guest configured.

use crate::fwcfg::GuestMemoryMut;
use std::sync::atomic::{fence, Ordering};
pub(crate) const DESC_SIZE: u64 = 16;
pub(crate) const DESC_F_NEXT: u16 = 1;
pub(crate) const DESC_F_WRITE: u16 = 2;
/// One split-ring descriptor as the guest wrote it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Descriptor {
    pub(crate) addr: u64,
    pub(crate) len: u32,
    pub(crate) flags: u16,
    pub(crate) next: u16,
}
impl Descriptor {
    pub(crate) fn read(mem: &dyn GuestMemoryMut, gpa: u64) -> Option<Self> {
        let mut bytes = [0u8; DESC_SIZE as usize];
        if !mem.read_into(gpa, &mut bytes) {
            return None;
        }
        Some(Self {
            addr: u64::from_le_bytes(bytes[0..8].try_into().unwrap()),
            len: u32::from_le_bytes(bytes[8..12].try_into().unwrap()),
            flags: u16::from_le_bytes(bytes[12..14].try_into().unwrap()),
            next: u16::from_le_bytes(bytes[14..16].try_into().unwrap()),
        })
    }
}
/// The driver's `avail.idx`. The ring entries and descriptors it publishes are
/// read after it, and Arm may otherwise read them first: a new index with a
/// stale entry (QEMU's virtqueue_num_heads: smp_rmb after the index).
pub(crate) fn read_avail_idx(mem: &dyn GuestMemoryMut, driver: u64) -> Option<u16> {
    let idx = read_u16_at(mem, driver, 2)?;
    fence(Ordering::Acquire);
    Some(idx)
}
pub(crate) fn read_u16_at(mem: &dyn GuestMemoryMut, base: u64, offset: u64) -> Option<u16> {
    let address = base.checked_add(offset)?;
    address.checked_add(2)?;
    let mut bytes = [0; 2];
    mem.read_into(address, &mut bytes)
        .then(|| u16::from_le_bytes(bytes))
}
pub(crate) fn read_descriptor<T>(
    mem: &dyn GuestMemoryMut,
    base: u64,
    index: u16,
    read: impl FnOnce(&dyn GuestMemoryMut, u64) -> Option<T>,
) -> Option<T> {
    let address = base.checked_add(u64::from(index) * DESC_SIZE)?;
    address.checked_add(DESC_SIZE)?;
    read(mem, address)
}
/// The chain starting at `head` in the `size`-entry table at `desc`. False,
/// with `out` empty, for a head or link outside the table, an unreadable
/// descriptor, or a chain longer than the table.
pub(crate) fn descriptor_chain_into(
    mem: &dyn GuestMemoryMut,
    desc: u64,
    size: u16,
    head: u16,
    out: &mut Vec<Descriptor>,
) -> bool {
    out.clear();
    if head >= size {
        return false;
    }
    let mut index = head;
    for _ in 0..size {
        let Some(descriptor) = read_descriptor(mem, desc, index, Descriptor::read) else {
            out.clear();
            return false;
        };
        let has_next = descriptor.flags & DESC_F_NEXT != 0;
        out.push(descriptor);
        if !has_next {
            return true;
        }
        index = descriptor.next;
        if index >= size {
            out.clear();
            return false;
        }
    }
    out.clear();
    false
}
/// Publishes a used element, then the index that names it.
pub(crate) fn write_used(mem: &mut dyn GuestMemoryMut, base: u64, size: u16, id: u16, len: u32) {
    if size == 0 || base == 0 {
        return;
    }
    let Some(used) = read_u16_at(mem, base, 2) else {
        return;
    };
    let offset = 4 + u64::from(used % size) * 8;
    if base.checked_add(offset + 8).is_none() {
        return;
    }
    let element = base + offset;
    if mem.write_bytes(element, &u32::from(id).to_le_bytes())
        && mem.write_bytes(element + 4, &len.to_le_bytes())
    {
        // The guest reads the ring on another core and Arm reorders stores:
        // the element, and the buffer it names, must be visible before the
        // index (QEMU's virtqueue_flush: smp_wmb before vring_used_idx_set).
        fence(Ordering::Release);
        let _ = mem.write_bytes(base + 2, &used.wrapping_add(1).to_le_bytes());
    }
}

/// Entries published since `last_avail_idx`, at most the whole ring whatever
/// index the guest wrote.
pub(crate) fn pending_entries(last_avail_idx: u16, avail_idx: u16, queue_size: u16) -> u16 {
    avail_idx.wrapping_sub(last_avail_idx).min(queue_size)
}

pub(crate) fn clamp_u16(value: u64, max: u16) -> u16 {
    value.min(u64::from(max)) as u16
}

#[cfg(test)]
#[path = "virtio_queue_overflow_tests.rs"]
mod overflow_tests;
