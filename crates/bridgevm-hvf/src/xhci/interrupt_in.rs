//! Interrupt-IN transfers for the keyboard, pointer and optional gamepad.

use crate::fwcfg::GuestMemoryMut;

use super::{
    hid_endpoint::{DCI3, DCI5, DCI7, EP_STATE_HALTED},
    pointer_input_report::HID_ABSOLUTE_POINTER_REPORT_LEN,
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
        self.process_hid_input(mem, DCI3, self.hold_keyboard_reports)
    }

    pub(crate) fn process_queued_dci5_pointer_input(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
    ) -> bool {
        self.process_hid_input(mem, DCI5, false)
    }

    /// Answers the guest's transfer on `ep` with the next queued report, unless
    /// `hold` keeps that back. The ring is only consumed forwards: a TRB of the
    /// other cycle is one the guest has not posted yet, or one that already
    /// completed.
    pub(super) fn process_hid_input(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        ep: u32,
        hold: bool,
    ) -> bool {
        for _ in 0..MAX_LINK_TRBS_PER_DOORBELL {
            let endpoint = self.hid(ep);
            if endpoint.state >= EP_STATE_HALTED || endpoint.dequeue == 0 {
                return false;
            }
            let ready = read_trb(mem, endpoint.dequeue).filter(|trb| trb.has_cycle(endpoint.dcs));
            match ready {
                Some(link) if trb_type(link.control) == TRB_TYPE_LINK => {
                    endpoint.dequeue = link.link_target();
                    endpoint.dcs ^= link.control & TRB_LINK_TOGGLE_CYCLE != 0;
                    self.write_output_dequeue(mem, ep);
                }
                Some(normal) if trb_type(normal.control) == TRB_TYPE_NORMAL => {
                    return self.complete_hid_normal_td(mem, ep, normal, hold);
                }
                _ => {
                    xhci_trace!("EP{ep} waits for a transfer: {endpoint:x?} trb={ready:x?}");
                    return false;
                }
            }
        }
        false
    }

    /// Completes the Normal TD at `ep`'s dequeue pointer with the next queued
    /// report. Returns whether its event was posted.
    fn complete_hid_normal_td(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        ep: u32,
        normal: Trb,
        hold: bool,
    ) -> bool {
        // Held back or not: Stop Endpoint must name this TD.
        let endpoint = self.hid(ep);
        endpoint.pending = Some((normal.gpa, normal.status));
        // Windows chains the interrupt-IN Normal TRB to an Event Data TRB
        // carrying the URB cookie; the TD completes with one Event Data
        // completion instead of a per-TRB event.
        let event_data = read_chained_event_data(mem, &normal, endpoint.dcs);
        let last_td_trb_gpa = event_data
            .as_ref()
            .map_or(normal.gpa, |event_data| event_data.trb.gpa);
        let Some(next_dequeue) = last_td_trb_gpa.checked_add(TRB_SIZE) else {
            return false;
        };
        if hold {
            return false;
        }
        let room = trb_transfer_length(normal.status);
        // A real HID interrupt-IN endpoint NAKs when it has no report to send.
        // Completing an idle poll with an empty report instead makes the guest
        // ack and poll again at once, which livelocks the interrupter.
        let Some((report, sends_queued)) = self.next_hid_report(ep, room) else {
            return false;
        };
        // Without Event Data a boot-keyboard TD completes Success even when short.
        let short_packet = ep != DCI3;
        if !self.fill_interrupt_in_td(mem, ep, &normal, event_data.as_ref(), &report, short_packet)
        {
            return false;
        }
        if sends_queued {
            self.finish_hid_report(ep);
        }
        let endpoint = self.hid(ep);
        endpoint.pending = None;
        endpoint.dequeue = next_dequeue;
        endpoint.dcs ^= event_data.is_some_and(|event_data| event_data.toggles_cycle);
        self.write_output_dequeue(mem, ep);
        true
    }

    /// `ep`'s next queued report and true, or while the guest's buffer has no
    /// `room` for it an idle one and false.
    fn next_hid_report(&self, ep: u32, room: u32) -> Option<(Vec<u8>, bool)> {
        if ep == DCI7 {
            let pad = self.gamepad.as_ref()?;
            return pad
                .pending
                .then(|| (pad.report.0.to_vec(), room >= pad.report.0.len() as u32));
        }
        if ep == DCI3 {
            let queued = self.boot_keyboard_report_queue.peek()?;
            return Some(if room >= HID_BOOT_KEYBOARD_REPORT_LEN {
                (queued.bytes().to_vec(), true)
            } else {
                (HID_BOOT_KEYBOARD_NO_KEY_REPORT.to_vec(), false)
            });
        }
        let queue = &self.pointer_input_report_queue;
        let queued = queue.peek()?;
        Some(if room >= HID_ABSOLUTE_POINTER_REPORT_LEN {
            (queued.bytes().to_vec(), true)
        } else {
            (queue.idle_report().to_vec(), false)
        })
    }

    /// The guest has `ep`'s next queued report.
    fn finish_hid_report(&mut self, ep: u32) {
        if ep == DCI7 {
            if let Some(pad) = &mut self.gamepad {
                pad.pending = false;
            }
        } else if ep == DCI3 {
            if let Some(report) = self.boot_keyboard_report_queue.peek() {
                self.record_setup_input_report_emitted(report);
                self.boot_keyboard_report_queue.pop_front();
            }
        } else if let Some(report) = self.pointer_input_report_queue.peek() {
            self.record_pointer_input_report_emitted(report);
            self.pointer_input_report_queue.pop_front();
        }
    }
}
