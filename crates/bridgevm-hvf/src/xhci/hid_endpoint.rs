//! Slot 1's endpoint contexts, and the lifecycle of its two HID interrupt-IN endpoints.
use super::{
    device_context::{read_mem_array, read_mem_u32, read_mem_u64},
    trace::xhci_trace,
    trb::{transfer_event_control, trb_interrupter_target, trb_transfer_length},
    XhciController,
};
use crate::fwcfg::GuestMemoryMut;

// Device context indexes (xHCI 4.5.1).
pub(super) const EP0: u32 = 1;
pub(super) const DCI3: u32 = 3;
pub(super) const DCI5: u32 = 5;

pub(super) const EP_STATE_DISABLED: u32 = 0;
pub(super) const EP_STATE_RUNNING: u32 = 1;
pub(super) const EP_STATE_HALTED: u32 = 2;
pub(super) const EP_STATE_STOPPED: u32 = 3;
const EP_STATE_MASK: u32 = 7;
const EP_TR_DEQUEUE_OFFSET: u64 = 8;
const CONTEXT_POINTER_MASK: u64 = !0x3f;

#[derive(Debug, Clone, Copy, Default)]
pub(super) struct HidEndpoint {
    pub(super) state: u32,
    // Only a Normal TRB actually reached by the transfer engine is pending.
    // Retain its identity across NAKs; do not infer execution from guest memory.
    pub(super) pending: Option<(u64, u32)>,
}

impl XhciController {
    pub(super) fn hid_index(ep: u32) -> Option<usize> {
        match ep {
            DCI3 => Some(0),
            DCI5 => Some(1),
            _ => None,
        }
    }

    /// Slot 1's output context for device context index `dci`; 0 is the slot context itself.
    pub(super) fn output_context(&self, mem: &dyn GuestMemoryMut, dci: u32) -> Option<u64> {
        let entry = (self.dcbaap & CONTEXT_POINTER_MASK).checked_add(8)?;
        let context = read_mem_u64(mem, entry)? & CONTEXT_POINTER_MASK;
        if context == 0 {
            return None;
        }
        context.checked_add(u64::from(dci) * 32)
    }

    pub(super) fn write_output_ep_state(&self, mem: &mut dyn GuestMemoryMut, ep: u32, state: u32) {
        let Some(gpa) = self.output_context(mem, ep) else {
            return;
        };
        if let Some(dword0) = read_mem_u32(mem, gpa) {
            mem.write_bytes(gpa, &((dword0 & !EP_STATE_MASK) | state).to_le_bytes());
        }
    }

    pub(super) fn output_ep_state(&self, mem: &dyn GuestMemoryMut, ep: u32) -> Option<u32> {
        let gpa = self.output_context(mem, ep)?;
        Some(read_mem_u32(mem, gpa)? & EP_STATE_MASK)
    }

    /// Publishes endpoint `ep`'s dequeue pointer in its output context.
    pub(super) fn write_output_dequeue(&mut self, mem: &mut dyn GuestMemoryMut, ep: u32) {
        let (dequeue, dcs) = match ep {
            EP0 => (self.slot1_ep0_dequeue, self.slot1_ep0_dcs),
            DCI3 => {
                self.remember_slot1_dci3_endpoint_state();
                (self.slot1_dci3_dequeue, self.slot1_dci3_dcs)
            }
            _ => (self.slot1_dci5_dequeue, self.slot1_dci5_dcs),
        };
        if let Some(gpa) = self.output_context(mem, ep) {
            let raw = dequeue | u64::from(dcs);
            mem.write_bytes(gpa + EP_TR_DEQUEUE_OFFSET, &raw.to_le_bytes());
        }
    }

    pub(super) fn output_dequeue(&self, mem: &dyn GuestMemoryMut, ep: u32) -> Option<(u64, bool)> {
        let gpa = self.output_context(mem, ep)?;
        let raw = read_mem_u64(mem, gpa + EP_TR_DEQUEUE_OFFSET)?;
        let dequeue = raw & !0xf;
        (dequeue != 0).then_some((dequeue, raw & 1 != 0))
    }

    pub(super) fn disable_output_endpoint(&self, mem: &mut dyn GuestMemoryMut, ep: u32) {
        self.write_output_ep_state(mem, ep, EP_STATE_DISABLED);
        if let Some(gpa) = self.output_context(mem, ep) {
            mem.write_bytes(gpa + EP_TR_DEQUEUE_OFFSET, &[0; 8]);
        }
    }

    /// Starts HID endpoint `ep`'s ring at a raw dequeue pointer (bit 0 is the cycle state).
    pub(super) fn set_hid_ring(&mut self, ep: u32, raw_dequeue: u64) {
        let dequeue = raw_dequeue & !0xf;
        let dcs = raw_dequeue & 1 != 0;
        if ep == DCI3 {
            self.slot1_dci3_dequeue = dequeue;
            self.slot1_dci3_ring_base = dequeue;
            self.slot1_dci3_dcs = dcs;
            self.slot1_dci3_two_entry_queue_rearm = false;
        } else {
            self.slot1_dci5_dequeue = dequeue;
            self.slot1_dci5_ring_base = dequeue;
            self.slot1_dci5_dcs = dcs;
        }
    }

    /// Starts HID endpoint `ep` from the guest's input context when that adds it.
    /// Returns whether it did.
    pub(super) fn capture_hid_input_context(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        input_context: u64,
        ep: u32,
    ) -> bool {
        let added = read_mem_u32(mem, input_context + 4).is_some_and(|add| add & (1 << ep) != 0);
        if !added {
            return false;
        }
        let Some(mut context) = input_context
            .checked_add(u64::from(ep + 1) * 32)
            .and_then(|gpa| read_mem_array::<32>(mem, gpa))
        else {
            xhci_trace!("EP{ep} input context unreadable at {input_context:#x}");
            return false;
        };
        let raw_dequeue = u64::from_le_bytes(context[8..16].try_into().unwrap());
        xhci_trace!("EP{ep} added raw_dequeue={raw_dequeue:#x}");
        self.hid_endpoints[usize::from(ep == DCI5)] = HidEndpoint {
            state: EP_STATE_RUNNING,
            pending: None,
        };
        self.set_hid_ring(ep, raw_dequeue);
        if ep == DCI3 {
            self.remember_slot1_dci3_endpoint_state();
        }
        context[0] = (context[0] & !7) | EP_STATE_RUNNING as u8;
        if let Some(gpa) = self.output_context(mem, ep) {
            mem.write_bytes(gpa, &context);
        }
        true
    }

    pub(super) fn invalidate_slot1_dci3_endpoint_state(&mut self) {
        self.hid_endpoints[0] = HidEndpoint::default();
        self.set_hid_ring(DCI3, 0);
        self.slot1_dci3_last_dequeue = 0;
        self.slot1_dci3_last_dcs = false;
        self.slot1_dci3_last_ring_base = 0;
    }

    pub(super) fn invalidate_slot1_dci5_endpoint_state(&mut self) {
        self.hid_endpoints[1] = HidEndpoint::default();
        self.set_hid_ring(DCI5, 0);
    }

    fn remember_slot1_dci3_endpoint_state(&mut self) {
        if self.slot1_dci3_dequeue != 0 && self.slot1_dci3_ring_base != 0 {
            self.slot1_dci3_last_dequeue = self.slot1_dci3_dequeue;
            self.slot1_dci3_last_dcs = self.slot1_dci3_dcs;
            self.slot1_dci3_last_ring_base = self.slot1_dci3_ring_base;
        }
    }

    pub(super) fn restart_hid(&mut self, mem: &mut dyn GuestMemoryMut, ep: u32) {
        let endpoint = &mut self.hid_endpoints[usize::from(ep == DCI5)];
        if endpoint.state == EP_STATE_STOPPED {
            endpoint.state = EP_STATE_RUNNING;
            self.write_output_ep_state(mem, ep, EP_STATE_RUNNING);
        }
    }

    pub(super) fn stop_hid(&mut self, mem: &mut dyn GuestMemoryMut, ep: u32) -> bool {
        let i = usize::from(ep == DCI5);
        if let Some((gpa, status)) = self.hid_endpoints[i].pending {
            // No bytes were transferred by a NAKed IN. Stopped (26) reports
            // the interrupted TRB and full residual, even for an Event Data TD.
            if !self.post_event_to_interrupter(
                mem,
                trb_interrupter_target(status),
                gpa,
                (26 << 24) | trb_transfer_length(status),
                transfer_event_control(1, ep),
            ) {
                return false;
            }
            self.hid_endpoints[i].pending = None;
        }
        self.hid_endpoints[i].state = EP_STATE_STOPPED;
        self.write_output_dequeue(mem, ep);
        self.write_output_ep_state(mem, ep, EP_STATE_STOPPED);
        true
    }
}
