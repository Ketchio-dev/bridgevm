//! Checkpoint save and restore for the MMIO core and the PCI wrapper.

use super::*;

impl VirtioPciBlock {
    pub fn snapshot_state(&self) -> Vec<u8> {
        let mut out = crate::checkpoint::StateWriter::new();
        out.write_u32(2);
        out.write_blob(&self.block.snapshot_state());
        out.write_blob(&self.msix.snapshot_state());
        let (pci, queue) = (&self.pci, &self.pci.queues[0]);
        out.write_u32(pci.device_features_sel);
        out.write_u32(pci.driver_features_sel);
        out.write_u32(pci.driver_features[0]);
        out.write_u32(pci.driver_features[1]);
        out.write_u16(pci.config_msix_vector);
        out.write_u32(pci.queue_sel);
        out.write_u32(pci.status);
        out.write_u32(pci.interrupt_status);
        out.write_u16(queue.size);
        out.write_bool(queue.ready);
        out.write_bool(queue.pending_msix);
        out.write_u64(queue.desc);
        out.write_u64(queue.driver);
        out.write_u64(queue.device);
        out.write_u16(queue.msix_vector);
        out.write_u16(queue.last_avail_idx);
        out.into_inner()
    }

    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = crate::checkpoint::StateReader::new(data);
        let version = input.read_u32();
        assert!(
            matches!(version, 1 | 2),
            "unsupported virtio-pci block snapshot version"
        );
        self.block.restore_state(&input.read_blob());
        self.msix.restore_state(&input.read_blob());
        self.pci.reset();
        // Version 1 had no virtio 1.x registers a driver could have used.
        if version == 2 {
            let pci = &mut self.pci;
            pci.device_features_sel = input.read_u32();
            pci.driver_features_sel = input.read_u32();
            pci.driver_features = [input.read_u32(), input.read_u32()];
            pci.config_msix_vector = input.read_u16();
            pci.queue_sel = input.read_u32();
            pci.status = input.read_u32();
            pci.interrupt_status = input.read_u32();
            let queue = &mut pci.queues[0];
            queue.size = input.read_u16();
            queue.ready = input.read_bool();
            queue.pending_msix = input.read_bool();
            queue.desc = input.read_u64();
            queue.driver = input.read_u64();
            queue.device = input.read_u64();
            queue.msix_vector = input.read_u16();
            queue.last_avail_idx = input.read_u16();
            pci.pending_msix_queue_bits = u8::from(queue.pending_msix);
        }
        input.finish();
    }
}

impl VirtioMmioBlock {
    pub fn snapshot_state(&self) -> Vec<u8> {
        let mut out = crate::checkpoint::StateWriter::new();
        out.write_u32(1);
        out.write_u32(VERSION_LEGACY);
        out.write_u32(self.device_features_sel);
        out.write_u32(self.driver_features_sel);
        out.write_u32(self.driver_features[0]);
        out.write_u32(self.driver_features[1]);
        out.write_u32(self.guest_page_size);
        out.write_u32(self.queue_sel);
        out.write_u16(self.queue_num);
        out.write_u16(0);
        out.write_u32(self.queue_align);
        out.write_bool(self.queue_ready);
        out.write_u8(0);
        out.write_u16(0);
        out.write_u64(self.queue_desc);
        out.write_u64(self.queue_driver);
        out.write_u64(self.queue_device);
        out.write_u32(self.status);
        out.write_u32(self.interrupt_status);
        out.write_u16(self.last_avail_idx);
        out.write_u16(0);
        out.write_u64(0); // once a request count; saved VMs have the field
        out.into_inner()
    }

    pub fn restore_state(&mut self, data: &[u8]) {
        let mut input = crate::checkpoint::StateReader::new(data);
        assert_eq!(
            input.read_u32(),
            1,
            "unsupported virtio-block snapshot version"
        );
        input.read_u32(); // the transport version, once 2 for the PCI device

        self.device_features_sel = input.read_u32();
        self.driver_features_sel = input.read_u32();
        self.driver_features = [input.read_u32(), input.read_u32()];
        self.guest_page_size = input.read_u32();
        self.queue_sel = input.read_u32();
        self.queue_num = input.read_u16();
        assert_eq!(input.read_u16(), 0, "invalid virtio-block snapshot");
        self.queue_align = input.read_u32();
        self.queue_ready = input.read_bool();
        assert_eq!(input.read_u8(), 0, "invalid virtio-block snapshot");
        assert_eq!(input.read_u16(), 0, "invalid virtio-block snapshot");
        self.queue_desc = input.read_u64();
        self.queue_driver = input.read_u64();
        self.queue_device = input.read_u64();
        self.status = input.read_u32();
        self.interrupt_status = input.read_u32();
        self.last_avail_idx = input.read_u16();
        assert_eq!(input.read_u16(), 0, "invalid virtio-block snapshot");
        input.read_u64();

        self.descriptor_scratch.clear();
        self.read_scratch.clear();
        input.finish();
    }
}
