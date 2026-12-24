//! Queued pointer reports on an idle guest: nothing but our own timer makes
//! vCPU0 leave hv_vcpu_run, and the guest reads its reports on another vCPU.

use super::followup_tests::{SimulatedWake, LATE};
use super::*;
use crate::probe_env::XHCI_POINTER_REPORT_INTERVAL as INTERVAL;
use crate::xhci_hid_input::test_support::*;
use bridgevm_hvf::platform_virt::FlatGuestRam;
use bridgevm_hvf::xhci::{PointerInputAction, PointerPosition};

const POINT: PointerPosition = PointerPosition::center();
const PRESS: PointerInputAction = PointerInputAction::Press {
    position: POINT,
    buttons: 1,
};
const RELEASE: PointerInputAction = PointerInputAction::Release(POINT);

struct IdleGuest {
    sim: SimulatedWake,
    platform: VirtPlatform,
    mem: FlatGuestRam,
    first_event: u64,
    reads: bool,
    /// When each report left.
    sent: Vec<Instant>,
    wakes: usize,
}

impl IdleGuest {
    fn new(reads: bool) -> Self {
        let (mut platform, mut mem) = new_platform_and_ram();
        program_xhci_bar0(&mut platform, &mut mem);
        let first_event = configure_dci3_and_dci5_interrupt_in_over_bar0(&mut platform, &mut mem);
        platform.set_xhci_pointer_report_interval(INTERVAL);
        let mut guest = Self {
            sim: SimulatedWake::new(),
            platform,
            mem,
            first_event,
            reads,
            sent: Vec::new(),
            wakes: 0,
        };
        guest.post_transfer();
        guest
    }

    fn post_transfer(&mut self) {
        if self.reads {
            let td = DCI5_RING + TRB_SIZE * self.sent.len() as u64;
            write_dci5_normal_trb(&mut self.mem, td, DCI5_POINTER_BUFFER);
        }
    }

    /// The guest handles a report that left: it posts the next transfer and
    /// acknowledges the event, which costs vCPU0 no exit.
    fn read_report(&mut self) {
        let sent = self
            .platform
            .xhci_pointer_input_report_stats()
            .emitted_reports() as usize;
        if sent == self.sent.len() {
            return;
        }
        assert_eq!(sent, self.sent.len() + 1, "one paced report at a time");
        self.sent.push(self.sim.now);
        self.post_transfer();
        self.platform.set_host_now(self.sim.now);
        let event = (self.first_event + sent as u64) % 16;
        acknowledge_event_ring_dequeue(&mut self.platform, &mut self.mem, event);
    }

    /// The end of the automation pass, then the drain before vCPU0 runs again.
    fn vcpu0_exit(&mut self) {
        let now = self.sim.now;
        self.sim
            .wake
            .schedule_pointer(&mut self.platform, &mut self.mem, now);
        self.read_report();
        self.platform.set_host_now(self.sim.now);
        self.platform.drain_xhci_pointer_input_reports(&mut self.mem);
        self.read_report();
    }

    fn queue(&mut self, actions: &[PointerInputAction]) {
        self.platform.set_host_now(self.sim.now);
        self.platform
            .queue_xhci_pointer_input_actions_with_mem(actions, &mut self.mem)
            .unwrap();
        self.read_report();
        self.vcpu0_exit();
    }

    /// Sleep in the guest for `time`, leaving it only for the timer.
    fn sleep(&mut self, time: Duration) {
        let end = self.sim.now + time;
        while self.sim.sleep(Some(end)) {
            self.wakes += 1;
            self.vcpu0_exit();
        }
    }

    fn sleep_until_sent(&mut self, reports: usize) {
        while self.sent.len() < reports {
            self.sim.sleep(None);
            self.wakes += 1;
            self.vcpu0_exit();
        }
    }
}

/// Every report leaves with the wake asked for at its deadline, and the guest
/// is left alone after the last one.
fn send_on_time(actions: &[PointerInputAction], reports: usize) {
    let mut guest = IdleGuest::new(true);
    guest.queue(actions);
    guest.sleep_until_sent(reports);
    for pair in guest.sent.windows(2) {
        assert_eq!(pair[1] - pair[0], INTERVAL + LATE);
    }
    guest.sleep(Duration::from_secs(1));
    assert_eq!(guest.wakes, reports - 1, "one wake for each later report");
    assert_eq!(guest.sim.due(), None, "an idle guest is left alone");
}

#[test]
fn a_click_is_released_on_time() {
    send_on_time(&[PointerInputAction::Click(POINT)], 2);
}

#[test]
fn a_double_click_keeps_its_rhythm() {
    let mut actions = [PRESS; 16];
    actions[5..10].fill(RELEASE);
    actions[15] = RELEASE;
    send_on_time(&actions, 16);
}

#[test]
fn a_long_sequence_keeps_its_rhythm() {
    send_on_time(&[PointerInputAction::Click(POINT); 16], 32);
}

#[test]
fn an_unread_pointer_endpoint_is_retried_slowly() {
    let mut guest = IdleGuest::new(false);
    guest.queue(&[PointerInputAction::Click(POINT)]);
    guest.sleep(Duration::from_millis(200));
    let settling = guest.wakes;
    assert!(settling <= 28, "{settling} wakes");
    guest.sleep(Duration::from_millis(640));
    let retries = guest.wakes - settling;
    assert!((9..=10).contains(&retries), "{retries} wakes");
    // The guest starts reading, and nothing else wakes vCPU0.
    guest.reads = true;
    guest.post_transfer();
    guest.sleep(STALLED_RETRY + INTERVAL * 2);
    assert_eq!(guest.sent.len(), 2);
}

#[test]
fn a_mouse_move_stream_adds_at_most_one_wake_per_move() {
    let mut guest = IdleGuest::new(true);
    for sent in 1..=60 {
        guest.queue(&[PointerInputAction::Move(POINT)]);
        guest.sleep(Duration::from_millis(8));
        guest.sleep_until_sent(sent);
    }
    assert_eq!(guest.wakes, 0, "each move leaves with the command that brings it");
    // Twice as fast as the pacing: every other move waits for its deadline.
    let mut guest = IdleGuest::new(true);
    for _ in 0..30 {
        guest.queue(&[PointerInputAction::Move(POINT)]);
        guest.sleep(Duration::from_millis(2));
        guest.queue(&[PointerInputAction::Move(POINT)]);
        guest.sleep(INTERVAL * 2);
    }
    assert_eq!((guest.sent.len(), guest.wakes), (60, 30));
}
