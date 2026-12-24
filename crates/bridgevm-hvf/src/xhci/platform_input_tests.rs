use super::platform_test_support::*;
use crate::fwcfg::GuestMemoryMut;
use crate::msix::MsixMessage;
use crate::platform_virt::{MmioOp, MmioOutcome, XhciHidBootKeyQueueError};
use crate::xhci::{
    PointerInputAction, PointerPosition, SetupInputAction, XhciSetupInputQueueError,
};
use crate::{machine, pcie};
use std::time::{Duration, Instant};

#[test]
fn a_completion_interrupts_until_it_is_acknowledged_and_sends_one_msix_message() {
    let (mut platform, mut mem) = configured_platform();
    let mut read = |offset| {
        let read = MmioOp::Read { size: 4 };
        match platform.on_mmio(XHCI_BAR0 + offset, read, &mut mem) {
            MmioOutcome::ReadValue(value) => value,
            other => panic!("{other:?}"),
        }
    };
    assert_eq!([read(0x1020), read(0x44) & 8], [3, 8]);
    let next_event = EVENT_RING + TRB_SIZE;
    write_bar(&mut platform, &mut mem, 0x1038, 8, next_event | 8);
    let mut read = |offset| {
        let read = MmioOp::Read { size: 4 };
        platform.on_mmio(XHCI_BAR0 + offset, read, &mut mem)
    };
    assert_eq!(read(0x1020), MmioOutcome::ReadValue(2));
    assert_eq!(read(0x1038), MmioOutcome::ReadValue(next_event));

    let message = MsixMessage {
        vector: 0,
        address: machine::GIC_ITS.base + 0x40,
        data: 0x83,
    };
    let table = u64::from(pcie::XHCI_MSIX_TABLE_OFFSET);
    write_bar(&mut platform, &mut mem, table, 8, message.address);
    write_bar(
        &mut platform,
        &mut mem,
        table + 8,
        8,
        u64::from(message.data),
    );
    let control = u16::from(pcie::XHCI_MSIX_CAP_OFFSET) + 2;
    write_pci_config(&mut platform, &mut mem, control, 2, 0x8000);
    write_bar(&mut platform, &mut mem, 0x40, 4, 5);
    write_trb(&mut mem, COMMAND_RING + TRB_SIZE, 0, 0, command(9));
    write_bar(&mut platform, &mut mem, 0x2000, 4, 0);
    assert_eq!(read_u64(&mem, next_event), COMMAND_RING + TRB_SIZE);
    assert_eq!(platform.take_pending_msix(), [message]);
}

#[test]
fn queued_keys_reach_transfers_the_guest_already_posted() {
    let (mut platform, mut mem) = configured_platform();
    (0..6).for_each(|index| post_key_transfer(&mut mem, index));
    let win_r = SetupInputAction::Key {
        name: "win+r",
        modifier: 0x08,
        usage: 0x15,
    };
    platform
        .queue_xhci_setup_input_actions_with_mem(
            &[SetupInputAction::Tab, win_r, SetupInputAction::Enter],
            &mut mem,
        )
        .unwrap();
    for (index, modifier, usage) in [(0, 0, 0x2b), (2, 8, 0x15), (4, 0, 0x28)] {
        assert_eq!(key_report(&mem, index), [modifier, 0, usage, 0, 0, 0, 0, 0]);
        assert_eq!(key_report(&mem, index + 1), [0; 8]);
    }
}

#[test]
fn refused_input_sends_nothing() {
    let (mut platform, mut mem) = configured_platform();
    post_key_transfer(&mut mem, 0);
    assert_eq!(
        platform.queue_xhci_hid_boot_key_usage(0x04),
        Err(XhciHidBootKeyQueueError::UnsupportedUsage { usage: 0x04 })
    );
    assert_eq!(
        platform.queue_xhci_setup_input_actions(&[]),
        Err(XhciSetupInputQueueError::EmptySequence)
    );
    ring_hid(&mut platform, &mut mem, DCI3);
    assert_eq!(read_u64(&mem, EVENT_RING + TRB_SIZE), 0);
}

/// The boot key used up the ring before setup input was queued. Windows then posts at the ring's
/// base again, and does not always ring the doorbell.
#[test]
fn keys_wait_for_transfers_posted_later() {
    let ways_to_notice: [fn(&mut _, &mut _); 3] = [
        |platform, mem| ring_hid(platform, mem, DCI3),
        |platform, mem| write_bar(platform, mem, 0x1038, 8, (EVENT_RING + 3 * TRB_SIZE) | 8),
        |platform, mem| {
            let read = MmioOp::Read { size: 4 };
            platform.on_mmio(machine::UART.base + 0x18, read, mem);
        },
    ];
    for notice in ways_to_notice {
        let (mut platform, mut mem) = configured_platform();
        (0..2).for_each(|index| post_key_transfer(&mut mem, index));
        platform.queue_xhci_hid_boot_key_usage(0x2c).unwrap();
        for _ in 0..2 {
            ring_hid(&mut platform, &mut mem, DCI3);
        }
        assert_eq!(key_report(&mem, 0), [0, 0, 0x2c, 0, 0, 0, 0, 0]);
        assert!(mem.write_bytes(DCI3_RING, &[0; 32]));

        platform
            .queue_xhci_setup_input_actions_with_mem(&[SetupInputAction::Enter], &mut mem)
            .unwrap();
        assert_eq!(platform.pending_keyboard_reports(), 2);
        post_key_transfer(&mut mem, 0);
        notice(&mut platform, &mut mem);
        assert_eq!(key_report(&mem, 0), [0, 0, 0x28, 0, 0, 0, 0, 0]);
        post_key_transfer(&mut mem, 1);
        notice(&mut platform, &mut mem);
        assert_eq!(key_report(&mem, 1), [0; 8]);

        post_key_transfer(&mut mem, 2);
        notice(&mut platform, &mut mem);
        assert_eq!(read_u64(&mem, EVENT_RING + 5 * TRB_SIZE), 0);
    }
}

#[test]
fn pointer_reports_leave_at_their_own_interval_whatever_the_guest_writes() {
    for (pointer_interval, interval) in [(None, 30), (Some(8), 8)] {
        let interval = Duration::from_millis(interval);
        let (mut platform, mut mem) = configured_platform();
        for index in 0..3 {
            let trb = DCI5_RING + TRB_SIZE * index;
            write_trb(&mut mem, trb, POINTER_BUFFER, 6, NORMAL);
        }
        platform.set_xhci_report_interval(Duration::from_millis(30));
        if let Some(pointer) = pointer_interval {
            platform.set_xhci_pointer_report_interval(Duration::from_millis(pointer));
        }
        let start = Instant::now();
        platform.set_host_now(start);
        let position = PointerPosition::new(1_024, 2_048).unwrap();
        let actions = [
            PointerInputAction::Move(position),
            PointerInputAction::Click(position),
        ];
        platform
            .queue_xhci_pointer_input_actions_with_mem(&actions, &mut mem)
            .unwrap();
        for sent in 1..=3 {
            let due = start + interval * sent;
            platform.set_host_now(due - Duration::from_millis(1));
            platform.drain_xhci_pointer_input_reports(&mut mem);
            ring_hid(&mut platform, &mut mem, DCI5);
            let acknowledged = EVENT_RING + TRB_SIZE * u64::from(sent + 1);
            write_bar(&mut platform, &mut mem, 0x1038, 8, acknowledged | 8);
            let stats = platform.xhci_pointer_input_report_stats();
            let emitted = stats.emitted_move_reports
                + stats.emitted_button_reports
                + stats.emitted_release_reports;
            assert_eq!(emitted, u64::from(sent));
            platform.set_host_now(due);
            platform.drain_xhci_pointer_input_reports(&mut mem);
        }
        let buttons = mem.read_bytes(POINTER_BUFFER, 1).unwrap();
        assert_eq!(buttons, [0]);
    }
}
