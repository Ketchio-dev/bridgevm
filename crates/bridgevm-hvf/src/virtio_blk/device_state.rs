//! The read-only block device behind the PCI function, and its reset.

use super::*;
use std::io;
use std::path::Path;

#[derive(Debug)]
pub struct VirtioBlock {
    pub(crate) backend: RawFileBackend,
    pub(crate) device_features_sel: u32,
    pub(crate) driver_features_sel: u32,
    pub(crate) driver_features: [u32; 2],
    pub(crate) guest_page_size: u32,
    pub(crate) queue_sel: u32,
    pub(crate) queue_num: u16,
    pub(crate) queue_align: u32,
    pub(crate) queue_ready: bool,
    pub(crate) queue_desc: u64,
    pub(crate) queue_driver: u64,
    pub(crate) queue_device: u64,
    pub(crate) status: u32,
    pub(crate) interrupt_status: u32,
    pub(crate) last_avail_idx: u16,
    pub(crate) descriptor_scratch: Vec<Descriptor>,
    pub(crate) read_scratch: Vec<u8>,
}

impl VirtioBlock {
    pub fn open_read_only(path: impl AsRef<Path>) -> io::Result<Self> {
        Ok(Self {
            backend: RawFileBackend::open(path)?,
            device_features_sel: 0,
            driver_features_sel: 0,
            driver_features: [0; 2],
            guest_page_size: 4096,
            queue_sel: 0,
            queue_num: 0,
            queue_align: 4096,
            queue_ready: false,
            queue_desc: 0,
            queue_driver: 0,
            queue_device: 0,
            status: 0,
            interrupt_status: 0,
            last_avail_idx: 0,
            descriptor_scratch: Vec::new(),
            read_scratch: Vec::new(),
        })
    }

    pub fn len(&self) -> u64 {
        self.backend.len
    }

    pub fn is_empty(&self) -> bool {
        self.backend.len == 0
    }

    pub fn interrupt_line_level(&self) -> bool {
        self.interrupt_status != 0
    }

    pub fn reset_runtime_state(&mut self) {
        self.reset_queue();
        self.status = 0;
        self.descriptor_scratch.clear();
        self.read_scratch.clear();
    }
}
