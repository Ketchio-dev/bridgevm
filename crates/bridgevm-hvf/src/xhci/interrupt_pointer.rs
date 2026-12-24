use super::{
    dci3_rearm::starts_with_plain_ioc_normal,
    hid_endpoint::{DCI5, EP_STATE_HALTED},
    pointer_input_report::HID_ABSOLUTE_POINTER_REPORT_LEN,
    trace::xhci_trace,
    trb::{
        read_chained_event_data, read_trb, trb_transfer_length, trb_type, Trb,
        MAX_LINK_TRBS_PER_DOORBELL, TRB_LINK_TOGGLE_CYCLE, TRB_SIZE, TRB_TYPE_LINK,
        TRB_TYPE_NORMAL,
    },
    XhciController,
};
use crate::fwcfg::GuestMemoryMut;

impl XhciController {
    pub(super) fn process_dci5_interrupt_in_transfer_after_doorbell(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
    ) -> bool {
        // Host reports leave only through VirtPlatform's pacing path.
        if self.has_queued_pointer_input_report() {
            return false;
        }
        self.process_dci5_interrupt_in_transfer(mem, false)
    }

    pub(crate) fn process_queued_dci5_pointer_input(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
    ) -> bool {
        self.process_dci5_interrupt_in_transfer(mem, true)
    }

    fn process_dci5_interrupt_in_transfer(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        may_rearm: bool,
    ) -> bool {
        if self.hid_endpoints[1].state >= EP_STATE_HALTED {
            return false;
        }
        for _ in 0..MAX_LINK_TRBS_PER_DOORBELL {
            if self.slot1_dci5_dequeue == 0 {
                let Some((dequeue, dcs)) = self.output_dequeue(mem, DCI5) else {
                    return false;
                };
                self.set_hid_ring(DCI5, dequeue | u64::from(dcs));
            }
            let Some(trb) = read_trb(mem, self.slot1_dci5_dequeue) else {
                return false;
            };
            if (trb.parameter, trb.status, trb.control) == (0, 0, 0) {
                return false;
            }
            if !trb.has_cycle(self.slot1_dci5_dcs) {
                if may_rearm && self.rearm_slot1_dci5_to_ring_base_if_queued(mem) {
                    continue;
                }
                if self.has_queued_pointer_input_report() {
                    xhci_trace!(
                        "DCI5 drain blocked dcs={} trb={trb:x?}",
                        self.slot1_dci5_dcs
                    );
                }
                return false;
            }
            match trb_type(trb.control) {
                TRB_TYPE_LINK => {
                    self.slot1_dci5_dequeue = trb.link_target();
                    if trb.control & TRB_LINK_TOGGLE_CYCLE != 0 {
                        self.slot1_dci5_dcs = !self.slot1_dci5_dcs;
                    }
                    self.write_output_dequeue(mem, DCI5);
                }
                TRB_TYPE_NORMAL => return self.complete_slot1_dci5_normal_td(mem, trb),
                _ => return false,
            }
        }
        false
    }

    /// Completes the Normal TD at the DCI5 dequeue pointer with the next
    /// queued pointer report. Returns whether its event was posted.
    fn complete_slot1_dci5_normal_td(&mut self, mem: &mut dyn GuestMemoryMut, normal: Trb) -> bool {
        self.hid_endpoints[1].pending = Some((normal.gpa, normal.status));
        let event_data = read_chained_event_data(mem, &normal, self.slot1_dci5_dcs);
        let last_td_trb_gpa = event_data
            .as_ref()
            .map_or(normal.gpa, |event_data| event_data.trb.gpa);
        let Some(next_dequeue) = last_td_trb_gpa.checked_add(TRB_SIZE) else {
            return false;
        };
        let Some(queued_report) = self.pointer_input_report_queue.peek() else {
            // NAK idle polls like the boot keyboard: completing one
            // synthesizes a report the guest immediately acks and
            // re-polls, livelocking the interrupter. Leave the TD
            // pending until real pointer input is queued.
            return false;
        };
        let can_emit_queued_report =
            trb_transfer_length(normal.status) >= HID_ABSOLUTE_POINTER_REPORT_LEN;
        let report = if can_emit_queued_report {
            queued_report.bytes()
        } else {
            self.pointer_input_report_queue.idle_report()
        };
        // Without Event Data a short pointer TD completes Short Packet.
        if !self.fill_interrupt_in_td(mem, DCI5, &normal, event_data.as_ref(), &report, true) {
            return false;
        }
        self.hid_endpoints[1].pending = None;
        if can_emit_queued_report {
            self.record_pointer_input_report_emitted(queued_report);
            self.pointer_input_report_queue.pop_front();
        }
        self.slot1_dci5_dequeue = next_dequeue;
        if event_data.is_some_and(|event_data| event_data.toggles_cycle) {
            self.slot1_dci5_dcs = !self.slot1_dci5_dcs;
        }
        self.write_output_dequeue(mem, DCI5);
        true
    }

    fn rearm_slot1_dci5_to_ring_base_if_queued(&mut self, mem: &dyn GuestMemoryMut) -> bool {
        let base = self.slot1_dci5_ring_base;
        if !self.has_queued_pointer_input_report()
            || base == 0
            || self.slot1_dci5_dequeue != base
            || starts_with_plain_ioc_normal(mem, base)
        {
            return false;
        }
        match read_trb(mem, base) {
            Some(trb) if matches!(trb_type(trb.control), TRB_TYPE_LINK | TRB_TYPE_NORMAL) => {
                self.slot1_dci5_dcs = trb.has_cycle(true);
                true
            }
            _ => false,
        }
    }
}
