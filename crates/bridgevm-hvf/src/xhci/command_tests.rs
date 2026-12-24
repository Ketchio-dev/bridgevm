use super::guest_test_support::*;
use super::test_support::{CMD_RING, EVENT_RING, TRB_SIZE};
use super::*;

const SLOT_1: u32 = 1 << 24;
const EP0: u32 = 1 << 16;
const ENABLE_SLOT: u32 = SLOT_1 | (9 << 10);
const DISABLE_SLOT: u32 = 10 << 10;
const EVALUATE_CONTEXT: u32 = SLOT_1 | (13 << 10);
const STOP_ENDPOINT: u32 = SLOT_1 | (15 << 10);
const SET_TR_DEQUEUE: u32 = SLOT_1 | (16 << 10);
const RESET_DEVICE: u32 = SLOT_1 | (17 << 10);
const NO_OP: u32 = 23 << 10;
const BLOCK_SET_ADDRESS: u32 = 1 << 9;

#[test]
fn every_command_completes_and_moves_the_command_ring() {
    let mut guest = Guest::new();
    for control in [
        ENABLE_SLOT,
        NO_OP,
        ADDRESS_DEVICE,
        (7 << 24) | (11 << 10),
        EVALUATE_CONTEXT,
        STOP_ENDPOINT | EP0,
        SET_TR_DEQUEUE | EP0,
        RESET_DEVICE,
        SLOT_1 | DISABLE_SLOT,
        (4 << 24) | DISABLE_SLOT,
    ] {
        assert_eq!(guest.command(0, control), 1, "{control:#x}");
    }
}

#[test]
fn a_command_ring_continues_past_its_link_trb_in_the_next_cycle() {
    const TARGET: u64 = CMD_RING + 0x400;
    let mut guest = Guest::new();
    guest.write_trbs(CMD_RING, &[(0, 0, NO_OP), (TARGET, 0, LINK | (1 << 1))]);
    guest.mem.write_u32(TARGET + 12, NO_OP);
    assert!(guest.ring(0, 0), "one doorbell runs every queued command");
    let commands: Vec<_> = guest.events(0).iter().map(|event| event.0).collect();
    assert_eq!(commands, [CMD_RING, TARGET]);
}

#[test]
fn an_unknown_command_fails_without_blocking_the_next() {
    let mut guest = Guest::new();
    guest.write_trbs(CMD_RING, &[(0, 0, SLOT_1 | (21 << 10)), (0, 0, NO_OP)]);
    assert!(guest.ring(0, 0));
    let codes: Vec<_> = guest.events(0).iter().map(|event| event.1).collect();
    assert_eq!(codes, [5, 1]);
}

#[test]
fn acknowledging_an_event_does_not_rewind_the_event_ring() {
    let mut guest = Guest::new();
    guest.command(0, NO_OP);
    guest
        .xhci
        .mmio_write(0x1038, 8, (EVENT_RING + TRB_SIZE) | 0x8);
    guest.command(0, NO_OP);
}

#[test]
fn address_device_publishes_the_slot_and_a_running_control_endpoint() {
    for (flags, slot_state) in [(0, 3), (BLOCK_SET_ADDRESS, 2)] {
        let mut guest = Guest::new();
        let slot = [0x1122_3344, 0x5566_7788, 0x99aa_bbcc];
        for (offset, dword) in (0..).step_by(4).zip(slot) {
            guest.mem.write_u32(INPUT_CONTEXT + 0x20 + offset, dword);
        }
        let ep0 = [
            0,
            (3 << 1) | (4 << 3) | (64 << 16),
            EP0_RING as u32 | 1,
            0,
            8,
        ];
        for (offset, dword) in (0..).step_by(4).zip(ep0) {
            guest.mem.write_u32(INPUT_CONTEXT + 0x40 + offset, dword);
        }
        guest.command(INPUT_CONTEXT, ADDRESS_DEVICE | flags);

        let output = |offset| guest.mem.read_u32(OUTPUT_CONTEXT + offset);
        assert_eq!([output(0), output(4), output(8)], slot);
        assert_eq!(output(12), (slot_state << 27) | 1);
        let mut running = ep0;
        running[0] = 1;
        assert_eq!([0x20, 0x24, 0x28, 0x2c, 0x30].map(output), running);
    }
}

#[test]
fn address_device_leaves_memory_alone_without_a_usable_slot_1_output_context() {
    // No output context, one past the end of guest memory, and a slot this controller lacks.
    for (entry, slot) in [(0, 1), (0x9fc0, 1), (OUTPUT_CONTEXT, 2)] {
        let mut guest = Guest::new();
        guest.mem.write_u64(SLOT1_DCBAA_ENTRY, entry);
        guest.mem.write_u64(INPUT_CONTEXT + 0x48, EP0_RING | 1);
        guest.mem.write_u32(INPUT_CONTEXT + 0x20, 0x1122_3344);
        if entry > OUTPUT_CONTEXT {
            // Only the slot context and half of the control endpoint's fit.
            guest.mem.truncate(0x9fec);
        }
        guest.command(INPUT_CONTEXT, (slot << 24) | (11 << 10));
        assert_eq!(guest.mem.read_u32(entry.max(OUTPUT_CONTEXT)), 0);
        assert_eq!(guest.xhci.slot1_ep0_dequeue != 0, slot == 1);
    }
}

#[test]
fn commands_that_restart_the_slot_drop_its_configuration_and_endpoints() {
    for (control, keeps_endpoint) in [
        (RESET_DEVICE, false),
        (SLOT_1 | DISABLE_SLOT, false),
        (ADDRESS_DEVICE, true),
    ] {
        let mut guest = Guest::addressed();
        guest.mem.write_u32(INPUT_CONTEXT + 4, 1 << 3);
        guest.mem.write_u64(INPUT_CONTEXT + 0x88, 0x6801);
        guest.command(INPUT_CONTEXT, SLOT_1 | (12 << 10));
        assert!(guest.ep0(&[(setup_packet(0, 9, 1, 0, 0), 8, SETUP), (0, 0, STATUS)]));
        assert_eq!(guest.xhci.usb_configuration, 1);

        guest.mem.write_u32(INPUT_CONTEXT + 4, 0);
        guest.command(INPUT_CONTEXT, control);
        assert_eq!(guest.xhci.usb_configuration, 0);
        assert_eq!(guest.xhci.hid_endpoints[0].dequeue != 0, keeps_endpoint);
    }
}

#[test]
fn evaluate_context_does_not_start_an_endpoint() {
    let mut guest = Guest::new();
    guest.mem.write_u32(INPUT_CONTEXT + 4, 1 << 3);
    guest.mem.write_u64(INPUT_CONTEXT + 0x88, 0x6801);
    guest.command(INPUT_CONTEXT, EVALUATE_CONTEXT);
    assert_eq!(guest.xhci.hid_endpoints[0].dequeue, 0);
    assert_eq!(guest.mem.read_u64(OUTPUT_CONTEXT + 0x68), 0);
}

#[test]
fn controller_reset_clears_what_the_driver_programmed() {
    let mut guest = Guest::new();
    guest.command(0, NO_OP);
    guest.xhci.mmio_write(0x1024, 4, 0x1357);
    guest.xhci.mmio_write(0x54, 4, 0x2);
    guest.xhci.mmio_write(0x40, 4, u64::from(USB_CMD_HCRST));
    for offset in [
        0x54, 0x58, 0x5c, 0x70, 0x78, 0x1020, 0x1024, 0x1028, 0x1030, 0x1038,
    ] {
        assert_eq!(guest.xhci.mmio_read(offset, 4), 0, "{offset:#x}");
    }
    assert_eq!(guest.xhci.mmio_read(0x44, 4) & (1 << 3), 0);
}
