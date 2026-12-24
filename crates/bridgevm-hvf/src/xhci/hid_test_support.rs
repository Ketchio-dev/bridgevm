//! Slot 1 with both HID endpoints configured and one transfer posted on each.

use super::test_support::{command_control, setup_command_rings_with_parameter, TestRam, TRB_SIZE};
use super::XhciController;
use crate::fwcfg::GuestMemoryMut;

const INPUT_CONTEXT: u64 = 0x5000;
pub(super) const OUTPUT_CONTEXT: u64 = 0x7000;
pub(super) const DCI3: u32 = 3;
pub(super) const DCI3_RING: u64 = 0x6000;
pub(super) const DCI3_BUFFER: u64 = 0x6800;
pub(super) const DCI3_WRAP_BUFFER: u64 = 0x6820;
pub(super) const DCI5: u32 = 5;
pub(super) const DCI5_RING: u64 = 0x6400;
pub(super) const DCI5_BUFFER: u64 = 0x6a00;

/// Leaves the Configure Endpoint command for the caller to ring.
pub(super) fn setup_configure_endpoint_with_pointer(xhci: &mut XhciController, mem: &mut TestRam) {
    let configure = command_control(12, 1);
    setup_command_rings_with_parameter(xhci, mem, INPUT_CONTEXT, configure);
    mem.write_u64(0x4008, OUTPUT_CONTEXT);
    mem.write_u32(INPUT_CONTEXT + 4, (1 << DCI3) | (1 << DCI5));
    for (ep, ring, buffer) in [
        (DCI3, DCI3_RING, DCI3_BUFFER),
        (DCI5, DCI5_RING, DCI5_BUFFER),
    ] {
        let context = INPUT_CONTEXT + 0x20 + u64::from(ep) * 0x20;
        mem.write_u32(context + 4, (3 << 1) | (3 << 3) | (8 << 16));
        mem.write_u64(context + 8, ring | 1);
        mem.write_u32(context + 16, 8);
        write_normal_trb(mem, ring, buffer, true);
        assert!(mem.write_bytes(buffer, &[0xaa; 8]));
    }
}

pub(super) fn write_normal_trb(mem: &mut TestRam, trb_gpa: u64, buffer_gpa: u64, cycle: bool) {
    mem.write_u64(trb_gpa, buffer_gpa);
    mem.write_u32(trb_gpa + 8, 8);
    mem.write_u32(trb_gpa + TRB_SIZE - 4, (1 << 10) | u32::from(cycle));
}

pub(super) fn assert_success_dci3_transfer_event(mem: &TestRam, event_gpa: u64, trb_gpa: u64) {
    assert_eq!(mem.read_u64(event_gpa), trb_gpa);
    assert_eq!(mem.read_u32(event_gpa + 8), 1 << 24);
    assert_eq!(
        mem.read_u32(event_gpa + 12),
        (1 << 24) | (DCI3 << 16) | (32 << 10) | 1
    );
}
