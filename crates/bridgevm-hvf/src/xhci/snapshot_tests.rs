use super::configure_endpoint_pointer_tests::{
    setup_configure_endpoint_with_pointer, DCI5, DCI5_RING,
};
use super::configure_endpoint_tests::{
    assert_success_dci3_transfer_event, write_dci3_normal_trb, DCI3, DCI3_BUFFER, DCI3_RING,
    DCI3_WRAP_BUFFER,
};
use super::pointer_input_report::MAX_POINTER_INPUT_ACTIONS;
use super::test_support::{
    assert_success_completion, command_control, setup_secondary_event_ring, TestRam, CMD_RING,
    DOORBELL_BASE, ENABLE_SLOT_ID, EVENT_RING, TRB_SIZE,
};
use super::*;
use crate::fwcfg::GuestMemoryMut;
use crate::msix::MsixMessage;

const RAM_BYTES: usize = 0x9000;
const TRB_TYPE_STOP_ENDPOINT: u32 = 15;
const MESSAGE: MsixMessage = MsixMessage {
    vector: 0,
    address: 0x0808_0040,
    data: 0x83,
};

fn restored(xhci: &XhciController) -> XhciController {
    let mut fresh = XhciController::new();
    fresh.restore_state(&xhci.snapshot_state());
    fresh
}

fn key(usage: u8, modifier: u8) -> SetupInputAction {
    SetupInputAction::Key {
        name: "test",
        modifier,
        usage,
    }
}

fn keyboard_reports(xhci: &mut XhciController) -> Vec<[u8; 8]> {
    let queue = &mut xhci.boot_keyboard_report_queue;
    std::iter::from_fn(|| {
        let report = queue.peek()?;
        queue.pop_front();
        Some(report.bytes())
    })
    .collect()
}

fn next_pointer_report(xhci: &mut XhciController) -> Option<[u8; 6]> {
    let report = xhci.pointer_input_report_queue.peek()?;
    xhci.record_pointer_input_report_emitted(report);
    xhci.pointer_input_report_queue.pop_front();
    Some(report.bytes())
}

fn pointer_reports(xhci: &mut XhciController) -> Vec<[u8; 6]> {
    std::iter::from_fn(|| next_pointer_report(xhci)).collect()
}

/// What the guest does after the restore: takes the queued key, then stops the pointer endpoint.
/// Returns the MSI-X messages of each step and all of guest RAM.
fn continue_guest(
    xhci: &mut XhciController,
    mem: &mut TestRam,
) -> (Vec<Vec<MsixMessage>>, Vec<u8>) {
    let mut messages = Vec::new();
    for _ in 0..2 {
        assert!(xhci.process_queued_dci3_input(mem));
        messages.push(xhci.raise_pending_interrupter_msix(true, false));
    }
    assert!(!xhci.process_queued_dci3_input(mem), "both reports are out");
    mem.write_u32(
        CMD_RING + TRB_SIZE + 12,
        command_control(TRB_TYPE_STOP_ENDPOINT, ENABLE_SLOT_ID) | (DCI5 << 16),
    );
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, mem));
    messages.push(xhci.raise_pending_interrupter_msix(true, false));
    (messages, mem.read_bytes(0, RAM_BYTES).unwrap())
}

#[test]
fn restored_controller_delivers_the_queued_key_and_continues_like_the_original() {
    // Given: a running controller past its first command, the pointer endpoint waiting on an armed
    // transfer, and a key queued but not read yet.
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(RAM_BYTES);
    xhci.mmio_write(0x40, 4, 1 | 4); // Run, interrupter enable
    xhci.mmio_write(0x54, 4, 2);
    xhci.mmio_write(0x440, 4, 1 << 17 | 1 << 4); // clear the connect change, reset the port
    let table = u64::from(XHCI_MSIX_TABLE_OFFSET);
    xhci.mmio_write(table, 8, MESSAGE.address);
    xhci.mmio_write(table + 8, 8, u64::from(MESSAGE.data)); // and unmask
    setup_configure_endpoint_with_pointer(&mut xhci, &mut mem);
    setup_secondary_event_ring(&mut xhci, &mut mem);
    xhci.mmio_write(0x1024, 4, 4000);
    write_dci3_normal_trb(&mut mem, DCI3_RING + TRB_SIZE, DCI3_WRAP_BUFFER, true);
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));
    assert_eq!(
        xhci.raise_pending_interrupter_msix(true, false),
        [MESSAGE],
        "the command completion"
    );
    assert!(!xhci.mmio_write_with_mem(DOORBELL_BASE + 4, 4, u64::from(DCI5), &mut mem));
    assert!(xhci.queue_boot_keyboard_space());

    // When: a fresh controller takes over with the same guest RAM.
    let mut fresh = restored(&xhci);
    let mut fresh_mem = TestRam::new(RAM_BYTES);
    assert!(fresh_mem.write_bytes(0, &mem.read_bytes(0, RAM_BYTES).unwrap()));

    // Then: every register reads the same.
    let registers = (0..0x500).chain(0x1000..0x1220).chain(table..table + 0x100);
    for offset in registers.step_by(4) {
        assert_eq!(
            fresh.mmio_read(offset, 4),
            xhci.mmio_read(offset, 4),
            "register {offset:#x}"
        );
    }

    // Then: the guest gets the same reports, events and interrupts as it would have.
    let (messages, ram) = continue_guest(&mut fresh, &mut fresh_mem);
    assert_eq!(messages, [[MESSAGE], [MESSAGE], [MESSAGE]]);
    assert_eq!(
        fresh_mem.read_bytes(DCI3_BUFFER, 8).unwrap(),
        [0, 0, 0x2c, 0, 0, 0, 0, 0]
    );
    assert_eq!(fresh_mem.read_bytes(DCI3_WRAP_BUFFER, 8).unwrap(), [0; 8]);
    let event = |index| EVENT_RING + TRB_SIZE * index;
    assert_success_dci3_transfer_event(&fresh_mem, event(1), DCI3_RING);
    assert_success_dci3_transfer_event(&fresh_mem, event(2), DCI3_RING + TRB_SIZE);
    // The transfer armed before the snapshot is reported as stopped (code 26).
    assert_eq!(fresh_mem.read_u64(event(3)), DCI5_RING);
    assert_eq!(fresh_mem.read_u32(event(3) + 8), 26 << 24 | 8);
    assert_success_completion(&fresh_mem, event(4), CMD_RING + TRB_SIZE, ENABLE_SLOT_ID);
    assert!((messages, ram) == continue_guest(&mut xhci, &mut mem));
}

#[test]
fn a_key_held_at_the_snapshot_is_released_after_the_restore() {
    // Given: the guest has read Left going down, and its `up` has not come.
    let mut xhci = XhciController::new();
    let mut mem = TestRam::new(RAM_BYTES);
    setup_configure_endpoint_with_pointer(&mut xhci, &mut mem);
    write_dci3_normal_trb(&mut mem, DCI3_RING + TRB_SIZE, DCI3_WRAP_BUFFER, true);
    assert!(mem.write_bytes(DCI3_WRAP_BUFFER, &[0xbb; 8]));
    assert!(xhci.mmio_write_with_mem(DOORBELL_BASE, 4, 0, &mut mem));
    xhci.queue_setup_input_hold(key(0x50, 0), true).unwrap();
    assert!(xhci.process_queued_dci3_input(&mut mem));
    assert_eq!(mem.read_bytes(DCI3_BUFFER, 8).unwrap()[2], 0x50);

    // When: a fresh controller takes over and the guest polls again.
    let mut fresh = restored(&xhci);
    assert!(fresh.mmio_write_with_mem(DOORBELL_BASE + 4, 4, u64::from(DCI3), &mut mem));

    // Then: the guest reads an empty report, and later input does not carry the key.
    assert_eq!(mem.read_bytes(DCI3_WRAP_BUFFER, 8).unwrap(), [0; 8]);
    let stats = fresh.setup_input_report_stats();
    assert_eq!(stats.queued_reports, 1);
    assert_eq!(stats.emitted_release_reports, 1);
    fresh.queue_setup_input_actions(&[key(0x04, 0)]).unwrap();
    assert_eq!(
        keyboard_reports(&mut fresh),
        [[0, 0, 0x04, 0, 0, 0, 0, 0], [0; 8]]
    );
}

#[test]
fn a_tap_of_an_already_held_key_restores_as_one_release() {
    let mut xhci = XhciController::new();
    let left = key(0x50, 0);
    xhci.queue_setup_input_hold(left, true).unwrap();
    keyboard_reports(&mut xhci);
    xhci.queue_setup_input_actions(&[left]).unwrap();
    assert_eq!(keyboard_reports(&mut restored(&xhci)), [[0; 8]]);
}

#[test]
fn restore_does_not_insert_an_extra_release_between_two_taps() {
    let mut xhci = XhciController::new();
    xhci.queue_setup_input_actions(&[SetupInputAction::Tab, SetupInputAction::Enter])
        .unwrap();
    // The guest took Tab's press before suspend. Its release is still queued.
    xhci.boot_keyboard_report_queue.pop_front();
    let mut fresh = restored(&xhci);
    assert_eq!(keyboard_reports(&mut fresh), keyboard_reports(&mut xhci));
    assert_eq!(fresh.setup_input_report_stats().queued_reports, 3);
}

#[test]
fn text_queued_at_the_snapshot_is_typed_without_the_held_key() {
    // Given: Left is held, and of "Ll" only the first key report was read.
    let mut xhci = XhciController::new();
    xhci.queue_setup_input_hold(key(0x50, 0), true).unwrap();
    keyboard_reports(&mut xhci);
    xhci.queue_setup_input_actions(&[key(0x0f, 2), key(0x0f, 0)])
        .unwrap();
    xhci.boot_keyboard_report_queue.pop_front();

    // Then: L goes up, Left with it, and the second l is typed.
    assert_eq!(
        keyboard_reports(&mut restored(&xhci)),
        [
            [0, 0, 0x50, 0, 0, 0, 0, 0],
            [0; 8],
            [0, 0, 0x0f, 0, 0, 0, 0, 0],
            [0; 8]
        ]
    );
}

#[test]
fn a_full_keyboard_queue_and_an_idle_one_restore_as_they_were() {
    let mut xhci = XhciController::new();
    assert!(keyboard_reports(&mut restored(&xhci)).is_empty());
    assert!(pointer_reports(&mut restored(&xhci)).is_empty());

    xhci.queue_setup_input_actions(&[key(0x04, 2); 32]).unwrap();
    let mut fresh = restored(&xhci);
    // VirtPlatform drains as many reports as these counters say are waiting.
    assert_eq!(fresh.setup_input_report_stats().queued_reports, 64);
    assert_eq!(keyboard_reports(&mut fresh), keyboard_reports(&mut xhci));
}

#[test]
fn a_drag_continues_to_its_last_position_and_releases_the_button() {
    // Given: the guest has read the press; a move and a scroll wait.
    let mut xhci = XhciController::new();
    let at = |x| PointerPosition::new(x, 7).unwrap();
    xhci.queue_pointer_input_actions(&[
        PointerInputAction::Press {
            position: at(1),
            buttons: 1,
        },
        PointerInputAction::Move(at(2)),
        PointerInputAction::Scroll {
            position: at(3),
            delta: -1,
        },
    ])
    .unwrap();
    next_pointer_report(&mut xhci).unwrap();

    let mut fresh = restored(&xhci);
    assert_eq!(
        pointer_reports(&mut fresh),
        [
            [1, 2, 0, 7, 0, 0],
            [1, 3, 0, 7, 0, 0xff],
            [0, 3, 0, 7, 0, 0]
        ]
    );

    // With nothing waiting, the held button alone is released where the pointer is.
    pointer_reports(&mut xhci);
    assert_eq!(pointer_reports(&mut restored(&xhci)), [[0, 3, 0, 7, 0, 0]]);
}

#[test]
fn a_full_pointer_queue_restores_and_still_releases_a_held_button() {
    let position = PointerPosition::new(5, 7).unwrap();
    let clicks = [PointerInputAction::Click(position); MAX_POINTER_INPUT_ACTIONS];

    let mut xhci = XhciController::new();
    xhci.queue_pointer_input_actions(&clicks).unwrap();
    let mut fresh = restored(&xhci);
    assert_eq!(pointer_reports(&mut fresh), pointer_reports(&mut xhci));

    let right = PointerInputAction::Press {
        position,
        buttons: 2,
    };
    xhci.queue_pointer_input_actions(&[right]).unwrap();
    pointer_reports(&mut xhci);
    xhci.queue_pointer_input_actions(&clicks).unwrap();
    let reports = pointer_reports(&mut restored(&xhci));
    assert_eq!(
        reports.len(),
        2 * MAX_POINTER_INPUT_ACTIONS - 1,
        "the last click makes room for the release"
    );
    assert_eq!(reports[0][0], 3);
    assert_eq!(reports.last().unwrap(), &[0, 5, 0, 7, 0, 0]);
}

#[test]
fn a_long_held_gesture_restores_with_its_release() {
    let at = |x| PointerPosition::new(x, 7).unwrap();
    let mut gesture = vec![PointerInputAction::Press {
        position: at(5),
        buttons: 1,
    }];
    gesture.extend((0..88).map(|x| PointerInputAction::Move(at(5 + x))));
    gesture.push(PointerInputAction::Release(at(92)));
    let mut xhci = XhciController::new();
    xhci.queue_pointer_input_actions(&gesture).unwrap();
    for _ in 0..30 {
        next_pointer_report(&mut xhci).unwrap();
    }
    let rest = pointer_reports(&mut restored(&xhci));
    assert_eq!(rest, pointer_reports(&mut xhci));
    assert_eq!(rest.last(), Some(&[0, 92, 0, 7, 0, 0]));
}

#[test]
fn the_event_interrupt_status_is_restored_and_an_older_snapshot_reads_as_set() {
    const USBSTS: u64 = 0x44;
    // Idle and halted: HCHalted alone.
    let idle = XhciController::new();
    assert_eq!(idle.mmio_read(USBSTS, 4), 0x1);
    assert_eq!(restored(&idle).mmio_read(USBSTS, 4), 0x1);

    // A message was sent and the guest has not acknowledged EINT yet.
    let mut sent = XhciController::new();
    sent.interrupter_message_sent(0);
    let mut fresh = restored(&sent);
    assert_eq!(fresh.mmio_read(USBSTS, 4), 0x9);
    fresh.mmio_write(USBSTS, 4, 0x8);
    assert_eq!(restored(&fresh).mmio_read(USBSTS, 4), 0x1);

    // Version 1 ended before this bit, so whether the guest owes an acknowledgement is unknown.
    let mut old = idle.snapshot_state();
    old[0] = 1;
    old.pop();
    let mut fresh = XhciController::new();
    fresh.restore_state(&old);
    assert_eq!(fresh.mmio_read(USBSTS, 4), 0x9);
}
