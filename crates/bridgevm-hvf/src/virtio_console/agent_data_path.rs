//! The host-to-guest agent byte channel: send buffers, agent RX delivery, agent TX drain.

use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::virtio_queue::pending_entries;

impl VirtioConsole {
    pub fn agent_send(&mut self, data: &[u8]) {
        // Linux says when a program has the port open, and drops what comes
        // before. Without this, a guest with no agent (an installer, the
        // firmware) lets the bytes pile up here.
        if self.port_name == QEMU_GUEST_AGENT_PORT_NAME && !self.ports[1].guest_open {
            return;
        }
        self.host_to_guest.extend(data.iter().copied());
        // Every host->guest send is also a retry heartbeat: if the channel has
        // not been confirmed yet, re-assert PORT_OPEN(host) so a driver whose
        // port stabilized after our initial burst still latches HostConnected.
        // Delivered on the next poll()/control-RX notify; self-terminates once
        // the guest sends any TX byte (see maybe_reassert_host_open).
        self.maybe_reassert_host_open();
    }

    pub(crate) fn deliver_agent_rx(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        // Deliver host->guest bytes into every receive buffer the guest has
        // posted on the agent RX queue, with one interrupt for them all. We intentionally do NOT gate on
        // ports[1].guest_open: the real vioser driver does not reliably emit a
        // guest PORT_OPEN we can observe (its VIOSerialPortCreate can
        // short-circuit), yet it still posts RX buffers once the app opens the
        // port. Gating on an unobservable guest_open deadlocked the channel.
        let mut delivered = false;
        while !self.host_to_guest.is_empty() {
            let (front, back) = self.host_to_guest.as_slices();
            let Some(written) = Self::deliver_partial_slices_to_rx_queue(
                RxQueueDeliveryState {
                    queues: &mut self.pci.queues,
                    pending_msix_queue_bits: &mut self.pci.pending_msix_queue_bits,
                    interrupt_status: &mut self.pci.interrupt_status,
                    descriptor_scratch: &mut self.descriptor_scratch,
                },
                QUEUE_AGENT_RX,
                front,
                back,
                mem,
            ) else {
                break;
            };
            self.host_to_guest.drain(..written);
            delivered = true;
        }
        delivered
    }

    pub(crate) fn process_agent_tx_queue(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let queue_index = QUEUE_AGENT_TX;
        let queue = self.pci.queues[queue_index];
        if !queue.ready || queue.size == 0 || queue.desc == 0 {
            return false;
        }
        let Some(avail_idx) = read_avail_idx(mem, queue.driver) else {
            return false;
        };
        self.pci.queues[queue_index].counters.last_avail_seen = avail_idx;
        let mut progressed = false;
        let mut descs = std::mem::take(&mut self.descriptor_scratch);
        let mut bytes = std::mem::take(&mut self.read_scratch);
        for _ in 0..pending_entries(queue.last_avail_idx, avail_idx, queue.size) {
            if !self.host_inbound_has_room() {
                break;
            }
            let last_avail_idx = self.pci.queues[queue_index].last_avail_idx;
            let ring_off = 4 + u64::from(last_avail_idx % queue.size) * 2;
            let Some(head) = read_u16(mem, queue.driver, ring_off) else {
                break;
            };
            if Self::read_chain_into(
                mem,
                &queue,
                head,
                &mut descs,
                &mut bytes,
                MAX_AGENT_MESSAGE_LEN,
            ) {
                // Any guest TX proves vioser latched HostConnected (its
                // WillWriteBlock gate blocks writes until then), so we can stop
                // re-asserting PORT_OPEN from here on.
                if !bytes.is_empty() {
                    self.agent_connected_confirmed = true;
                }
                self.host_inbound.extend_from_slice(&bytes);
            } else {
                self.agent_tx_dropped += 1;
                let dropped = self.agent_tx_dropped;
                if dropped <= 8 || dropped.is_power_of_two() {
                    let total: u64 = descs.iter().map(|desc| u64::from(desc.len)).sum();
                    crate::host_log::err(format_args!(
                        "virtio-console: dropped guest agent write {} ({total} bytes in {} descriptors; the limit is {MAX_AGENT_MESSAGE_LEN})",
                        dropped,
                        descs.len()
                    ));
                }
            }
            write_used(mem, queue.device, queue.size, head, 0);
            self.pci.queues[queue_index].last_avail_idx = last_avail_idx.wrapping_add(1);
            self.pci.queues[queue_index].counters.used_produced = self.pci.queues[queue_index]
                .counters
                .used_produced
                .saturating_add(1);
            self.pci.mark_queue_interrupt(queue_index);
            progressed = true;
        }
        descs.clear();
        bytes.clear();
        self.descriptor_scratch = descs;
        self.read_scratch = bytes;
        if progressed {
            self.notify_agent_inbound();
        }
        progressed
    }
}
