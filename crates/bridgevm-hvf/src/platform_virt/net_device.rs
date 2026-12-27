//! virtio-net runtime: RX pumping, stats, and its MSI-X and modern BAR handlers.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::net_nat::NatStats;
use crate::virtio_net::VirtioNetStats;
use crate::virtio_net::VirtioPciNet;

impl VirtPlatform {
    pub fn virtio_net_stats(&self) -> Option<VirtioNetStats> {
        self.virtio_net.as_ref().map(VirtioPciNet::stats)
    }

    pub fn virtio_net_nat_stats(&self) -> Option<NatStats> {
        self.virtio_net
            .as_ref()
            .and_then(|dev| dev.backend().nat_stats())
    }

    /// Set the cable for this helper launch. A delayed resume replug cannot override it.
    /// Returns false only when this VM has no virtio-net device.
    pub fn set_virtio_net_connected(&mut self, connected: bool) -> bool {
        let Some(dev) = self.virtio_net.as_mut() else {
            return false;
        };
        if dev.cable_connected != connected {
            dev.cable_connected = connected;
            dev.backend_mut().set_connected(connected);
        }
        self.set_virtio_net_link(connected);
        true
    }

    /// Temporarily cycle carrier on resume without changing the user's cable choice.
    pub fn set_virtio_net_link(&mut self, up: bool) {
        if let Some(dev) = self.virtio_net.as_mut() {
            dev.set_link(up);
        }
        self.flush_virtio_net_pending_msix();
    }

    pub fn poll_virtio_net(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let Some(dev) = self.virtio_net.as_mut() else {
            return false;
        };
        dev.poll_host_sockets();
        // Every poll may enqueue an unbounded batch of frames from drained
        // host sockets, so delivering a single frame per poll lets the shared
        // reply queue grow without bound under bulk host->guest traffic and
        // starves newer connections behind it (live guest fetches collapsed
        // below curl's 1000 B/s abort threshold). Drain a bounded burst; the
        // loop also stops as soon as the guest has no free RX descriptor.
        const RX_BURST_FRAMES: usize = 256;
        let mut delivered = false;
        for _ in 0..RX_BURST_FRAMES {
            if !dev.pump_receive(mem) {
                break;
            }
            delivered = true;
        }
        if delivered {
            self.flush_virtio_net_pending_msix();
        }
        delivered
    }

    pub(crate) fn virtio_net_msix_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        let Some(dev) = self.virtio_net.as_mut() else {
            return MmioOutcome::KnownUnimplemented("virtio-net-pci");
        };
        let result = dev.msix_bar_access(offset, op);
        self.flush_virtio_net_pending_msix();
        result
    }

    pub(crate) fn virtio_net_access(
        &mut self,
        offset: u64,
        op: MmioOp,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        let Some(dev) = self.virtio_net.as_mut() else {
            return MmioOutcome::KnownUnimplemented("virtio-net-pci");
        };
        let result = dev.access(offset, op, mem);
        self.flush_virtio_net_pending_msix();
        result
    }
}
