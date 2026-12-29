use super::{
    hid_endpoint::{DCI3, DCI5, DCI7, EP0, EP_STATE_RUNNING, EP_STATE_STOPPED},
    XhciController,
};
use crate::fwcfg::GuestMemoryMut;

const CONTEXT_POINTER_MASK: u64 = !0x3f;
const SLOT_ID: u32 = 1;
const SLOT_STATE_DEFAULT: u32 = 2 << 27;
const SLOT_STATE_ADDRESSED: u32 = 3 << 27;

pub(super) fn read_mem_array<const N: usize>(
    mem: &dyn GuestMemoryMut,
    gpa: u64,
) -> Option<[u8; N]> {
    let mut raw = [0u8; N];
    mem.read_into(gpa, &mut raw).then_some(raw)
}

pub(super) fn read_mem_u32(mem: &dyn GuestMemoryMut, gpa: u64) -> Option<u32> {
    read_mem_array(mem, gpa).map(u32::from_le_bytes)
}

pub(super) fn read_mem_u64(mem: &dyn GuestMemoryMut, gpa: u64) -> Option<u64> {
    read_mem_array(mem, gpa).map(u64::from_le_bytes)
}

impl XhciController {
    pub(super) fn capture_address_device_input_context(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        input_context: u64,
        slot_id: u32,
        block_set_address_request: bool,
    ) {
        if slot_id != SLOT_ID {
            return;
        }
        let input_context = input_context & CONTEXT_POINTER_MASK;
        let Some(ep0_input) = input_context
            .checked_add(0x40)
            .and_then(|gpa| read_mem_array::<32>(mem, gpa))
        else {
            return;
        };
        let raw_dequeue = u64::from_le_bytes(ep0_input[8..16].try_into().unwrap());
        self.slot1_ep0_dequeue = raw_dequeue & !0xf;
        self.slot1_ep0_dcs = raw_dequeue & 1 != 0;

        let (Some(slot_output), Some(ep0_output)) =
            (self.output_context(mem, 0), self.output_context(mem, EP0))
        else {
            return;
        };
        if read_mem_array::<64>(mem, slot_output).is_none() {
            return;
        }
        if let Some(slot_input) = read_mem_array::<12>(mem, input_context + 0x20) {
            mem.write_bytes(slot_output, &slot_input);
        }
        let slot_state = if block_set_address_request {
            SLOT_STATE_DEFAULT
        } else {
            SLOT_STATE_ADDRESSED
        };
        mem.write_bytes(slot_output + 12, &(slot_state | SLOT_ID).to_le_bytes());
        mem.write_bytes(ep0_output, &ep0_input);
        // EP0 runs in the Default state too (xHCI 4.6.5): Linux refuses to
        // queue its first GET_DESCRIPTOR on a Disabled endpoint.
        self.write_output_ep_state(mem, EP0, EP_STATE_RUNNING);
        if !self.capture_hid_input_context(mem, input_context, DCI3)
            && !block_set_address_request
            && self.hid(DCI3).dequeue != 0
        {
            self.write_output_dequeue(mem, DCI3);
        }
        self.capture_hid_input_context(mem, input_context, DCI5);
        if self.camera_enabled() {
            self.capture_hid_input_context(mem, input_context, super::camera::CAMERA_DCI);
        }
        if self.gamepad_enabled() {
            self.capture_hid_input_context(mem, input_context, DCI7);
        }
    }

    pub(super) fn capture_configure_endpoint_input_context(
        &mut self,
        mem: &mut dyn GuestMemoryMut,
        input_context: u64,
        slot_id: u32,
    ) {
        if slot_id != SLOT_ID {
            return;
        }
        let input_context = input_context & CONTEXT_POINTER_MASK;
        let drop_context = read_mem_u32(mem, input_context).unwrap_or(0);
        let pad = self.gamepad_enabled().then_some(DCI7);
        let camera = self.camera_enabled().then_some(super::camera::CAMERA_DCI);
        for ep in [DCI3, DCI5].into_iter().chain(pad).chain(camera) {
            if drop_context & (1 << ep) != 0 {
                *self.hid(ep) = Default::default();
                if ep == super::camera::CAMERA_DCI {
                    self.camera.as_mut().unwrap().reset_delivery();
                }
                self.disable_output_endpoint(mem, ep);
            }
            self.capture_hid_input_context(mem, input_context, ep);
        }
    }

    pub(super) fn write_slot1_ep0_output_stopped(&mut self, mem: &mut dyn GuestMemoryMut) {
        self.write_output_ep_state(mem, EP0, EP_STATE_STOPPED);
        self.write_output_dequeue(mem, EP0);
    }

    pub(super) fn disable_slot1_context(&mut self, mem: &mut dyn GuestMemoryMut) {
        self.slot1_ep0_dequeue = 0;
        self.slot1_ep0_dcs = false;
        self.hid_endpoints = Default::default();
        if self.gamepad_enabled() {
            self.enable_gamepad();
            self.disable_output_endpoint(mem, DCI7);
        }
        if self.camera_enabled() {
            self.enable_camera();
            self.disable_output_endpoint(mem, super::camera::CAMERA_DCI);
        }
        for ep in [EP0, DCI3, DCI5] {
            self.disable_output_endpoint(mem, ep);
        }
    }
}
