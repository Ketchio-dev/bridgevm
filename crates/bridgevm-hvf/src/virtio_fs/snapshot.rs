//! Checkpoint save and restore. A suspended VM keeps its open files by name.

use super::*;
use crate::checkpoint::{StateReader, StateWriter};

impl VirtioPciFs {
    /// After [`Self::finish_requests`].
    pub fn snapshot_state(&self) -> Vec<u8> {
        let pci = &self.device.pci;
        let mut out = StateWriter::new();
        out.write_u32(1);
        out.write_u32(pci.device_features_sel);
        out.write_u32(pci.driver_features_sel);
        out.write_u32(pci.driver_features[0]);
        out.write_u32(pci.driver_features[1]);
        out.write_u16(pci.config_msix_vector);
        out.write_u32(pci.queue_sel);
        out.write_u8(pci.pending_msix_queue_bits);
        out.write_u32(pci.status);
        out.write_u32(pci.interrupt_status);
        for queue in &pci.queues {
            out.write_u16(queue.size);
            out.write_bool(queue.ready);
            out.write_bool(queue.pending_msix);
            out.write_u64(queue.desc);
            out.write_u64(queue.driver);
            out.write_u64(queue.device);
            out.write_u16(queue.msix_vector);
            out.write_u16(queue.last_avail_idx);
        }
        out.write_blob(&self.msix.snapshot_state());
        // Nothing is under way, so the thread answers at once.
        out.write_blob(&self.device.worker.save(SUSPEND_WAIT).unwrap_or_default());
        out.into_inner()
    }

    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = StateReader::new(data);
        assert_eq!(
            input.read_u32(),
            1,
            "unsupported virtio-fs snapshot version"
        );
        let pci = &mut self.device.pci;
        pci.device_features_sel = input.read_u32();
        pci.driver_features_sel = input.read_u32();
        pci.driver_features = [input.read_u32(), input.read_u32()];
        pci.config_msix_vector = input.read_u16();
        pci.queue_sel = input.read_u32();
        pci.pending_msix_queue_bits = input.read_u8();
        pci.status = input.read_u32();
        pci.interrupt_status = input.read_u32();
        for queue in &mut pci.queues {
            queue.size = input.read_u16();
            queue.ready = input.read_bool();
            queue.pending_msix = input.read_bool();
            queue.desc = input.read_u64();
            queue.driver = input.read_u64();
            queue.device = input.read_u64();
            queue.msix_vector = input.read_u16();
            queue.last_avail_idx = input.read_u16();
        }
        self.msix.restore_state(&input.read_blob());
        let folder = input.read_blob();
        self.device.worker.restore(folder, self.device.resets);
        self.device.left = true;
        input.finish();
    }
}
