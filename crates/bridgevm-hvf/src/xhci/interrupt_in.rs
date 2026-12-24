use crate::fwcfg::GuestMemoryMut;

use super::{
    dci3_rearm::Dci3RearmPolicy,
    hid_endpoint::{DCI3, EP_STATE_HALTED},
    setup_input_report::{HID_BOOT_KEYBOARD_NO_KEY_REPORT, HID_BOOT_KEYBOARD_REPORT_LEN},
    trace::xhci_trace,
    trb::{
        read_chained_event_data, read_trb, trb_transfer_length, trb_type, Trb,
        MAX_LINK_TRBS_PER_DOORBELL, TRB_LINK_TOGGLE_CYCLE, TRB_SIZE, TRB_TYPE_LINK,
        TRB_TYPE_NORMAL,
    },
    XhciController,
};

impl XhciController {
    pub(crate) fn process_queued_dci3_input(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        self.process_dci3_interrupt_in_transfer_with_rearm(mem, Dci3RearmPolicy::ReusableQueueDrain)
    }

    pub(super) fn process_dci3_interrupt_in_transfer_after_doorbell(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
    ) -> bool {
        self.process_dci3_interrupt_in_transfer_with_rearm(mem, Dci3RearmPolicy::AfterDoorbell)
    }

    fn process_dci3_interrupt_in_transfer_with_rearm(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        policy: Dci3RearmPolicy,
    ) -> bool {
        if self.hid_endpoints[0].state >= EP_STATE_HALTED {
            return false;
        }
        for _ in 0..MAX_LINK_TRBS_PER_DOORBELL {
            if self.slot1_dci3_dequeue == 0 {
                if self.reacquire_slot1_dci3_from_output_context_if_ready(mem) {
                    continue;
                }
                return false;
            }
            let ready = read_trb(mem, self.slot1_dci3_dequeue)
                .filter(|trb| trb.has_cycle(self.slot1_dci3_dcs));
            match ready {
                Some(link) if trb_type(link.control) == TRB_TYPE_LINK => {
                    self.slot1_dci3_dequeue = link.link_target();
                    if link.control & TRB_LINK_TOGGLE_CYCLE != 0 {
                        self.slot1_dci3_dcs = !self.slot1_dci3_dcs;
                        if self.slot1_dci3_dequeue == self.slot1_dci3_ring_base
                            && self.slot1_dci3_ring_base != 0
                        {
                            self.slot1_dci3_two_entry_queue_rearm = true;
                        }
                    }
                    self.write_output_dequeue(mem, DCI3);
                }
                Some(normal) if trb_type(normal.control) == TRB_TYPE_NORMAL => {
                    return self.complete_slot1_dci3_normal_td(mem, normal);
                }
                _ => {
                    if !self.rearm_slot1_dci3_to_ring_base_if_queued(mem, policy) {
                        if self.has_queued_setup_input_report() {
                            xhci_trace!(
                                "DCI3 drain blocked dequeue={:#x} ring_base={:#x} dcs={} trb={ready:x?}",
                                self.slot1_dci3_dequeue,
                                self.slot1_dci3_ring_base,
                                self.slot1_dci3_dcs,
                            );
                        }
                        return false;
                    }
                }
            }
        }
        false
    }

    /// Completes the Normal TD at the DCI3 dequeue pointer with the next
    /// queued boot-keyboard report. Returns whether its event was posted.
    fn complete_slot1_dci3_normal_td(&mut self, mem: &mut dyn GuestMemoryMut, normal: Trb) -> bool {
        self.hid_endpoints[0].pending = Some((normal.gpa, normal.status));
        // Windows chains the interrupt-IN Normal TRB to an Event Data TRB
        // carrying the URB cookie; the TD completes with one Event Data
        // completion instead of a per-TRB event.
        let event_data = read_chained_event_data(mem, &normal, self.slot1_dci3_dcs);
        let last_td_trb_gpa = event_data
            .as_ref()
            .map_or(normal.gpa, |event_data| event_data.trb.gpa);
        let Some(next_dequeue) = last_td_trb_gpa.checked_add(TRB_SIZE) else {
            return false;
        };
        let Some(queued_report) = self.boot_keyboard_report_queue.peek() else {
            // A real HID interrupt-IN endpoint NAKs when it has no report to
            // send; the host controller then leaves the transfer descriptor
            // armed and retries at the polling interval without posting a
            // transfer event. Completing an idle poll with a synthetic no-key
            // report instead makes the guest ack and immediately re-ring the
            // doorbell, which livelocks the interrupter (one event and
            // interrupt per poll). Leave the Normal TD pending (no report
            // write, no event, no dequeue advance) until real input is queued
            // and drained.
            return false;
        };
        if self.hold_keyboard_reports {
            // The walk above still ran: only a doorbell may rewind a reposted
            // ring, and Stop Endpoint must name this TD.
            return false;
        }
        let can_emit_queued_report =
            trb_transfer_length(normal.status) >= HID_BOOT_KEYBOARD_REPORT_LEN;
        let report = if can_emit_queued_report {
            queued_report.bytes()
        } else {
            HID_BOOT_KEYBOARD_NO_KEY_REPORT
        };
        // Without Event Data a boot-keyboard TD completes Success even when short.
        if !self.fill_interrupt_in_td(mem, DCI3, &normal, event_data.as_ref(), &report, false) {
            return false;
        }
        self.hid_endpoints[0].pending = None;
        if can_emit_queued_report {
            self.record_setup_input_report_emitted(queued_report);
            self.boot_keyboard_report_queue.pop_front();
            if !self.has_queued_setup_input_report() {
                self.slot1_dci3_two_entry_queue_rearm = false;
            }
        }
        self.slot1_dci3_dequeue = next_dequeue;
        if event_data.is_some_and(|event_data| event_data.toggles_cycle) {
            self.slot1_dci3_dcs = !self.slot1_dci3_dcs;
        }
        self.write_output_dequeue(mem, DCI3);
        true
    }

    fn reacquire_slot1_dci3_from_output_context_if_ready(
        &mut self,
        mem: &dyn GuestMemoryMut,
    ) -> bool {
        let Some((dequeue, dcs)) = self.output_dequeue(mem, DCI3).or_else(|| {
            (self.slot1_dci3_last_dequeue != 0)
                .then_some((self.slot1_dci3_last_dequeue, self.slot1_dci3_last_dcs))
        }) else {
            return false;
        };
        self.reacquire_slot1_dci3_from_dequeue(mem, dequeue, dcs)
    }

    pub(super) fn reacquire_slot1_dci3_from_dequeue(
        &mut self,
        mem: &dyn GuestMemoryMut,
        dequeue: u64,
        dcs: bool,
    ) -> bool {
        let ready = read_trb(mem, dequeue).is_some_and(|trb| {
            trb.has_cycle(dcs) && matches!(trb_type(trb.control), TRB_TYPE_LINK | TRB_TYPE_NORMAL)
        });
        if ready {
            self.set_hid_ring(DCI3, dequeue | u64::from(dcs));
        }
        ready
    }
}
