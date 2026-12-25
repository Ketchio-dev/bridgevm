//! Queue-doorbell and host-poll dispatch into the per-queue handlers.

use super::poll::DRIVER_OK;
use super::*;
use crate::fwcfg::GuestMemoryMut;

impl VirtioConsole {
    pub(crate) fn notify_queue(&mut self, queue_index: u16, mem: &mut dyn GuestMemoryMut) {
        if let Some(queue) = self.pci.queues.get_mut(usize::from(queue_index)) {
            queue.counters.notify_count = queue.counters.notify_count.saturating_add(1);
        }
        if self.pci.status & DRIVER_OK == 0 {
            return;
        }
        match usize::from(queue_index) {
            QUEUE_CONTROL_RX => {
                // Only drain what is genuinely queued. We must NOT synthesize a
                // PORT_OPEN re-assert here: delivering one makes vioser consume
                // and refill the control-RX ring, which kicks this very queue,
                // which would re-assert again -> a self-sustaining MSI-X storm
                // that livelocks the guest. Re-assertion is driven only by the
                // bounded triggers (agent_send heartbeat, PORT_READY epoch).
                self.flush_pending_control(mem);
            }
            QUEUE_CONTROL_TX => {
                self.process_control_tx_queue(mem);
                self.flush_pending_control(mem);
            }
            QUEUE_AGENT_RX => {
                self.deliver_agent_rx(mem);
            }
            QUEUE_AGENT_TX => {
                self.process_agent_tx_queue(mem);
            }
            QUEUE_CLIPBOARD_RX if self.clipboard_port => {
                self.deliver_clipboard_rx(mem);
            }
            QUEUE_CLIPBOARD_TX if self.clipboard_port => {
                self.process_port_tx_queue(QUEUE_CLIPBOARD_TX, mem);
            }
            _ => {}
        }
    }
}
