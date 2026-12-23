use super::configure_endpoint_tests::{
    assert_success_dci3_transfer_event, setup_configure_endpoint_command, write_dci3_normal_trb,
    DCI3, DCI3_BUFFER, DCI3_RING, DCI3_WRAP_BUFFER, DCI3_WRAP_RING, TRB_TYPE_LINK, TRB_TYPE_NORMAL,
};
use super::dci3_rearm::{Dci3RearmPolicy, Dci3RearmResult};
use super::test_support::{TestRam, DOORBELL_BASE, EVENT_RING, TRB_SIZE};
use super::*;
use crate::fwcfg::GuestMemoryMut;

const CURRENT_DCI3_RING: u64 = 0x6000;
const STALE_DCI3_RING: u64 = 0x7000;
const STALE_DCI3_DEQUEUE: u64 = STALE_DCI3_RING + 0x10;

#[test]
fn reusable_dci3_rearm_rejects_last_dequeue_from_stale_ring_base() {
    // Given: the current DCI3 ring base is empty/unsupported while remembered
    // live dequeue state came from an older Configure Endpoint ring.
    let mut xhci = XhciController::new();
    let mem = TestRam::new(0x9000);
    xhci.slot1_dci3_ring_base = CURRENT_DCI3_RING;
    xhci.slot1_dci3_dequeue = CURRENT_DCI3_RING;
    xhci.slot1_dci3_dcs = true;
    xhci.slot1_dci3_two_entry_queue_rearm = true;
    xhci.slot1_dci3_last_reusable = true;
    xhci.slot1_dci3_last_ring_base = STALE_DCI3_RING;
    xhci.slot1_dci3_last_dequeue = STALE_DCI3_DEQUEUE;
    xhci.slot1_dci3_last_dcs = true;
    xhci.queue_setup_input_actions(&[SetupInputAction::Space])
        .unwrap();

    // When: queued setup-input drain tries the reusable two-entry rearm path.
    let result =
        xhci.rearm_slot1_dci3_to_ring_base_if_queued(&mem, Dci3RearmPolicy::ReusableQueueDrain);

    // Then: stale-ring provenance is rejected instead of rearming to an
    // unrelated old dequeue pointer.
    assert!(matches!(
        result,
        Dci3RearmResult::Refused("rearm_refused_unsupported_ring_base_trb_type")
    ));
    assert_eq!(xhci.slot1_dci3_dequeue, CURRENT_DCI3_RING);
    assert_eq!(xhci.slot1_dci3_ring_base, CURRENT_DCI3_RING);
}

/// A ring whose base is a Link TRB, without Toggle Cycle, to a higher Normal TRB. Space's press
/// completes that TRB; the TRB after it is not posted yet when the release is drained.
fn link_first_ring_after_the_press(normal_flags: u32) -> (XhciController, TestRam, bool) {
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(0x9000);
    setup_configure_endpoint_command(&mut xhci, &mut mem);
    mem.write_u64(DCI3_RING, DCI3_WRAP_RING);
    mem.write_u32(DCI3_RING + 8, 0);
    mem.write_u32(DCI3_RING + 12, (TRB_TYPE_LINK << 10) | 1);
    write_dci3_normal_trb(&mut mem, DCI3_WRAP_RING, DCI3_WRAP_BUFFER, true);
    mem.write_u32(
        DCI3_WRAP_RING + 12,
        (TRB_TYPE_NORMAL << 10) | normal_flags | 1,
    );
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));
    assert!(xhci.queue_boot_keyboard_space());
    assert!(xhci.process_queued_dci3_input(&mut mem));
    let release_sent = xhci.process_queued_dci3_input(&mut mem);
    (xhci, mem, release_sent)
}

#[test]
fn a_release_waits_for_a_new_trb_when_the_ring_base_links_to_a_completed_one() {
    const IOC: u32 = 1 << 5;
    let (mut xhci, mut mem, release_sent) = link_first_ring_after_the_press(IOC);
    assert!(!release_sent, "the completed TRB was used again");
    assert_eq!(
        mem.read_bytes(DCI3_WRAP_BUFFER, 8).unwrap(),
        [0, 0, 0x2c, 0, 0, 0, 0, 0]
    );
    assert_eq!(mem.read_u64(EVENT_RING + 2 * TRB_SIZE), 0);

    // The guest posts the next transfer and gets the release there.
    let next = DCI3_WRAP_RING + TRB_SIZE;
    write_dci3_normal_trb(&mut mem, next, DCI3_BUFFER, true);
    mem.write_u32(next + 12, (TRB_TYPE_NORMAL << 10) | IOC | 1);
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE + 4, 4, u64::from(DCI3), &mut mem));
    assert_success_dci3_transfer_event(&mem, EVENT_RING + 2 * TRB_SIZE, next);
    assert_eq!(mem.read_bytes(DCI3_BUFFER, 8).unwrap(), [0; 8]);
}

#[test]
fn a_link_first_ring_without_plain_ioc_trbs_is_still_reused() {
    // Windows sets Chain, for the Event Data TRB that follows.
    const CHAIN: u32 = 1 << 4;
    for flags in [0, CHAIN] {
        let (_, mem, release_sent) = link_first_ring_after_the_press(flags);
        assert!(release_sent, "flags {flags:#x}");
        assert_eq!(mem.read_bytes(DCI3_WRAP_BUFFER, 8).unwrap(), [0; 8]);
    }
}
