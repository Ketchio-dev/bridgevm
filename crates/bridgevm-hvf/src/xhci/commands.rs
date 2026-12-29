use super::camera::CAMERA_DCI;
use crate::fwcfg::GuestMemoryMut;

use super::{
    event::TRB_TYPE_COMMAND_COMPLETION_EVENT,
    hid_endpoint::{DCI3, DCI5, DCI7, EP0, EP_STATE_DISABLED, EP_STATE_HALTED, EP_STATE_STOPPED},
    trb::{
        read_trb, trb_type, Trb, COMPLETION_CODE_SUCCESS, TRB_LINK_TOGGLE_CYCLE, TRB_SIZE,
        TRB_TYPE_LINK, TRB_TYPE_SHIFT,
    },
    XhciController,
};

/// Ends a guest ring that links to itself; Linux's holds 256.
const MAX_COMMAND_TRBS_PER_DOORBELL: usize = 256;
const DOORBELL0: u64 = 0x2000;
/// Slot 1, the only device: the keyboard and pointer.
const SLOT1_DOORBELL: u64 = DOORBELL0 + 4;
const TRB_TYPE_ENABLE_SLOT: u32 = 9;
const TRB_TYPE_DISABLE_SLOT: u32 = 10;
const TRB_TYPE_ADDRESS_DEVICE: u32 = 11;
const TRB_TYPE_CONFIGURE_ENDPOINT: u32 = 12;
const TRB_TYPE_EVALUATE_CONTEXT: u32 = 13;
const TRB_TYPE_RESET_ENDPOINT: u32 = 14;
const TRB_TYPE_STOP_ENDPOINT: u32 = 15;
const TRB_TYPE_SET_TR_DEQUEUE_POINTER: u32 = 16;
const TRB_TYPE_RESET_DEVICE: u32 = 17;
const TRB_TYPE_NO_OP_COMMAND: u32 = 23;
const COMPLETION_CODE_TRB_ERROR: u32 = 5;
const COMPLETION_CODE_SLOT_NOT_ENABLED: u32 = 11;
const COMPLETION_CODE_ENDPOINT_NOT_ENABLED: u32 = 12;
const COMPLETION_CODE_CONTEXT_STATE: u32 = 19;
const ADDRESS_DEVICE_BSR: u32 = 1 << 9;
const SLOT_ID: u32 = 1;

pub(super) const fn is_command_doorbell(offset: u64, size: u8) -> bool {
    offset == DOORBELL0 && size == 4
}

pub(super) const fn is_slot_doorbell(offset: u64, size: u8) -> bool {
    offset == SLOT1_DOORBELL && size == 4
}

impl XhciController {
    pub(super) fn process_slot_doorbell(
        &mut self,
        target: u64,
        mem: &mut dyn GuestMemoryMut,
    ) -> bool {
        match (target & 0xff) as u32 {
            EP0 => self.process_ep0_doorbell(mem),
            DCI3 => {
                self.restart_hid(mem, DCI3);
                self.process_queued_dci3_input(mem)
            }
            DCI5 => {
                self.restart_hid(mem, DCI5);
                // Reports leave only through VirtPlatform's pacing path.
                self.process_hid_input(mem, DCI5, true)
            }
            CAMERA_DCI if self.camera_enabled() => {
                self.restart_hid(mem, CAMERA_DCI);
                self.process_camera(mem)
            }
            DCI7 if self.gamepad_enabled() => {
                self.restart_hid(mem, DCI7);
                self.process_hid_input(mem, DCI7, false)
            }
            _ => false,
        }
    }

    pub(super) fn write_crcr_low(&mut self, value: u32) {
        self.crcr = (self.crcr & !0xffff_ffff) | u64::from(value);
        self.sync_command_ring_from_crcr();
    }

    pub(super) fn write_crcr_high(&mut self, value: u32) {
        self.crcr = (self.crcr & 0xffff_ffff) | (u64::from(value) << 32);
        self.sync_command_ring_from_crcr();
    }

    /// Runs every queued command: to suspend, Linux queues one per endpoint
    /// behind a single doorbell and waits for the last.
    pub(super) fn process_command_doorbell(&mut self, mem: &mut dyn GuestMemoryMut) -> bool {
        let mut posted = false;
        for _ in 0..MAX_COMMAND_TRBS_PER_DOORBELL {
            if self.command_dequeue == 0 {
                break;
            }
            let Some(command) = read_trb(mem, self.command_dequeue)
                .filter(|command| command.has_cycle(self.command_cycle))
            else {
                break;
            };
            if trb_type(command.control) != TRB_TYPE_LINK {
                if !self.execute_command(mem, command) {
                    break;
                }
                posted = true;
                continue;
            }
            self.command_dequeue = command.link_target();
            if command.control & TRB_LINK_TOGGLE_CYCLE != 0 {
                self.command_cycle = !self.command_cycle;
            }
        }
        posted
    }

    /// Runs the command. Returns whether its Command
    /// Completion Event was posted; only then does the ring move past it.
    fn execute_command(&mut self, mem: &mut dyn GuestMemoryMut, command: Trb) -> bool {
        let Trb {
            gpa: command_trb,
            parameter,
            control,
            ..
        } = command;
        let slot_id = control >> 24;
        let endpoint_id = (control >> 16) & 0x1f;
        match trb_type(control) {
            TRB_TYPE_ENABLE_SLOT => {
                self.complete_command(mem, command_trb, SLOT_ID, COMPLETION_CODE_SUCCESS)
            }
            TRB_TYPE_DISABLE_SLOT => self.disable_slot(mem, command_trb, slot_id),
            TRB_TYPE_ADDRESS_DEVICE => {
                let block_set_address_request = control & ADDRESS_DEVICE_BSR != 0;
                self.address_device(
                    mem,
                    command_trb,
                    slot_id,
                    parameter,
                    block_set_address_request,
                )
            }
            TRB_TYPE_CONFIGURE_ENDPOINT => {
                self.capture_configure_endpoint_input_context(mem, parameter, slot_id);
                self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_SUCCESS)
            }
            TRB_TYPE_EVALUATE_CONTEXT => {
                self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_SUCCESS)
            }
            TRB_TYPE_RESET_ENDPOINT => {
                let code = self.reset_endpoint(mem, slot_id, endpoint_id);
                self.complete_command(mem, command_trb, slot_id, code)
            }
            TRB_TYPE_STOP_ENDPOINT => self.stop_endpoint(mem, command_trb, slot_id, endpoint_id),
            TRB_TYPE_SET_TR_DEQUEUE_POINTER => {
                self.set_tr_dequeue_pointer(mem, command_trb, slot_id, endpoint_id, parameter)
            }
            TRB_TYPE_RESET_DEVICE => self.reset_device(mem, command_trb, slot_id),
            TRB_TYPE_NO_OP_COMMAND => {
                self.complete_command(mem, command_trb, 0, COMPLETION_CODE_SUCCESS)
            }
            // Reserved: cleared memory, not a command.
            0 => false,
            _ => self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_TRB_ERROR),
        }
    }

    fn disable_slot(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        command_trb: u64,
        slot_id: u32,
    ) -> bool {
        let posted = self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_SUCCESS);
        if posted && slot_id == SLOT_ID {
            self.usb_configuration = 0;
            self.disable_slot1_context(mem);
        }
        posted
    }

    fn address_device(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        command_trb: u64,
        slot_id: u32,
        input_context: u64,
        block_set_address_request: bool,
    ) -> bool {
        self.capture_address_device_input_context(
            mem,
            input_context,
            slot_id,
            block_set_address_request,
        );
        let posted = self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_SUCCESS);
        if posted && slot_id == SLOT_ID {
            self.usb_configuration = 0;
        }
        posted
    }

    /// Reset Endpoint moves a halted endpoint to Stopped; returns the
    /// completion code.
    fn reset_endpoint(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        slot_id: u32,
        endpoint_id: u32,
    ) -> u32 {
        if slot_id != SLOT_ID {
            return COMPLETION_CODE_SLOT_NOT_ENABLED;
        }
        if endpoint_id == EP0 {
            if self.output_ep_state(mem, EP0) != Some(EP_STATE_HALTED) {
                return COMPLETION_CODE_CONTEXT_STATE;
            }
            self.write_slot1_ep0_output_stopped(mem);
            return COMPLETION_CODE_SUCCESS;
        }
        let Some(endpoint) = self.hid_endpoint(endpoint_id) else {
            return COMPLETION_CODE_ENDPOINT_NOT_ENABLED;
        };
        match endpoint.state {
            EP_STATE_DISABLED => COMPLETION_CODE_ENDPOINT_NOT_ENABLED,
            EP_STATE_HALTED => {
                endpoint.pending = None;
                endpoint.state = EP_STATE_STOPPED;
                self.write_output_ep_state(mem, endpoint_id, EP_STATE_STOPPED);
                COMPLETION_CODE_SUCCESS
            }
            _ => COMPLETION_CODE_CONTEXT_STATE,
        }
    }

    fn stop_endpoint(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        command_trb: u64,
        slot_id: u32,
        endpoint_id: u32,
    ) -> bool {
        if slot_id == SLOT_ID {
            if let Some(endpoint) = self.hid_endpoint(endpoint_id) {
                if endpoint.state == EP_STATE_DISABLED {
                    let code = COMPLETION_CODE_ENDPOINT_NOT_ENABLED;
                    return self.complete_command(mem, command_trb, slot_id, code);
                }
                if endpoint_id == CAMERA_DCI {
                    if let Some(c) = self.camera.as_mut() {
                        c.reset_delivery();
                    }
                }
                if !self.stop_hid(mem, endpoint_id) {
                    return false;
                }
            }
        }
        let posted = self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_SUCCESS);
        if posted && slot_id == SLOT_ID && endpoint_id == EP0 {
            self.write_slot1_ep0_output_stopped(mem);
        }
        posted
    }

    fn set_tr_dequeue_pointer(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        command_trb: u64,
        slot_id: u32,
        endpoint_id: u32,
        raw_dequeue: u64,
    ) -> bool {
        if slot_id == SLOT_ID {
            if let Some(endpoint) = self.hid_endpoint(endpoint_id) {
                let state = endpoint.state;
                if state != EP_STATE_STOPPED {
                    let code = if state == EP_STATE_DISABLED {
                        COMPLETION_CODE_ENDPOINT_NOT_ENABLED
                    } else {
                        COMPLETION_CODE_CONTEXT_STATE
                    };
                    return self.complete_command(mem, command_trb, slot_id, code);
                }
                endpoint.pending = None;
            }
            self.set_slot1_tr_dequeue(mem, endpoint_id, raw_dequeue);
        }
        self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_SUCCESS)
    }

    fn set_slot1_tr_dequeue(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        endpoint_id: u32,
        raw_dequeue: u64,
    ) {
        match endpoint_id {
            EP0 => {
                self.slot1_ep0_dequeue = raw_dequeue & !0xf;
                self.slot1_ep0_dcs = raw_dequeue & 1 != 0;
            }
            DCI3 | DCI5 => self.set_hid_ring(endpoint_id, raw_dequeue),
            DCI7 if self.gamepad_enabled() => self.set_hid_ring(endpoint_id, raw_dequeue),
            CAMERA_DCI if self.camera_enabled() => self.set_hid_ring(endpoint_id, raw_dequeue),
            _ => return,
        }
        self.write_output_dequeue(mem, endpoint_id);
    }

    /// winload resets the BSR-addressed device before the full Address
    /// Device; the slot returns to the default state with every endpoint but
    /// EP0 disabled.
    fn reset_device(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        command_trb: u64,
        slot_id: u32,
    ) -> bool {
        let posted = self.complete_command(mem, command_trb, slot_id, COMPLETION_CODE_SUCCESS);
        if posted && slot_id == SLOT_ID {
            self.usb_configuration = 0;
            self.hid_endpoints = Default::default();
            if self.camera_enabled() {
                self.enable_camera();
            }
            if self.gamepad_enabled() {
                self.enable_gamepad();
            }
        }
        posted
    }

    /// Posts the command's Command Completion Event; once it is posted the
    /// command ring dequeue pointer moves past the command.
    fn complete_command(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        command_trb: u64,
        slot_id: u32,
        code: u32,
    ) -> bool {
        let event_control = (slot_id << 24) | (TRB_TYPE_COMMAND_COMPLETION_EVENT << TRB_TYPE_SHIFT);
        let posted = self.post_event(mem, command_trb, code << 24, event_control);
        if posted {
            self.advance_command_dequeue(command_trb);
        }
        posted
    }

    fn advance_command_dequeue(&mut self, command_trb: u64) {
        if let Some(next) = command_trb.checked_add(TRB_SIZE) {
            self.command_dequeue = next;
            self.crcr = next | u64::from(self.command_cycle);
        }
    }

    fn sync_command_ring_from_crcr(&mut self) {
        self.command_dequeue = self.crcr & !0x3f;
        self.command_cycle = self.crcr & 1 != 0;
    }
}
