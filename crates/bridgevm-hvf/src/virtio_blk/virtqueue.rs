//! Descriptor chain walking, the avail-ring consumption loop, and used-ring publish.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_queue::{pending_entries, read_avail_idx, read_u16_at, write_used};

#[cfg(test)]
pub(crate) fn read_u16(mem: &dyn GuestMemoryMut, gpa: u64) -> Option<u16> {
    let mut bytes = [0u8; 2];
    if !mem.read_into(gpa, &mut bytes) {
        return None;
    }
    Some(u16::from_le_bytes(bytes))
}

impl VirtioMmioBlock {
    pub(crate) fn process_queue(&mut self, mem: &mut dyn GuestMemoryMut) {
        if !self.queue_ready || self.queue_num == 0 || self.queue_desc == 0 {
            return;
        }
        let Some(avail_idx) = read_avail_idx(mem, self.queue_driver) else {
            return;
        };
        let mut descs = std::mem::take(&mut self.descriptor_scratch);
        let mut read_buf = std::mem::take(&mut self.read_scratch);
        for _ in 0..pending_entries(self.last_avail_idx, avail_idx, self.queue_num) {
            let ring_off = 4 + u64::from(self.last_avail_idx % self.queue_num) * 2;
            let Some(head) = read_u16_at(mem, self.queue_driver, ring_off) else {
                break;
            };
            let completion = self.process_descriptor_chain(mem, head, &mut descs, &mut read_buf);
            write_used(
                mem,
                self.queue_device,
                self.queue_num,
                head,
                completion.written_len,
            );
            self.last_avail_idx = self.last_avail_idx.wrapping_add(1);
            self.interrupt_status |= 1;
        }
        descs.clear();
        read_buf.clear();
        self.descriptor_scratch = descs;
        self.read_scratch = read_buf;
    }
}

#[cfg(test)]
#[path = "queue_overflow_tests.rs"]
mod queue_overflow_tests;
