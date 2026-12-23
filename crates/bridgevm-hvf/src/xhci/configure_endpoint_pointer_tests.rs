use super::configure_endpoint_tests::{
    setup_configure_endpoint_command, write_dci3_normal_trb, DCBAA, DCI3_ADD_CONTEXT_FLAG,
    DCI3_DWORD1, DCI3_DWORD4, EP_CONTEXT_BYTES, EP_CONTEXT_DWORD1_OFFSET, EP_CONTEXT_DWORD4_OFFSET,
    EP_TR_DEQUEUE_OFFSET, INPUT_CONTEXT, INPUT_CONTROL_ADD_CONTEXT_OFFSET,
    INPUT_CONTROL_DROP_CONTEXT_OFFSET, OUTPUT_CONTEXT, TRB_CYCLE, TRB_TYPE_TRANSFER_EVENT,
};
use super::test_support::{TestRam, DOORBELL_BASE, EVENT_RING, TRB_SIZE};
use super::*;
use crate::fwcfg::GuestMemoryMut;

pub(super) const DCI5: u32 = 5;
const DCI5_ADD_CONTEXT_FLAG: u32 = 1 << DCI5;
const DCI5_INPUT_CONTEXT_OFFSET: u64 = 0xc0;
const DCI5_OUTPUT_CONTEXT_OFFSET: u64 = 0xa0;
pub(super) const DCI5_RING: u64 = 0x6400;
pub(super) const DCI5_BUFFER: u64 = 0x6a00;

#[test]
fn configure_endpoint_copies_pointer_dci5_context() {
    // Given: Configure Endpoint adds both keyboard DCI3 and pointer DCI5.
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(0x9000);
    setup_configure_endpoint_with_pointer(&mut xhci, &mut mem);

    // When: the command doorbell runs Configure Endpoint.
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));

    // Then: controller-owned EP State is Running; remaining fields are copied.
    assert_eq!(
        mem.read_u32(OUTPUT_CONTEXT + DCI5_OUTPUT_CONTEXT_OFFSET) & 7,
        1
    );
    assert_eq!(
        mem.read_bytes(
            OUTPUT_CONTEXT + DCI5_OUTPUT_CONTEXT_OFFSET + 4,
            EP_CONTEXT_BYTES - 4
        )
        .unwrap(),
        mem.read_bytes(
            INPUT_CONTEXT + DCI5_INPUT_CONTEXT_OFFSET + 4,
            EP_CONTEXT_BYTES - 4
        )
        .unwrap()
    );
    assert_eq!(xhci.slot1_dci5_dequeue, DCI5_RING);
}

#[test]
fn configure_endpoint_without_dci5_add_context_does_not_arm_pointer_endpoint() {
    // Given: Configure Endpoint adds only the keyboard interrupt endpoint.
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(0x9000);
    setup_configure_endpoint_command(&mut xhci, &mut mem);
    mem.write_u64(DCBAA + 8, OUTPUT_CONTEXT);
    write_dci3_normal_trb(&mut mem, DCI5_RING, DCI5_BUFFER, true);

    // When: the command doorbell runs Configure Endpoint.
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));

    // Then: DCI5 stays unarmed even if a pointer-like ring exists in memory.
    assert_eq!(xhci.slot1_dci5_dequeue, 0);
    assert_eq!(
        mem.read_bytes(
            OUTPUT_CONTEXT + DCI5_OUTPUT_CONTEXT_OFFSET,
            EP_CONTEXT_BYTES
        )
        .unwrap(),
        [0; EP_CONTEXT_BYTES]
    );
}

#[test]
fn configure_endpoint_dci5_drop_context_clears_armed_pointer_endpoint() {
    // Given: pointer DCI5 was previously configured and armed.
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(0x9000);
    setup_configure_endpoint_with_pointer(&mut xhci, &mut mem);
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));
    assert_eq!(xhci.slot1_dci5_dequeue, DCI5_RING);
    assert_ne!(
        mem.read_u64(OUTPUT_CONTEXT + DCI5_OUTPUT_CONTEXT_OFFSET + EP_TR_DEQUEUE_OFFSET),
        0
    );

    // When: a later Configure Endpoint drops DCI5 without re-adding it.
    setup_configure_endpoint_command(&mut xhci, &mut mem);
    mem.write_u32(
        INPUT_CONTEXT + INPUT_CONTROL_DROP_CONTEXT_OFFSET,
        DCI5_ADD_CONTEXT_FLAG,
    );
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));

    // Then: stale pointer state is not retained for future DCI5 doorbells.
    assert_eq!(xhci.slot1_dci5_dequeue, 0);
    assert_eq!(xhci.slot1_dci5_ring_base, 0);
    assert!(!xhci.slot1_dci5_dcs);
    assert_eq!(
        mem.read_u32(OUTPUT_CONTEXT + DCI5_OUTPUT_CONTEXT_OFFSET) & 0x7,
        0
    );
    assert_eq!(
        mem.read_u64(OUTPUT_CONTEXT + DCI5_OUTPUT_CONTEXT_OFFSET + EP_TR_DEQUEUE_OFFSET),
        0
    );
}

pub(super) fn setup_configure_endpoint_with_pointer(xhci: &mut XhciController, mem: &mut TestRam) {
    setup_configure_endpoint_command(xhci, mem);
    mem.write_u64(DCBAA + 8, OUTPUT_CONTEXT);
    mem.write_u32(
        INPUT_CONTEXT + INPUT_CONTROL_ADD_CONTEXT_OFFSET,
        DCI3_ADD_CONTEXT_FLAG | DCI5_ADD_CONTEXT_FLAG,
    );
    mem.write_u32(
        INPUT_CONTEXT + DCI5_INPUT_CONTEXT_OFFSET + EP_CONTEXT_DWORD1_OFFSET,
        DCI3_DWORD1,
    );
    mem.write_u64(
        INPUT_CONTEXT + DCI5_INPUT_CONTEXT_OFFSET + EP_TR_DEQUEUE_OFFSET,
        DCI5_RING | TRB_CYCLE,
    );
    mem.write_u32(
        INPUT_CONTEXT + DCI5_INPUT_CONTEXT_OFFSET + EP_CONTEXT_DWORD4_OFFSET,
        DCI3_DWORD4,
    );
    write_dci3_normal_trb(mem, DCI5_RING, DCI5_BUFFER, true);
    assert!(mem.write_bytes(DCI5_BUFFER, &[0xaa; 8]));
}

pub(super) fn assert_short_packet_dci5_transfer_event(mem: &TestRam, event_gpa: u64, trb_gpa: u64) {
    assert_eq!(mem.read_u64(event_gpa), trb_gpa);
    assert_eq!(mem.read_u32(event_gpa + 8) & 0x00ff_ffff, 2);
    assert_eq!(mem.read_u32(event_gpa + 8) >> 24, 13);
    let control = mem.read_u32(event_gpa + 12);
    assert_eq!((control >> 10) & 0x3f, TRB_TYPE_TRANSFER_EVENT);
    assert_eq!((control >> 16) & 0x1f, DCI5);
    assert_eq!(control & 1, 1);
}

#[test]
fn slot1_dci5_idle_doorbell_pends_then_queued_drain_completes_the_pointer_report() {
    // Given: pointer DCI5 is configured with one armed interrupt-IN buffer.
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(0x9000);
    setup_configure_endpoint_with_pointer(&mut xhci, &mut mem);
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));

    // When: the guest polls DCI5 with no pointer report queued, the endpoint
    // NAKs and leaves the TD armed at ring base with no transfer event posted.
    assert!(!xhci.mmio_write_with_mem(DOORBELL_BASE + 4, 4, u64::from(DCI5), &mut mem));
    assert_eq!(mem.read_bytes(DCI5_BUFFER, 8).unwrap(), [0xaa; 8]);
    assert_eq!(mem.read_u64(EVENT_RING + TRB_SIZE), 0);
    assert_eq!(xhci.slot1_dci5_dequeue, DCI5_RING);

    // Then: once a move report is queued, the drain path completes that same
    // pending TD with the report bytes and posts one short-packet event.
    let position = PointerPosition::new(12_288, 20_480).unwrap();
    xhci.queue_pointer_input_actions(&[PointerInputAction::Move(position)])
        .unwrap();
    assert!(xhci.process_queued_dci5_pointer_input(&mut mem));
    assert_eq!(
        mem.read_bytes(DCI5_BUFFER, 6).unwrap(),
        [0, 0, 0x30, 0, 0x50, 0]
    );
    assert_short_packet_dci5_transfer_event(&mem, EVENT_RING + TRB_SIZE, DCI5_RING);
    assert_eq!(xhci.slot1_dci5_dequeue, DCI5_RING + TRB_SIZE);
}

/// Drains a click into a one-transfer ring whose Link TRB, already handed over by the guest,
/// wraps to the base before the next transfer is posted there. Returns whether the release was
/// sent.
fn click_across_the_ring_wrap(event_data: bool) -> (XhciController, TestRam, bool) {
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(0x9000);
    setup_configure_endpoint_with_pointer(&mut xhci, &mut mem);
    let mut link = DCI5_RING + TRB_SIZE;
    let mut flags = IOC;
    if event_data {
        mem.write_u64(link, 0x1234);
        mem.write_u32(link + 12, (7 << 10) | IOC | 1);
        link += TRB_SIZE;
        flags = CHAIN;
    }
    write_pointer_trb(&mut mem, flags | 1);
    mem.write_u64(link, DCI5_RING);
    mem.write_u32(link + 12, (6 << 10) | (1 << 1) | 1);
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));
    xhci.queue_pointer_input_actions(&[PointerInputAction::Click(PointerPosition::center())])
        .unwrap();
    assert!(xhci.process_queued_dci5_pointer_input(&mut mem));
    assert_eq!(mem.read_bytes(DCI5_BUFFER, 1).unwrap(), [1]);
    let release_sent = xhci.process_queued_dci5_pointer_input(&mut mem);
    (xhci, mem, release_sent)
}

const IOC: u32 = 1 << 5;
const CHAIN: u32 = 1 << 4;

fn write_pointer_trb(mem: &mut TestRam, flags: u32) {
    mem.write_u64(DCI5_RING, DCI5_BUFFER);
    mem.write_u32(DCI5_RING + 8, 6);
    mem.write_u32(DCI5_RING + 12, (1 << 10) | flags);
}

#[test]
fn a_pointer_release_waits_for_a_new_trb_after_the_ring_wraps() {
    let (mut xhci, mut mem, release_sent) = click_across_the_ring_wrap(false);
    assert!(!release_sent, "the completed TRB was used again");
    assert_eq!(mem.read_bytes(DCI5_BUFFER, 1).unwrap(), [1]);
    assert_eq!(mem.read_u64(EVENT_RING + 2 * TRB_SIZE), 0);

    // The guest posts the next transfer with the toggled cycle and gets the release there.
    write_pointer_trb(&mut mem, IOC);
    assert!(xhci.process_queued_dci5_pointer_input(&mut mem));
    assert_eq!(mem.read_u64(EVENT_RING + 2 * TRB_SIZE), DCI5_RING);
    assert_eq!(mem.read_bytes(DCI5_BUFFER, 1).unwrap(), [0]);
}

#[test]
fn a_pointer_ring_of_event_data_transfers_is_still_reused_after_it_wraps() {
    let (_, mem, release_sent) = click_across_the_ring_wrap(true);
    assert!(release_sent);
    assert_eq!(mem.read_u64(EVENT_RING + 2 * TRB_SIZE), 0x1234);
    assert_eq!(mem.read_bytes(DCI5_BUFFER, 1).unwrap(), [0]);
}
