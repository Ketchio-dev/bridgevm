//! The virtio-MMIO doorbell.

use super::*;
use crate::fwcfg::GuestMemoryMut;

impl VirtioMmioBlock {
    /// Legacy interfaces permit queue use before DRIVER_OK.
    pub(crate) fn notify_mmio_queue(&mut self, queue_index: u64, mem: &mut dyn GuestMemoryMut) {
        if queue_index != 0 {
            return;
        }
        self.stats.notify_count = self.stats.notify_count.saturating_add(1);
        self.process_queue(mem);
    }
}
