//! The VirtioNet device model, per-queue state, stats, construction and reset.

use super::*;

#[derive(Debug)]
pub struct VirtioNet<B: NetBackend> {
    pub(crate) backend: B,
    pub(crate) stats: VirtioNetStats,
    pub(crate) mac: [u8; 6],
    pub(crate) pci: VirtioPciState<(), QUEUE_COUNT>,
    pub(crate) pending_rx_frame: Option<Vec<u8>>,
    pub(crate) descriptor_scratch: Vec<Descriptor>,
    pub(crate) tx_packet_scratch: Vec<u8>,
    pub(crate) rx_frame_scratch: Vec<u8>,
    /// One log line for the first frame dropped as larger than the guest's receive buffer.
    pub(crate) rx_oversize_reported: bool,
    /// The network cable, as the guest sees it.
    pub(crate) link_up: bool,
    pub(crate) pending_config_change: bool,
}

pub(crate) type VirtioNetQueue = VirtioPciQueue;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct VirtioNetQueueStats {
    pub size: u16,
    pub ready: bool,
    pub desc: u64,
    pub driver: u64,
    pub device: u64,
    pub msix_vector: u16,
    pub notify_off: u16,
    pub last_avail_idx: u16,
    pub pending_msix: bool,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct VirtioNetStats {
    pub notify_count: u64,
    pub tx_count: u64,
    pub rx_count: u64,
    pub tx_bytes: u64,
    pub rx_bytes: u64,
    pub status: u32,
    pub interrupt_status: u32,
    pub driver_features: u64,
    pub pending_rx_frame: bool,
    pub queues: [VirtioNetQueueStats; QUEUE_COUNT],
}

impl<B: NetBackend> VirtioNet<B> {
    pub fn new(backend: B) -> Self {
        Self {
            backend,
            stats: VirtioNetStats::default(),
            mac: DEFAULT_MAC,
            pci: VirtioPciState::new(),
            pending_rx_frame: None,
            descriptor_scratch: Vec::new(),
            tx_packet_scratch: Vec::new(),
            rx_frame_scratch: Vec::new(),
            rx_oversize_reported: false,
            link_up: true,
            pending_config_change: false,
        }
    }

    pub fn backend(&self) -> &B {
        &self.backend
    }

    pub fn backend_mut(&mut self) -> &mut B {
        &mut self.backend
    }

    pub fn stats(&self) -> VirtioNetStats {
        let mut stats = self.stats;
        stats.status = self.pci.status;
        stats.interrupt_status = self.pci.interrupt_status;
        stats.driver_features = self.pci.driver_features_u64();
        stats.pending_rx_frame = self.pending_rx_frame.is_some();
        for (out, queue) in stats.queues.iter_mut().zip(self.pci.queues) {
            *out = VirtioNetQueueStats {
                size: queue.size,
                ready: queue.ready,
                desc: queue.desc,
                driver: queue.driver,
                device: queue.device,
                msix_vector: queue.msix_vector,
                notify_off: queue.notify_off,
                last_avail_idx: queue.last_avail_idx,
                pending_msix: queue.pending_msix,
            };
        }
        stats
    }

    pub fn set_link(&mut self, up: bool) {
        if self.link_up == up {
            return;
        }
        self.link_up = up;
        if !up {
            self.pending_rx_frame = None;
        }
        if self.pci.status & DRIVER_OK != 0 {
            self.pending_config_change = true;
            self.pci.interrupt_status |= 2;
        }
    }

    pub fn interrupt_line_level(&self) -> bool {
        self.pci.interrupt_status != 0
    }

    pub fn reset_runtime_state(&mut self) {
        self.stats = VirtioNetStats::default();
        self.pci.reset();
        self.pending_config_change = false;
        self.pending_rx_frame = None;
        self.descriptor_scratch.clear();
        self.tx_packet_scratch.clear();
        self.rx_frame_scratch.clear();
    }
}
