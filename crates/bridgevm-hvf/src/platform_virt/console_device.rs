//! virtio-console host-agent plumbing and its BAR handlers.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_console::VirtioConsoleStats;
use crate::virtio_console::VirtioPciConsole;

impl VirtPlatform {
    /// Not part of the device config: a suspended VM's file compares that text.
    pub fn use_qemu_guest_agent_port(&mut self) {
        if let Some(dev) = self.virtio_console.as_mut() {
            dev.use_qemu_guest_agent_port();
        }
    }

    pub fn virtio_console_stats(&self) -> Option<VirtioConsoleStats> {
        self.virtio_console.as_ref().map(VirtioPciConsole::stats)
    }

    pub fn virtio_console_agent_send(&mut self, data: &[u8], mem: &mut dyn GuestMemoryMut) {
        let Some(dev) = self.virtio_console.as_mut() else {
            return;
        };
        dev.agent_send(data);
        dev.poll(mem);
        self.flush_virtio_console_pending_msix();
    }

    pub fn virtio_console_agent_drain_inbound_into(&mut self, out: &mut Vec<u8>) {
        let Some(dev) = self.virtio_console.as_mut() else {
            return;
        };
        dev.drain_inbound_into(out);
    }

    pub fn poll_virtio_console(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let Some(dev) = self.virtio_console.as_mut() else {
            return false;
        };
        let progressed = dev.poll(mem);
        if progressed {
            self.flush_virtio_console_pending_msix();
        }
        progressed
    }

    pub(crate) fn virtio_console_msix_access(&mut self, offset: u64, op: MmioOp) -> MmioOutcome {
        let Some(dev) = self.virtio_console.as_mut() else {
            return MmioOutcome::KnownUnimplemented("virtio-console-pci");
        };
        let result = dev.msix_bar_access(offset, op);
        self.flush_virtio_console_pending_msix();
        result
    }

    pub(crate) fn virtio_console_access(
        &mut self,
        offset: u64,
        op: MmioOp,
        mem: &mut dyn GuestMemoryMut,
    ) -> MmioOutcome {
        let Some(dev) = self.virtio_console.as_mut() else {
            return MmioOutcome::KnownUnimplemented("virtio-console-pci");
        };
        let result = dev.access(offset, op, mem);
        dev.poll(mem);
        self.flush_virtio_console_pending_msix();
        result
    }
}
