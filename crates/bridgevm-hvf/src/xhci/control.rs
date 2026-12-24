use crate::fwcfg::GuestMemoryMut;

use super::{
    hid_endpoint::{EP0, EP_STATE_HALTED, EP_STATE_RUNNING, EP_STATE_STOPPED},
    trace::xhci_trace,
    trb::{
        read_td_trb, read_trb, transfer_event_control, trb_interrupter_target, trb_transfer_length,
        trb_type, Trb, COMPLETION_CODE_SHIFT, COMPLETION_CODE_SHORT_PACKET,
        COMPLETION_CODE_SUCCESS, TRANSFER_EVENT_ED, TRB_CHAIN, TRB_IOC, TRB_ISP, TRB_SIZE,
        TRB_TYPE_EVENT_DATA, TRB_TYPE_LINK,
    },
    usb::{
        data_in_for_setup_packet, is_clear_endpoint_halt_request,
        is_hid_class_descriptor_get_request, is_hid_report_descriptor_get_request,
        is_hid_set_idle_request, is_hid_set_protocol_request, is_hid_set_report_request,
        is_microsoft_os_string_request, is_supported_setup_packet, parse_setup_packet,
        set_configuration_value,
    },
    XhciController,
};

const COMPLETION_CODE_STALL: u32 = 6;
const TRB_TYPE_SETUP_STAGE: u32 = 2;
const TRB_TYPE_DATA_STAGE: u32 = 3;
const TRB_TYPE_STATUS_STAGE: u32 = 4;
const TRB_DATA_STAGE_DIRECTION_IN: u32 = 1 << 16;
/// IDT: the data stage's bytes (at most 8) are the TRB parameter itself.
const TRB_IMMEDIATE_DATA: u32 = 1 << 6;

#[derive(Debug, Clone, Copy)]
struct ControlCompletion {
    status_stage: Trb,
    event_data: Option<Trb>,
    /// Windows bootmgr chains the Status Stage TRB to a trailing Event Data
    /// TRB that requests the status TD's own completion event.
    trailing_event_data: Option<Trb>,
}

impl XhciController {
    pub(super) fn process_ep0_doorbell(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        // xHCI 1.2b section 4.8.3: publish Running before any resumed transfer event.
        match self.output_ep_state(mem, EP0) {
            Some(EP_STATE_STOPPED) => self.write_output_ep_state(mem, EP0, EP_STATE_RUNNING),
            Some(EP_STATE_HALTED) => return false,
            _ => {}
        }
        if self.slot1_ep0_dequeue == 0 {
            return false;
        }
        let Some(setup) = read_td_trb(mem, self.slot1_ep0_dequeue) else {
            return false;
        };
        let posted = self
            .process_ep0_control_transfer(mem, setup)
            .unwrap_or(false);
        xhci_trace!("EP0 completed={posted} setup={setup:x?}");
        posted
    }

    /// Runs the control transfer that starts at `setup`. `None` when its TRBs
    /// are malformed or its request is not one the keyboard and pointer answer.
    fn process_ep0_control_transfer(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        setup: Trb,
    ) -> Option<bool> {
        if trb_type(setup.control) != TRB_TYPE_SETUP_STAGE {
            return None;
        }
        let packet = parse_setup_packet(setup.parameter);
        self.record_ep0_setup_packet(packet);
        if !is_supported_setup_packet(packet, &self.usb_configuration) {
            self.record_unsupported_setup_packet(packet);
            if !is_microsoft_os_string_request(packet) {
                return self.stall_control_transfer(mem, setup);
            }
        }
        let next_gpa = setup.gpa.checked_add(TRB_SIZE)?;
        let set_configuration = set_configuration_value(packet);
        let set_protocol = is_hid_set_protocol_request(packet);
        let set_idle = is_hid_set_idle_request(packet);
        let clear_endpoint_halt = is_clear_endpoint_halt_request(packet);
        if set_configuration.is_some() || set_protocol || set_idle || clear_endpoint_halt {
            let completion = find_control_completion(mem, next_gpa)?;
            let posted = self.post_control_completion_events(mem, setup, None, completion, 0);
            if posted {
                if let Some(value) = set_configuration {
                    self.usb_configuration = value;
                }
                if set_protocol {
                    self.record_hid_set_protocol(packet.index, packet.value);
                }
                if set_idle {
                    self.record_hid_set_idle(packet.index);
                }
                if clear_endpoint_halt {
                    self.record_clear_endpoint_halt();
                }
            }
            return Some(posted);
        }

        let data = read_td_trb(mem, next_gpa)?;
        let completion = find_control_completion(mem, data.gpa.checked_add(TRB_SIZE)?)?;
        let data_length = trb_transfer_length(data.status);
        if trb_type(data.control) != TRB_TYPE_DATA_STAGE || data_length != u32::from(packet.length)
        {
            return None;
        }
        let device_to_host = data.control & TRB_DATA_STAGE_DIRECTION_IN != 0;
        if is_hid_set_report_request(packet) {
            // Immediate data (IDT) travels in the TRB's parameter field, not at a
            // guest address: Windows sends the keyboard LED report this way.
            let readable =
                data.control & TRB_IMMEDIATE_DATA != 0 || mem.read_into(data.parameter, &mut [0]);
            if device_to_host || !readable {
                return None;
            }
            let posted = self.post_control_completion_events(
                mem,
                setup,
                Some(data),
                completion,
                data_length,
            );
            if posted {
                self.record_hid_set_report(packet.index);
            }
            return Some(posted);
        }

        let reply = data_in_for_setup_packet(packet, &self.usb_configuration)?;
        if !device_to_host || data_length == 0 {
            return None;
        }
        let reply = &reply[..reply.len().min(data_length as usize)];
        if !mem.write_bytes(data.parameter, reply) {
            return None;
        }
        let transferred = reply.len() as u32;
        let posted =
            self.post_control_completion_events(mem, setup, Some(data), completion, transferred);
        if posted && is_hid_report_descriptor_get_request(packet) {
            self.record_hid_report_descriptor_get(packet.index, packet.length);
        }
        if posted && is_hid_class_descriptor_get_request(packet) {
            self.record_hid_class_descriptor_get(packet.index, packet.length);
        }
        Some(posted)
    }

    /// The device refuses the request at `setup`: the stage after it reports a
    /// Stall Error and the endpoint halts until the guest resets it.
    fn stall_control_transfer(&mut self, mem: &mut dyn GuestMemoryMut, setup: Trb) -> Option<bool> {
        let stage = read_td_trb(mem, setup.gpa.checked_add(TRB_SIZE)?)?;
        let residual = match trb_type(stage.control) {
            TRB_TYPE_DATA_STAGE => trb_transfer_length(stage.status),
            TRB_TYPE_STATUS_STAGE => 0,
            _ => return None,
        };
        // Halted before the event is visible: the guest's handler looks.
        self.write_output_ep_state(mem, EP0, EP_STATE_HALTED);
        let posted = self.post_event_to_interrupter(
            mem,
            trb_interrupter_target(stage.status),
            stage.gpa,
            (COMPLETION_CODE_STALL << COMPLETION_CODE_SHIFT) | residual,
            transfer_event_control(1, EP0),
        );
        if !posted {
            self.write_output_ep_state(mem, EP0, EP_STATE_RUNNING);
        }
        Some(posted)
    }

    fn post_control_completion_events(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        setup: Trb,
        data_stage: Option<Trb>,
        completion: ControlCompletion,
        // Event Data completions report this as the EDTLA transfer length.
        transferred_length: u32,
    ) -> bool {
        let requested = data_stage.map_or(0, |data| trb_transfer_length(data.status));
        let residual_length = requested - transferred_length;
        let last_td_trb_gpa = completion
            .trailing_event_data
            .map(|trailing| trailing.gpa)
            .unwrap_or(completion.status_stage.gpa);
        let Some(next_dequeue) = next_control_dequeue(mem, last_td_trb_gpa) else {
            return false;
        };
        let data_code = if residual_length > 0 {
            COMPLETION_CODE_SHORT_PACKET
        } else {
            COMPLETION_CODE_SUCCESS
        };
        // A Status Stage with its own IOC (Linux, EDK2) means the guest asked for
        // events TRB by TRB, so the earlier stages complete silently unless they
        // ask too: Linux fails a transfer whose Setup Stage reports Success.
        // Windows' Event Data TDs leave it clear and keep every event.
        let per_trb = completion.status_stage.control & TRB_IOC != 0;
        let data_event_flags = if residual_length > 0 {
            TRB_IOC | TRB_ISP
        } else {
            TRB_IOC
        };
        // Event parameter, completion code, length, flags, and the TRB naming its interrupter.
        let mut events = Vec::with_capacity(4);
        if let Some(trb) = completion.event_data {
            let length = transferred_length;
            events.push((trb.parameter, data_code, length, TRANSFER_EVENT_ED, trb));
        } else {
            if !per_trb || setup.control & TRB_IOC != 0 {
                events.push((setup.gpa, COMPLETION_CODE_SUCCESS, 0, 0, setup));
            }
            if let Some(trb) = data_stage {
                if !per_trb || trb.control & data_event_flags != 0 {
                    events.push((trb.gpa, data_code, residual_length, 0, trb));
                }
            }
            let trb = completion.status_stage;
            events.push((trb.gpa, COMPLETION_CODE_SUCCESS, 0, 0, trb));
        }
        if let Some(trb) = completion.trailing_event_data {
            let code = COMPLETION_CODE_SUCCESS;
            events.push((trb.parameter, code, 0, TRANSFER_EVENT_ED, trb));
        }
        let posted = events
            .into_iter()
            .all(|(parameter, code, length, flags, trb)| {
                self.post_event_to_interrupter(
                    mem,
                    trb_interrupter_target(trb.status),
                    parameter,
                    (code << COMPLETION_CODE_SHIFT) | length,
                    transfer_event_control(1, EP0) | flags,
                )
            });
        if posted {
            self.slot1_ep0_dequeue = next_dequeue;
            self.write_output_dequeue(mem, EP0);
        }
        posted
    }
}

fn next_control_dequeue(mem: &dyn GuestMemoryMut, last_td_trb_gpa: u64) -> Option<u64> {
    let next_gpa = last_td_trb_gpa.checked_add(TRB_SIZE)?;
    let Some(next_trb) = read_trb(mem, next_gpa) else {
        return Some(next_gpa);
    };
    if trb_type(next_trb.control) == TRB_TYPE_LINK {
        return Some(next_trb.link_target());
    }
    Some(next_gpa)
}

/// The Status Stage of the TD at `first_gpa`, with the Event Data TRBs around it.
fn find_control_completion(mem: &dyn GuestMemoryMut, first_gpa: u64) -> Option<ControlCompletion> {
    let first = read_td_trb(mem, first_gpa)?;
    let (event_data, status_stage) = if trb_type(first.control) == TRB_TYPE_EVENT_DATA {
        let status = read_td_trb(mem, first.gpa.checked_add(TRB_SIZE)?)?;
        ((first.control & TRB_IOC != 0).then_some(first), status)
    } else {
        (None, first)
    };
    if trb_type(status_stage.control) != TRB_TYPE_STATUS_STAGE {
        return None;
    }
    let trailing_event_data = if status_stage.control & TRB_CHAIN == 0 {
        None
    } else {
        let trailing = read_td_trb(mem, status_stage.gpa.checked_add(TRB_SIZE)?)?;
        if trb_type(trailing.control) != TRB_TYPE_EVENT_DATA {
            return None;
        }
        (trailing.control & TRB_IOC != 0).then_some(trailing)
    };
    Some(ControlCompletion {
        status_stage,
        event_data,
        trailing_event_data,
    })
}
