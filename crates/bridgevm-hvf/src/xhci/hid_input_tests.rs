//! Interrupt-IN endpoints for the keyboard (3), pointer (5) and optional gamepad (7).

use super::guest_test_support::*;
use super::test_support::TRB_SIZE;
use super::*;
use crate::fwcfg::GuestMemoryMut;

const NORMAL: u32 = 1 << 10;
const TOGGLE_CYCLE: u32 = 1 << 1;
const CONFIGURE_ENDPOINT: u32 = (1 << 24) | (12 << 10);
const DISABLE_SLOT: u32 = (1 << 24) | (10 << 10);
const COOKIE: u64 = 0xffff_920e_011c_1883;
const SPACE: [u8; 8] = [0, 0, 0x2c, 0, 0, 0, 0, 0];
const NO_KEY: [u8; 8] = [0; 8];

/// An endpoint and where the guest keeps its ring and report buffers.
#[derive(Clone, Copy)]
struct Hid {
    ep: u32,
    ring: u64,
    buffers: u64,
}
const KEYBOARD: Hid = Hid {
    ep: 3,
    ring: 0x9000,
    buffers: 0x9800,
};
const POINTER: Hid = Hid {
    ep: 5,
    ring: 0x9400,
    buffers: 0x9c00,
};

impl Hid {
    const fn trb(self, index: u64) -> u64 {
        self.ring + index * TRB_SIZE
    }

    const fn buffer(self, index: u64) -> u64 {
        self.buffers + index * 0x20
    }

    const fn normal(self, index: u64, flags: u32) -> RawTrb {
        (self.buffer(index), 8, NORMAL | flags)
    }

    const fn event(self) -> u32 {
        (1 << 24) | (self.ep << 16) | (32 << 10)
    }

    const fn output_context(self) -> u64 {
        OUTPUT_CONTEXT + self.ep as u64 * 32
    }

    fn dequeue(self, guest: &Guest) -> u64 {
        guest.xhci.hid_endpoints[usize::from(self.ep == 5)].dequeue
    }
}

impl Guest {
    fn configure(&mut self, added: &[Hid], dropped: &[Hid]) {
        let flags = |hids: &[Hid]| hids.iter().map(|hid| 1 << hid.ep).sum();
        self.mem.write_u32(INPUT_CONTEXT, flags(dropped));
        self.mem.write_u32(INPUT_CONTEXT + 4, flags(added));
        for hid in added {
            let context = INPUT_CONTEXT + 0x20 + u64::from(hid.ep) * 32;
            self.mem
                .write_u32(context + 4, (3 << 1) | (7 << 3) | (8 << 16));
            self.mem.write_u64(context + 8, hid.ring | 1);
            self.mem.write_u32(context + 16, 8);
        }
        self.command(INPUT_CONTEXT, CONFIGURE_ENDPOINT);
    }

    /// Both endpoints configured, with `trbs` posted on `hid`'s ring.
    fn configured(hid: Hid, trbs: &[RawTrb]) -> Self {
        let mut guest = Self::addressed();
        guest.mem.write_bytes(KEYBOARD.buffers, &[0xaa; 0x800]);
        guest.configure(&[KEYBOARD, POINTER], &[]);
        guest.write_trbs(hid.ring, trbs);
        guest
    }

    /// Queues one Space tap or pointer click: two reports.
    fn queue(&mut self, hid: Hid) {
        if hid.ep == 3 {
            self.xhci
                .queue_setup_input_actions(&[SetupInputAction::Space])
                .unwrap();
        } else {
            let position = PointerPosition::new(0x3000, 0x5000).unwrap();
            self.xhci
                .queue_pointer_input_actions(&[PointerInputAction::Click(position)])
                .unwrap();
        }
    }

    fn drain(&mut self, hid: Hid) -> bool {
        if hid.ep == 3 {
            self.xhci.process_queued_dci3_input(&mut self.mem)
        } else {
            self.xhci.process_queued_dci5_pointer_input(&mut self.mem)
        }
    }

    fn ring_hid(&mut self, hid: Hid) -> bool {
        self.ring(1, u64::from(hid.ep))
    }

    /// Clears the cycle bit of the TRB at `gpa`: posted for the other pass of the ring.
    fn flip_cycle(&mut self, gpa: u64) {
        let control = self.mem.read_u32(gpa + 12);
        self.mem.write_u32(gpa + 12, control ^ 1);
    }

    #[track_caller]
    fn assert_press(&self, hid: Hid, index: u64) {
        self.assert_report(hid, index, true);
    }

    #[track_caller]
    fn assert_release(&self, hid: Hid, index: u64) {
        self.assert_report(hid, index, false);
    }

    #[track_caller]
    fn assert_report(&self, hid: Hid, index: u64, pressed: bool) {
        let expected = match (hid.ep, pressed) {
            (3, true) => SPACE.to_vec(),
            (3, false) => NO_KEY.to_vec(),
            // A shorter report than the buffer: the last two bytes stay.
            _ => vec![u8::from(pressed), 0, 0x30, 0, 0x50, 0, 0xaa, 0xaa],
        };
        assert_eq!(self.mem.read_bytes(hid.buffer(index), 8), Some(expected));
    }

    #[track_caller]
    fn assert_untouched(&self, hid: Hid, index: u64) {
        assert_eq!(
            self.mem.read_bytes(hid.buffer(index), 8).unwrap(),
            [0xaa; 8]
        );
    }
}

#[test]
fn gamepad_reports_use_their_own_ring_and_release_after_restore() {
    let pad = Hid {
        ep: 7,
        ring: 0x9600,
        buffers: 0x9e00,
    };
    let mut guest = Guest::addressed();
    guest.configure(&[pad], &[]);
    assert_eq!(guest.mem.read_u64(pad.output_context() + 8), 0);
    guest.xhci.enable_gamepad();
    guest.configure(&[KEYBOARD, POINTER, pad], &[]);
    guest.write_trbs(
        pad.ring,
        &[
            (pad.buffer(0), 16, NORMAL | CHAIN),
            (COOKIE, 0, EVENT_DATA | IOC),
            (pad.buffer(1), 16, NORMAL | IOC),
            (pad.buffer(2), 16, NORMAL | IOC),
        ],
    );
    assert!(guest.ring_hid(pad));
    let neutral = guest.mem.read_bytes(pad.buffer(0), 15).unwrap();
    assert_eq!(neutral, [0, 64, 0, 64, 0, 0, 0, 64, 0, 64, 0, 0, 0, 0, 8]);
    assert!(!guest.ring_hid(pad), "an idle gamepad must NAK");
    let report = GamepadReport::new(0x801, 3, [0, 32767, 22, 23, 1000, 0]).unwrap();
    guest.xhci.set_gamepad_report(report);
    assert!(guest.xhci.drain_gamepad(&mut guest.mem));
    assert_eq!(
        guest.mem.read_bytes(pad.buffer(1), 15).unwrap(),
        [0, 0, 255, 127, 22, 0, 23, 0, 232, 3, 0, 0, 1, 8, 3]
    );
    assert!(!guest.ring_hid(pad));
    let data = guest.xhci.snapshot_state();
    guest.xhci.restore_state(&data);
    assert!(guest.xhci.drain_gamepad(&mut guest.mem));
    assert_eq!(guest.mem.read_bytes(pad.buffer(2), 15).unwrap(), neutral);
    assert_eq!(guest.xhci.hid_endpoints_running(), [true, true]);
}

#[test]
fn configure_endpoint_starts_what_it_adds_and_stops_what_it_drops() {
    let mut guest = Guest::addressed();
    guest.configure(&[KEYBOARD], &[]);
    assert_eq!(guest.mem.read_u64(POINTER.output_context() + 8), 0);
    guest.configure(&[POINTER], &[]);
    for hid in [KEYBOARD, POINTER] {
        let context = |offset| guest.mem.read_u32(hid.output_context() + offset);
        let copied = (3 << 1) | (7 << 3) | (8 << 16);
        let expected = [1, copied, hid.ring as u32 | 1, 0, 8];
        assert_eq!([0, 4, 8, 12, 16].map(context), expected);
    }

    guest.write_trbs(POINTER.ring, &[POINTER.normal(0, 0)]);
    guest.configure(&[], &[POINTER]);
    assert_eq!(guest.mem.read_u32(POINTER.output_context()) & 7, 0);
    assert_eq!(guest.mem.read_u64(POINTER.output_context() + 8), 0);
    guest.queue(POINTER);
    assert!(!guest.drain(POINTER));
    assert_ne!(guest.xhci.hid_endpoints[0].dequeue, 0);
}

#[test]
fn an_idle_transfer_waits_for_input_and_each_report_takes_one() {
    for (hid, code, residual) in [(KEYBOARD, 1, 0), (POINTER, 13, 2)] {
        // Working without an output context too.
        for output in [OUTPUT_CONTEXT, 0] {
            let mut guest = Guest::configured(hid, &[hid.normal(0, 0), hid.normal(1, 0)]);
            guest.mem.write_u64(SLOT1_DCBAA_ENTRY, output);
            // Completing an idle poll would make the guest poll again at once, forever.
            assert!(!guest.ring_hid(hid));
            assert_eq!(guest.events(0), []);

            guest.queue(hid);
            assert!(guest.drain(hid));
            guest.assert_press(hid, 0);
            guest.assert_untouched(hid, 1);
            assert!(guest.drain(hid));
            guest.assert_release(hid, 1);
            assert!(!guest.drain(hid));
            assert_eq!(
                guest.events(0),
                [0, 1].map(|index| (hid.trb(index), code, residual, hid.event()))
            );
            if output != 0 {
                let dequeue = guest.mem.read_u64(hid.output_context() + 8);
                assert_eq!(dequeue, hid.trb(2) | 1);
            }
        }
    }
}

#[test]
fn doorbells_send_keys_but_leave_pointer_reports_to_the_platforms_pacing() {
    let mut guest = Guest::configured(KEYBOARD, &[KEYBOARD.normal(0, 0), KEYBOARD.normal(1, 0)]);
    guest.write_trbs(POINTER.ring, &[POINTER.normal(0, 0)]);
    guest.queue(KEYBOARD);
    guest.queue(POINTER);
    assert!(guest.ring_hid(KEYBOARD));
    guest.assert_press(KEYBOARD, 0);
    assert!(!guest.ring_hid(POINTER));
    // Any other register write picks up a waiting key, too.
    assert!(guest.xhci.mmio_write_with_mem(0x14, 4, 0, &mut guest.mem));
    guest.assert_release(KEYBOARD, 1);
    guest.assert_untouched(POINTER, 0);
}

#[test]
fn a_transfer_of_the_other_cycle_is_not_the_controllers_yet() {
    for hid in [KEYBOARD, POINTER] {
        let mut guest = Guest::configured(hid, &[hid.normal(0, 0)]);
        guest.flip_cycle(hid.trb(0));
        guest.queue(hid);
        assert!(!guest.ring_hid(hid));
        guest.assert_untouched(hid, 0);
        assert_eq!(hid.dequeue(&guest), hid.trb(0));
        assert!(!guest.drain(hid));
        guest.assert_untouched(hid, 0);
    }
}

#[test]
fn a_link_trb_is_followed_into_the_next_cycle() {
    for hid in [KEYBOARD, POINTER] {
        let link = (hid.trb(4), 0, LINK | TOGGLE_CYCLE);
        let mut guest = Guest::configured(hid, &[hid.normal(0, 0), link]);
        guest.write_trbs(hid.trb(4), &[hid.normal(1, 0)]);
        guest.queue(hid);
        assert!(guest.drain(hid));
        // The TRB at the target is still of the old cycle.
        assert!(!guest.ring_hid(hid));
        assert_eq!(hid.dequeue(&guest), hid.trb(4));
        guest.flip_cycle(hid.trb(4));
        assert!(guest.drain(hid));
        guest.assert_release(hid, 1);
        let dequeue = guest.mem.read_u64(hid.output_context() + 8);
        assert_eq!(dequeue, hid.trb(5));
    }
}

#[test]
fn a_report_waits_for_a_buffer_that_can_take_it() {
    // Too short: the guest gets an idle report instead.
    let (buffer, _, control) = KEYBOARD.normal(0, 0);
    let short = (buffer, 4, control);
    let mut guest = Guest::configured(KEYBOARD, &[short, KEYBOARD.normal(1, 0)]);
    guest.queue(KEYBOARD);
    assert!(guest.drain(KEYBOARD));
    let written = guest.mem.read_bytes(buffer, 8).unwrap();
    assert_eq!(written, [0, 0, 0, 0, 0xaa, 0xaa, 0xaa, 0xaa]);
    assert!(guest.drain(KEYBOARD));
    guest.assert_press(KEYBOARD, 1);

    for hid in [KEYBOARD, POINTER] {
        let mut guest = Guest::configured(hid, &[(0x9_0000, 8, NORMAL)]);
        guest.queue(hid);
        assert!(!guest.drain(hid), "the buffer is not guest memory");
        assert_eq!(guest.events(0), []);
        guest.write_trbs(hid.ring, &[hid.normal(0, 0)]);
        assert!(guest.drain(hid));
        guest.assert_press(hid, 0);
    }
}

/// Windows chains each interrupt-IN Normal TRB to an Event Data TRB with the request's cookie, on
/// interrupter 1. With the Link TRB between them, the report once completed without its cookie
/// and left an orphan Event Data TRB that blocked the endpoint: input froze.
#[test]
fn event_data_transfers_complete_with_their_cookie_wherever_the_link_trb_is() {
    for (hid, code, length) in [(KEYBOARD, 1, 8), (POINTER, 13, 6)] {
        let event_data = |cookie| (cookie, INTERRUPTER_1, EVENT_DATA | IOC);
        let transfers = [
            hid.normal(0, CHAIN),
            event_data(COOKIE),
            hid.normal(1, CHAIN),
            event_data(COOKIE + 1),
        ];
        for before_link in 0..=transfers.len() {
            let (first, second) = transfers.split_at(before_link);
            let link = (hid.trb(8), 0, LINK | TOGGLE_CYCLE | CHAIN);
            let mut guest = Guest::configured(hid, &[first, &[link]].concat());
            guest.write_trbs(hid.trb(8), second);
            for index in 0..second.len() as u64 {
                guest.flip_cycle(hid.trb(8 + index));
            }
            guest.queue(hid);
            assert!(guest.drain(hid) && guest.drain(hid), "{before_link}");
            guest.assert_press(hid, 0);
            guest.assert_release(hid, 1);
            let control = hid.event() | EVENT_DATA_FLAG;
            let events = [COOKIE, COOKIE + 1].map(|cookie| (cookie, code, length, control));
            assert_eq!(guest.events(1), events);
            assert_eq!(guest.events(0), []);
        }
    }
}

/// A guest that is slow to post the next transfer still has the completed ones in its ring. Going
/// back to one loses the report and completes a request the guest has already finished with.
#[test]
fn a_report_waits_for_the_next_transfer_and_never_takes_a_completed_one() {
    let event_data = |index| (COOKIE + index, INTERRUPTER_1, EVENT_DATA | IOC);
    for hid in [KEYBOARD, POINTER] {
        for windows in [true, false] {
            let transfer = |index| match windows {
                true => vec![hid.normal(index, CHAIN), event_data(index)],
                false => vec![hid.normal(index, IOC)],
            };
            let events = usize::from(windows);
            // Three transfers and a Link TRB back to the first; two are posted at a time.
            let slots = transfer(0).len() as u64;
            let mut guest = Guest::configured(hid, &[transfer(0), transfer(1)].concat());
            guest.write_trbs(hid.trb(3 * slots), &[(hid.ring, 0, LINK | TOGGLE_CYCLE)]);
            guest.queue(hid);
            assert!(guest.drain(hid) && guest.drain(hid));

            // Mid-ring, then with the Link TRB crossed and the base not posted again yet.
            for (index, slot) in [(2, 2 * slots), (3, 0)] {
                if guest.events(events).len() == 2 {
                    guest.queue(hid);
                }
                let before = guest.events(events);
                assert!(
                    !guest.drain(hid) && !guest.ring_hid(hid),
                    "{windows} {index}"
                );
                assert_eq!(guest.events(events), before);
                guest.write_trbs(hid.trb(slot), &transfer(index));
                if index == 3 {
                    (0..slots).for_each(|trb| guest.flip_cycle(hid.trb(trb)));
                }
                assert!(guest.drain(hid), "{windows} {index}");
                guest.assert_report(hid, index, index == 2);
            }
        }
    }
}

#[test]
fn a_pointer_waits_for_the_first_transfer() {
    let mut guest = Guest::configured(POINTER, &[]);
    guest.queue(POINTER);
    assert!(!guest.drain(POINTER));
    guest.write_trbs(POINTER.ring, &[POINTER.normal(0, 0)]);
    assert!(guest.drain(POINTER));
    guest.assert_press(POINTER, 0);
}

#[test]
fn readdressing_the_device_keeps_the_keyboard_ring() {
    let trbs = [0, 1, 2].map(|index| KEYBOARD.normal(index, 0));
    let mut guest = Guest::configured(KEYBOARD, &trbs);
    guest.queue(KEYBOARD);
    assert!(guest.drain(KEYBOARD) && guest.drain(KEYBOARD));
    for output in [0x8400, 0x8800] {
        guest.mem.write_u64(SLOT1_DCBAA_ENTRY, output);
        guest.mem.write_u32(INPUT_CONTEXT + 4, 0b11);
        guest.address_device();
        assert_eq!(guest.mem.read_u64(output + 0x68), KEYBOARD.trb(2) | 1);
    }
    guest.queue(KEYBOARD);
    assert!(guest.drain(KEYBOARD));
    guest.assert_press(KEYBOARD, 2);

    // Address Device can also bring a new ring.
    let mut guest = Guest::addressed();
    guest.mem.write_u32(INPUT_CONTEXT + 4, 0b1011);
    guest.mem.write_u64(INPUT_CONTEXT + 0x88, KEYBOARD.ring | 1);
    guest.address_device();
    guest.write_trbs(KEYBOARD.ring, &[KEYBOARD.normal(0, 0)]);
    guest.queue(KEYBOARD);
    assert!(guest.drain(KEYBOARD));
}

#[test]
fn input_never_reaches_a_ring_from_before_a_reset() {
    for hid in [KEYBOARD, POINTER] {
        // Disable Slot keeps queued input for the next ring; a controller reset drops it.
        for reset in [false, true] {
            let mut guest = Guest::configured(hid, &[hid.normal(0, 0)]);
            guest.queue(hid);
            if reset {
                guest.xhci.mmio_write(0x40, 4, u64::from(USB_CMD_HCRST));
            } else {
                guest.command(0, DISABLE_SLOT);
            }
            assert!(!guest.drain(hid) && !guest.ring_hid(hid));
            guest.assert_untouched(hid, 0);

            guest.reset_rings(reset);
            guest.address_device();
            guest.configure(&[hid], &[]);
            guest.write_trbs(hid.ring, &[hid.normal(1, 0)]);
            assert_eq!(guest.drain(hid), !reset);
            if reset {
                guest.queue(hid);
                assert!(guest.drain(hid));
            }
            guest.assert_press(hid, 1);
        }
    }
}

impl Guest {
    /// What a driver programs again after a controller reset.
    fn reset_rings(&mut self, reset: bool) {
        if reset {
            let buffers = self.mem.read_bytes(KEYBOARD.buffers, 0x800).unwrap();
            self.reset_controller();
            self.mem.write_bytes(KEYBOARD.buffers, &buffers);
        }
    }
}
