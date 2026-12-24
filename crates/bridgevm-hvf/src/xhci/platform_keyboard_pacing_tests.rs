//! Host-time pacing of DCI3 reports against guests that ring after each one.

use super::platform_setup_input_support::*;
use super::platform_test_support::*;
use crate::fwcfg::GuestMemoryMut;
use crate::platform_virt::{FlatGuestRam, VirtPlatform};
use crate::xhci::SetupInputAction;
use std::time::{Duration, Instant};

const INTERVAL: Duration = Duration::from_millis(30);
const EVENT_RING_TRBS: u64 = 16;
/// Linux's interrupt-IN TD: Normal, IOC, ISP, cycle.
const LINUX_NORMAL: u32 = 0x425;

/// A guest driver that, like Linux, handles every completion by reading the
/// report, posting the next TD, ringing DCI3 and acknowledging the event.
struct Guest {
    platform: VirtPlatform,
    mem: FlatGuestRam,
    base: Instant,
    now: Duration,
    next_event: u64,
    next_td: u64,
    rings_again: bool,
    seen: Vec<(Duration, [u8; 8])>,
}

impl Guest {
    fn new(interval: Duration, tds: u64, rings_again: bool) -> Self {
        let (mut platform, mut mem) = new_platform_and_ram();
        program_xhci_bar0(&mut platform, &mut mem);
        configure_dci3_interrupt_in_over_bar0(&mut platform, &mut mem);
        platform.set_xhci_report_interval(interval);
        let mut guest = Self {
            platform,
            mem,
            base: Instant::now(),
            now: Duration::ZERO,
            next_event: 1, // the Configure Endpoint completion was event 0
            next_td: 0,
            rings_again,
            seen: Vec::new(),
        };
        for _ in 0..tds {
            guest.post_td();
        }
        guest.ring();
        guest
    }

    fn post_td(&mut self) {
        let trb = DCI3_RING + TRB_SIZE * self.next_td;
        write_dci3_normal_trb(&mut self.mem, trb, DCI3_KEY_BUFFER);
        assert!(self.mem.write_bytes(trb + 12, &LINUX_NORMAL.to_le_bytes()));
        self.next_td += 1;
    }

    /// The probe's drain, which runs before every guest entry and after every MMIO.
    fn drain(&mut self) {
        self.platform.set_host_now(self.base + self.now);
        self.platform.drain_xhci_setup_input_reports(&mut self.mem);
    }

    fn write(&mut self, write: BarWrite) {
        self.platform.set_host_now(self.base + self.now);
        write_xhci_bar0(&mut self.platform, &mut self.mem, write);
        self.drain();
    }

    fn ring(&mut self) {
        self.write(BarWrite {
            offset: 0x2004,
            size: 4,
            value: u64::from(DCI3),
        });
    }

    fn handle_events(&mut self) {
        loop {
            let event = EVENT_RING + TRB_SIZE * (self.next_event % EVENT_RING_TRBS);
            let cycle = u32::from(self.next_event / EVENT_RING_TRBS % 2 == 0);
            if read_u32(&self.mem, event + 12) & 1 != cycle {
                return;
            }
            let report = read_bytes(&self.mem, DCI3_KEY_BUFFER, 8);
            self.seen.push((self.now, report.try_into().unwrap()));
            self.next_event += 1;
            if self.rings_again {
                self.post_td();
                self.ring();
            }
            self.write(BarWrite {
                offset: 0x1038,
                size: 8,
                value: (EVENT_RING + TRB_SIZE * (self.next_event % EVENT_RING_TRBS)) | 8,
            });
        }
    }

    fn run_until(&mut self, end: Duration) {
        while self.now < end {
            self.drain();
            self.handle_events();
            self.now += Duration::from_millis(1);
        }
    }

    fn queue(&mut self, actions: &[SetupInputAction]) {
        self.platform.set_host_now(self.base + self.now);
        self.platform
            .queue_xhci_setup_input_actions_with_mem(actions, &mut self.mem)
            .unwrap();
    }
}

fn characters() -> Vec<SetupInputAction> {
    (0..32)
        .map(|index| SetupInputAction::Key {
            name: "character",
            modifier: index % 2 * 2,
            usage: 4 + index,
        })
        .collect()
}

fn key(action: SetupInputAction) -> [u8; 8] {
    let SetupInputAction::Key {
        modifier, usage, ..
    } = action
    else {
        panic!("{action:?} is not a character");
    };
    [modifier, 0, usage, 0, 0, 0, 0, 0]
}

fn assert_paced(guest: &Guest, actions: &[SetupInputAction]) {
    let expected: Vec<_> = actions
        .iter()
        .flat_map(|action| [key(*action), [0; 8]])
        .collect();
    let reports: Vec<_> = guest.seen.iter().map(|(_, report)| *report).collect();
    assert_eq!(reports, expected, "each report once and in order");
    let gaps: Vec<_> = guest.seen.windows(2).map(|w| w[1].0 - w[0].0).collect();
    let shortest = gaps.iter().min().unwrap();
    assert!(*shortest >= INTERVAL, "shortest gap {shortest:?}: {gaps:?}");
    assert_eq!(guest.platform.pending_keyboard_reports(), 0);
}

#[test]
fn a_guest_that_rings_after_every_report_gets_text_at_the_report_interval() {
    let mut guest = Guest::new(INTERVAL, 1, true);
    let text = characters();
    guest.queue(&text);
    guest.run_until(INTERVAL * 65);
    assert_paced(&guest, &text);
}

#[test]
fn a_guest_that_rings_once_gets_the_same_pacing() {
    let text = characters();
    let mut guest = Guest::new(INTERVAL, 64, false);
    guest.queue(&text);
    guest.run_until(INTERVAL * 65);
    assert_paced(&guest, &text);
}

#[test]
fn a_zero_interval_still_delivers_on_every_doorbell() {
    let mut guest = Guest::new(Duration::ZERO, 1, true);
    guest.queue(&characters());
    guest.handle_events();
    assert_eq!(guest.seen.len(), 64);
    assert_eq!(guest.now, Duration::ZERO);
}

/// Stop Endpoint names the TD a held report was waiting on, and the restarted
/// endpoint delivers the release once it is due.
#[test]
fn a_stopped_endpoint_keeps_the_held_release() {
    let mut guest = Guest::new(INTERVAL, 1, true);
    guest.queue(&[SetupInputAction::Enter]);
    guest.handle_events();
    assert_eq!(guest.seen.len(), 1);

    let stop = COMMAND_RING + TRB_SIZE;
    assert!(guest
        .mem
        .write_bytes(stop + 12, &command_control(15, 1).to_le_bytes()));
    assert!(guest.mem.write_bytes(stop + 14, &[DCI3 as u8]));
    guest.write(BarWrite {
        offset: 0x2000,
        size: 4,
        value: 0,
    });
    let stopped = EVENT_RING + TRB_SIZE * guest.next_event;
    assert_eq!(read_u64(&guest.mem, stopped), DCI3_RING + TRB_SIZE);
    assert_eq!(read_u32(&guest.mem, stopped + 8) >> 24, 26);
    guest.next_event += 2; // the Stopped transfer event and the command's completion

    guest.now = INTERVAL;
    guest.drain();
    assert_eq!(guest.platform.pending_keyboard_reports(), 1);
    guest.ring();
    guest.handle_events();
    assert_eq!(guest.seen.last(), Some(&(INTERVAL, [0; 8])));
}

/// Windows reposts at the ring base. Only the doorbell may rewind DCI3 there
/// after a single TD, so a held doorbell must still move the dequeue pointer.
#[test]
fn a_held_doorbell_still_rewinds_a_reposted_ring() {
    let (mut platform, mut mem) = new_platform_and_ram();
    program_xhci_bar0(&mut platform, &mut mem);
    configure_dci3_interrupt_in_over_bar0(&mut platform, &mut mem);
    platform.set_xhci_report_interval(INTERVAL);
    let base = Instant::now();
    platform.set_host_now(base);
    write_dci3_normal_trb(&mut mem, DCI3_RING, DCI3_KEY_BUFFER);
    platform
        .queue_xhci_setup_input_actions_with_mem(&[SetupInputAction::Enter], &mut mem)
        .unwrap();
    assert_eq!(platform.pending_keyboard_reports(), 1);

    write_dci3_normal_trb(&mut mem, DCI3_RING, DCI3_RELEASE_BUFFER);
    assert!(mem.write_bytes(DCI3_RELEASE_BUFFER, &[0xaa; 8]));
    ring_dci3_doorbell(&mut platform, &mut mem);
    assert_eq!(read_bytes(&mem, DCI3_RELEASE_BUFFER, 8), [0xaa; 8]);
    platform.set_host_now(base + INTERVAL);
    assert!(platform.drain_xhci_setup_input_reports(&mut mem));
    assert_eq!(read_bytes(&mem, DCI3_RELEASE_BUFFER, 8), [0; 8]);
}
