//! VirtioPciBlock: a virtio 1.x driver (Linux) on the shared transport in BAR4,
//! EDK2's legacy driver on the I/O BAR. Both run requests through the MMIO core.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::msix::{MsixMessage, MsixTable};
use crate::pcie::VIRTIO_BLK_MSIX_PBA_OFFSET;
use crate::pcie::VIRTIO_BLK_MSIX_TABLE_OFFSET;
use crate::pcie::VIRTIO_BLK_MSIX_VECTOR_COUNT;
use crate::platform_virt::{MmioOp, MmioOutcome};
use std::io;
use std::path::Path;

const DRIVER_OK: u32 = 4;

#[derive(Debug)]
pub struct VirtioPciBlock {
    pub(crate) block: VirtioMmioBlock,
    pub(crate) msix: MsixTable,
    pub(crate) pci: VirtioPciState<(), 1>,
}

impl VirtioPciBlock {
    pub fn open_read_only(path: impl AsRef<Path>) -> io::Result<Self> {
        Ok(Self {
            block: VirtioMmioBlock::open_read_only(path)?,
            msix: MsixTable::new(VIRTIO_BLK_MSIX_VECTOR_COUNT),
            pci: VirtioPciState::new(),
        })
    }

    pub fn stats(&self) -> VirtioMmioBlockStats {
        self.block.stats()
    }

    /// High for the legacy driver, and for a modern one without MSI-X.
    pub fn interrupt_line_level(&self) -> bool {
        self.block.interrupt_line_level()
            || self.pci.interrupt_status != 0
                && self.pci.queues[0].msix_vector == VIRTIO_MSI_NO_VECTOR
    }

    pub fn reset_runtime_state(&mut self) {
        self.block.reset_runtime_state();
        self.pci.reset();
        self.msix = MsixTable::new(VIRTIO_BLK_MSIX_VECTOR_COUNT);
    }

    pub fn access(&mut self, offset: u64, op: MmioOp, mem: &mut dyn GuestMemoryMut) -> MmioOutcome {
        self.pci_access(offset, op, mem)
    }

    pub fn legacy_io_access(
        &mut self,
        offset: u64,
        op: MmioOp,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        match op {
            MmioOp::Read { size } => {
                MmioOutcome::ReadValue(self.block.legacy_pci_io_read(offset, size))
            }
            MmioOp::Write { size, value } => {
                self.block.legacy_pci_io_write(offset, size, value, mem);
                MmioOutcome::WriteAck
            }
        }
    }

    pub fn msix_bar_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        msix_bar_access(
            &mut self.msix,
            VIRTIO_BLK_MSIX_TABLE_OFFSET,
            VIRTIO_BLK_MSIX_PBA_OFFSET,
            offset,
            op,
        )
    }

    /// Raise the queue's vector, or one the table held while masked.
    pub(crate) fn drain_pending_msix_into(
        &mut self,
        function_enabled: bool,
        function_masked: bool,
        out: &mut Vec<MsixMessage>,
    ) {
        let mut msix = std::mem::replace(&mut self.msix, MsixTable::new(1));
        self.drain_msix_into(&mut msix, function_enabled, function_masked, out);
        self.msix = msix;
    }
}

impl VirtioPciDevice<(), 1> for VirtioPciBlock {
    const DEVICE_ID: u32 = DEVICE_ID_BLOCK;
    const QUEUE_MAX: u16 = QUEUE_MAX;

    fn pci(&self) -> &VirtioPciState<(), 1> {
        &self.pci
    }

    fn pci_mut(&mut self) -> &mut VirtioPciState<(), 1> {
        &mut self.pci
    }

    fn offered_features_word(&self, select: u32) -> u32 {
        match select {
            0 => VIRTIO_BLK_F_SEG_MAX | VIRTIO_BLK_F_RO | VIRTIO_BLK_F_BLK_SIZE,
            1 => VIRTIO_F_VERSION_1,
            _ => 0,
        }
    }

    fn reset_device(&mut self) {
        self.pci.reset();
        self.block.reset_queue();
    }

    /// Run the core on the ring this driver set up.
    fn notify(&mut self, queue_index: u16, mem: &mut dyn GuestMemoryMut) {
        if queue_index != 0 || self.pci.status & DRIVER_OK == 0 {
            return;
        }
        let queue = self.pci.queues[0];
        let block = &mut self.block;
        block.queue_ready = queue.ready;
        block.queue_num = queue.effective_size(QUEUE_MAX);
        block.queue_desc = queue.desc;
        block.queue_driver = queue.driver;
        block.queue_device = queue.device;
        block.last_avail_idx = queue.last_avail_idx;
        block.stats.notify_count = block.stats.notify_count.saturating_add(1);
        block.process_queue(mem);
        self.pci.queues[0].last_avail_idx = block.last_avail_idx;
        if std::mem::take(&mut block.interrupt_status) != 0 {
            self.pci.mark_queue_interrupt(0);
        }
    }

    fn config_read(&self, offset: u64, size: u8) -> u64 {
        self.block.config_read(offset, size)
    }
}
