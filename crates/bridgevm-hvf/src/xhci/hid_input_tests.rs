//! The keyboard (device context index 3) and pointer (5) interrupt-IN endpoints.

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
        match self.ep {
            3 => guest.xhci.slot1_dci3_dequeue,
            _ => guest.xhci.slot1_dci5_dequeue,
        }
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
            assert!(self.xhci.queue_boot_keyboard_space());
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
    assert_ne!(guest.xhci.slot1_dci3_dequeue, 0);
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
        // A host-side drain does take a ring the guest reposted from its base.
        assert!(guest.drain(hid));
        guest.assert_press(hid, 0);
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
        assert_eq!(
            hid.dequeue(&guest),
            if hid.ep == 3 { hid.trb(4) } else { hid.trb(1) }
        );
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

/// Linux and EDK2 post one new IOC transfer per report, so the TRB at the ring's base stays a
/// completed one until the ring wraps. Windows' rings, without plain IOC transfers, are reused.
#[test]
fn only_rings_without_plain_ioc_transfers_are_reused() {
    // The base links to the first transfer, for the keyboard, or the first transfer is followed
    // by a link back to it.
    for hid in [KEYBOARD, POINTER] {
        for (flags, reused) in [(IOC, false), (CHAIN, true), (0, true)] {
            let mut guest = Guest::configured(hid, &[]);
            if hid.ep == 3 {
                guest.write_trbs(hid.ring, &[(hid.trb(4), 0, LINK)]);
                guest.write_trbs(hid.trb(4), &[hid.normal(0, flags)]);
            } else {
                let link = (hid.ring, 0, LINK | TOGGLE_CYCLE);
                guest.write_trbs(hid.ring, &[hid.normal(0, flags), link]);
            }
            guest.queue(hid);
            assert!(guest.drain(hid));
            guest.assert_press(hid, 0);
            assert_eq!(guest.drain(hid), reused, "{flags:#x}");
            if reused {
                guest.assert_release(hid, 0);
                continue;
            }
            let next = hid.dequeue(&guest);
            guest.write_trbs(next, &[hid.normal(1, flags)]);
            if hid.ep == 5 {
                guest.flip_cycle(next);
            }
            assert!(guest.drain(hid));
            guest.assert_release(hid, 1);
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

/// Windows leaves its transfers in place and expects them to be used again.
#[test]
fn a_keyboard_ring_is_reused_from_its_base() {
    let normal = |index| KEYBOARD.normal(index, 0);
    let link = (KEYBOARD.ring, 0, LINK | TOGGLE_CYCLE);
    for ring in [
        vec![normal(0), normal(1)],
        vec![normal(0), normal(1), link],
        vec![normal(0), normal(1), normal(2), normal(3)],
    ] {
        let transfers = ring.iter().filter(|trb| trb.2 == NORMAL).count() as u64;
        let mut guest = Guest::configured(KEYBOARD, &ring);
        for _ in 0..3 {
            guest.queue(KEYBOARD);
            assert!(guest.drain(KEYBOARD) && guest.drain(KEYBOARD));
        }
        let used: Vec<_> = guest.events(0).iter().map(|event| event.0).collect();
        let expected: Vec<_> = (0..6).map(|n| KEYBOARD.trb(n % transfers)).collect();
        assert_eq!(used, expected, "{ring:x?}");
    }

    // Reposted for the next pass, with the other cycle bit.
    let mut guest = Guest::configured(KEYBOARD, &[normal(0), normal(1)]);
    guest.queue(KEYBOARD);
    assert!(guest.drain(KEYBOARD) && guest.drain(KEYBOARD));
    guest.write_trbs(KEYBOARD.ring, &[normal(2), normal(3)]);
    guest.flip_cycle(KEYBOARD.trb(0));
    guest.flip_cycle(KEYBOARD.trb(1));
    guest.queue(KEYBOARD);
    assert!(guest.drain(KEYBOARD) && guest.drain(KEYBOARD));
    guest.assert_press(KEYBOARD, 2);
    guest.assert_release(KEYBOARD, 3);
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
