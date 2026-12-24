use super::*;
use std::sync::mpsc;

#[test]
fn linux_tap_retry_after_rearm() {
    use crate::live_input::LiveInputController;
    use crate::xhci_hid_input::test_support::*;
    use bridgevm_hvf::fwcfg::GuestMemoryMut;
    use bridgevm_hvf::platform_virt::FlatGuestRam;

    // Exercise the launcher's one-line tap without changing parallel tests' environment.
    if std::env::var_os("BVM_SINGLE_TAP_FIXTURE").is_none() {
        use std::io::Write;
        let path = std::env::temp_dir().join(format!("bv-tap-{}.ctl", std::process::id()));
        std::fs::File::create_new(&path).unwrap().write_all(b"KEY enter\n").unwrap();
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "probe_runtime::input_control_wake::followup_tests::linux_tap_retry_after_rearm"])
            .env("BVM_SINGLE_TAP_FIXTURE", "1")
            .env("BRIDGEVM_LINUX_KEYBOARD", "1")
            .env("BRIDGEVM_RESET_GENERATION", "0")
            .env("BRIDGEVM_INPUT_CONTROL", &path)
            .output().unwrap();
        std::fs::remove_file(path).unwrap();
        assert!(child.status.success() && String::from_utf8_lossy(&child.stdout).contains("1 passed"), "{child:?}");
        return;
    }
    let arm = |mem: &mut FlatGuestRam, trb, buf| {
        write_dci3_normal_trb(mem, trb, buf);
        assert!(mem.write_bytes(trb + 12, &0x425u32.to_le_bytes())); // Linux Normal, IOC, ISP, cycle
        assert!(mem.write_bytes(buf, &[0xaa; 8]));
    };
    for doorbell in [true, false] {
        let mut input = LiveInputController::from_env();
        let (mut platform, mut mem) = new_platform_and_ram();
        program_xhci_bar0(&mut platform, &mut mem);
        let event = configure_dci3_interrupt_in_over_bar0(&mut platform, &mut mem);
        platform.set_xhci_report_interval(Duration::from_millis(crate::XHCI_REPORT_INTERVAL_DEFAULT_MS));
        let mut retry = Retry::default();
        let start = Instant::now();
        input.tick(&mut platform, &mut mem, start, true);
        let stalled = input.followup(&platform);
        assert_eq!(stalled, Some((10, 0, 2))); // command consumed; both reports waiting
        assert_eq!(retry.next(stalled, start), Some(start + POLL_INTERVAL));
        let blocked = start + Duration::from_millis(110);
        input.tick(&mut platform, &mut mem, blocked, true);
        assert_eq!(input.followup(&platform), stalled);
        let press = retry.next(stalled, blocked).unwrap();
        assert_eq!(press - blocked, STALLED_RETRY);

        // Automation samples the backlog before the pre-run drain. One TD at a time.
        arm(&mut mem, DCI3_RING, DCI3_KEY_BUFFER);
        input.tick(&mut platform, &mut mem, press, true);
        let next = retry.next(input.followup(&platform), press).unwrap();
        platform.set_host_now(press);
        platform.drain_xhci_setup_input_reports(&mut mem);
        assert_eq!(read_bytes(&mem, DCI3_KEY_BUFFER, 8), [0, 0, 0x28, 0, 0, 0, 0, 0]);
        assert_eq!(platform.pending_keyboard_reports(), 1);
        assert_success_dci3_transfer_event_for_trb(&mem, EVENT_RING + event * TRB_SIZE, DCI3_RING);
        if doorbell {
            acknowledge_event_ring_dequeue(&mut platform, &mut mem, event + 1);
        }
        arm(&mut mem, DCI3_RING + TRB_SIZE, DCI3_RELEASE_BUFFER);
        if doorbell {
            ring_dci3_doorbell(&mut platform, &mut mem);
        }
        assert_eq!(next - press, POLL_INTERVAL, "press completed but retry stayed stalled");
        input.tick(&mut platform, &mut mem, next, true);
        assert_eq!(read_bytes(&mem, DCI3_RELEASE_BUFFER, 8), [0xaa; 8], "keep pacing");
        let release = retry.next(input.followup(&platform), next).unwrap();
        assert_eq!(release - next, POLL_INTERVAL);
        input.tick(&mut platform, &mut mem, release, true);
        assert_eq!(read_bytes(&mem, DCI3_RELEASE_BUFFER, 8), [0; 8]);
        assert_success_dci3_transfer_event_for_trb(
            &mem, EVENT_RING + (event + 1) * TRB_SIZE, DCI3_RING + TRB_SIZE,
        );
        assert_eq!(platform.xhci_setup_input_report_stats().queued_actions, 1);
        assert_eq!(input.followup(&platform), None);
    }
}

#[test]
fn a_blocked_endpoint_backs_off_until_progress_or_new_input() {
    let mut retry = Retry::default();
    let start = Instant::now();
    let mut delay = |ms, work| {
        let now = start + Duration::from_millis(ms);
        retry.next(work, now).map(|due| due - now)
    };
    let pending = Some((8, 1, 2));
    assert_eq!(delay(0, pending), Some(POLL_INTERVAL));
    assert_eq!(delay(32, pending), Some(POLL_INTERVAL));
    assert_eq!(delay(110, pending), Some(STALLED_RETRY));
    assert_eq!(delay(360, Some((8, 1, 1))), Some(POLL_INTERVAL));
    assert_eq!(delay(710, Some((16, 1, 1))), Some(POLL_INTERVAL));
    assert_eq!(delay(720, None), None);
    assert_eq!(delay(1200, Some((16, 1, 1))), Some(POLL_INTERVAL));
}

#[test]
fn the_earliest_deadline_stands_and_leaves_no_timer() {
    let timer = Arc::new(FollowupTimer::new().unwrap());
    let (wake, fired) = mpsc::channel();
    let waiting = Arc::clone(&timer);
    std::thread::spawn(move || loop {
        waiting.wait();
        if wake.send(Instant::now()).is_err() {
            return;
        }
    });
    // A boot key the guest never reads asks for the slow retry on every exit.
    let start = Instant::now();
    timer.wake_by(start + Duration::from_secs(60));
    std::thread::sleep(Duration::from_millis(5));
    let soon = Instant::now() + POLL_INTERVAL;
    timer.wake_by(soon);
    for later in 1..1_000 {
        timer.wake_by(soon + Duration::from_micros(later));
    }
    let woken = fired.recv_timeout(Duration::from_secs(5)).expect("a sooner deadline counts");
    assert!(woken >= soon);
    assert!(fired.recv_timeout(POLL_INTERVAL * 2).is_err(), "one wake covers them all");
    timer.wake_by(Instant::now());
    fired.recv_timeout(Duration::from_secs(5)).unwrap();
}

/// vCPU0 asleep in an idle Linux guest: only the follow-up timer makes it leave
/// hv_vcpu_run, and every report the guest gets costs it a few MMIO exits.
struct IdleGuest {
    wake: InputControlWake,
    exits: mpsc::Receiver<()>,
    input: crate::live_input::LiveInputController,
    platform: VirtPlatform,
    mem: bridgevm_hvf::platform_virt::FlatGuestRam,
    first_event: u64,
    tds: u64,
}

impl IdleGuest {
    fn new() -> Self {
        use crate::xhci_hid_input::test_support::*;
        let (exit, exits) = mpsc::channel();
        let mut wake = InputControlWake::new();
        wake.start_followups(move || {
            let _ = exit.send(());
        });
        let (mut platform, mut mem) = new_platform_and_ram();
        program_xhci_bar0(&mut platform, &mut mem);
        let first_event = configure_dci3_interrupt_in_over_bar0(&mut platform, &mut mem);
        platform.set_xhci_report_interval(Duration::from_millis(
            crate::XHCI_REPORT_INTERVAL_DEFAULT_MS,
        ));
        Self {
            wake,
            exits,
            input: crate::live_input::LiveInputController::from_env(),
            platform,
            mem,
            first_event,
            tds: 0,
        }
    }

    fn sent(&self) -> u64 {
        let stats = self.platform.xhci_setup_input_report_stats();
        stats.emitted_key_reports + stats.emitted_release_reports
    }

    fn drain(&mut self) {
        self.platform.set_host_now(Instant::now());
        self.platform.drain_xhci_setup_input_reports(&mut self.mem);
    }

    /// The automation pass and the pre-run drain after one vCPU0 exit.
    fn vcpu0_exit(&mut self, input_wake: bool) {
        self.input
            .tick(&mut self.platform, &mut self.mem, Instant::now(), input_wake);
        self.wake.schedule_followup(self.input.followup(&self.platform));
        self.drain();
    }

    /// The guest's driver handles the last report on some vCPU: it posts the
    /// next TD, rings and acknowledges the event.
    fn poll_keyboard(&mut self) {
        use crate::xhci_hid_input::test_support::*;
        write_dci3_normal_trb(&mut self.mem, DCI3_RING + TRB_SIZE * self.tds, DCI3_KEY_BUFFER);
        self.tds += 1;
        self.platform.set_host_now(Instant::now());
        ring_dci3_doorbell(&mut self.platform, &mut self.mem);
        self.drain();
        let event = (self.first_event + self.sent()) % 16;
        acknowledge_event_ring_dequeue(&mut self.platform, &mut self.mem, event);
        self.drain();
    }

    fn tap(&mut self) {
        self.platform
            .queue_xhci_setup_input_actions(&[bridgevm_hvf::xhci::SetupInputAction::Enter])
            .unwrap();
        self.vcpu0_exit(true);
    }

    /// Sleep in the guest for `time`, leaving it only for the timer.
    fn sleep(&mut self, time: Duration) {
        let end = Instant::now() + time;
        while let Some(left) = end.checked_duration_since(Instant::now()) {
            if self.exits.recv_timeout(left).is_ok() {
                let input_wake = self.wake.canceled(EXIT_CANCELED, &AtomicBool::new(false));
                self.vcpu0_exit(input_wake);
            }
        }
    }

    /// Sleep in the guest until the timer has brought out `reports` in all.
    fn sleep_until_sent(&mut self, reports: u64) {
        while self.sent() < reports {
            self.exits
                .recv_timeout(Duration::from_secs(2))
                .expect("no wake is left for a waiting key-up");
            let input_wake = self.wake.canceled(EXIT_CANCELED, &AtomicBool::new(false));
            self.vcpu0_exit(input_wake);
        }
    }

    /// Taps with `redraw` running in the guest after each key-down; the longest hold.
    fn longest_hold(&mut self, taps: u64, redraw: impl Fn(&mut Self, Instant)) -> Duration {
        self.poll_keyboard();
        let mut longest = Duration::ZERO;
        for tap in 0..taps {
            self.tap();
            let down = Instant::now();
            assert_eq!(self.sent(), tap * 2 + 1);
            self.poll_keyboard();
            self.vcpu0_exit(false);
            redraw(self, down);
            self.sleep_until_sent(tap * 2 + 2);
            longest = longest.max(down.elapsed());
            self.poll_keyboard();
            self.vcpu0_exit(false);
            self.sleep(POLL_INTERVAL * 3);
        }
        println!("longest hold {longest:?}");
        longest
    }
}

/// Above the 32 ms cadence for a loaded test host, well below key repeat.
const LONGEST_HOLD: Duration = Duration::from_millis(100);

#[test]
fn an_idle_guest_gets_every_key_up_on_time() {
    let hold = IdleGuest::new().longest_hold(30, |_, _| {});
    assert!(hold < LONGEST_HOLD, "{hold:?}");
}

#[test]
fn guest_exits_around_the_wake_do_not_lose_it() {
    // The app redraws one frame after the key, just when the timer is due.
    let hold = IdleGuest::new().longest_hold(30, |guest, down| {
        while down.elapsed() < POLL_INTERVAL + Duration::from_millis(2) {
            if down.elapsed() > POLL_INTERVAL - Duration::from_millis(2) {
                guest.vcpu0_exit(false);
            }
        }
    });
    assert!(hold < LONGEST_HOLD, "{hold:?}");
}

#[test]
fn a_key_down_sent_by_another_vcpu_after_a_stall_is_released_on_time() {
    let mut guest = IdleGuest::new();
    guest.tap();
    // Nothing reads the keyboard for a while, so the retries slow down.
    guest.sleep(Duration::from_millis(150));
    // A secondary vCPU's doorbell sends the key-down; vCPU0 stays asleep.
    guest.poll_keyboard();
    assert_eq!(guest.sent(), 1);
    let down = Instant::now();
    guest.poll_keyboard();
    guest.sleep_until_sent(2);
    let hold = down.elapsed();
    println!("hold after a stall {hold:?}");
    assert!(hold < LONGEST_HOLD, "{hold:?}");
}

#[test]
fn a_wake_consumed_elsewhere_leaves_the_next_one_working() {
    let (exit, exits) = mpsc::channel();
    let mut wake = InputControlWake::new();
    wake.start_followups(move || {
        let _ = exit.send(());
    });
    let woken = || exits.recv_timeout(Duration::from_secs(2)).is_ok();
    assert!(woken(), "a resumed VM can start with a key-up queued");
    // The watchdog stops that boot; the next one shares this timer.
    assert!(!wake.canceled(EXIT_CANCELED, &AtomicBool::new(true)));
    wake.schedule_followup(Some((0, 0, 2)));
    assert!(woken(), "after a watchdog stop");
    // An append was already flagged when the timer came due.
    assert!(wake.fired.load(Ordering::SeqCst));
    wake.schedule_followup(Some((0, 0, 1)));
    assert!(woken(), "with an earlier wake not yet consumed");
}
