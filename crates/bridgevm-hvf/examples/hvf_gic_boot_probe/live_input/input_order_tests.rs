//! Keyboard and pointer reports leave in control-file order although each
//! endpoint has its own queue and pacing.

use super::*;
use crate::probe_env::{
    XHCI_POINTER_REPORT_INTERVAL, XHCI_REPORT_INTERVAL_DEFAULT_MS, XHCI_TEXT_REPORT_INTERVAL,
};
use crate::xhci_hid_input::test_support::{
    acknowledge_event_ring_dequeue, configure_dci3_and_dci5_interrupt_in_over_bar0,
    new_platform_and_ram, program_xhci_bar0, read_bytes, write_dci3_normal_trb,
    write_dci5_normal_trb, write_xhci_bar0, DCI3_KEY_BUFFER, DCI3_RING, DCI5_POINTER_BUFFER, DCI5_RING, TRB_SIZE,
};
use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::platform_virt::{FlatGuestRam, MmioOp, VirtPlatform};

#[derive(Debug, Clone, Copy, PartialEq)]
enum Seen {
    /// Modifier and first key.
    Key(u8, u8),
    /// Buttons.
    Pointer(u8),
}
use Seen::{Key, Pointer};

/// A desktop whose guest reads one report at a time from each endpoint it polls.
struct Desktop {
    input: LiveInputController,
    platform: VirtPlatform,
    mem: FlatGuestRam,
    first_event: u64,
    start: Instant,
    now: Duration,
    polls: [bool; 2],
    sent: [u64; 2],
    seen: Vec<(Duration, Seen)>,
}

impl Desktop {
    fn new(polls_keyboard: bool, polls_pointer: bool) -> Self {
        let (mut platform, mut mem) = new_platform_and_ram();
        program_xhci_bar0(&mut platform, &mut mem);
        let first_event = configure_dci3_and_dci5_interrupt_in_over_bar0(&mut platform, &mut mem);
        platform.set_xhci_report_interval(Duration::from_millis(XHCI_REPORT_INTERVAL_DEFAULT_MS));
        platform.set_xhci_text_report_interval(XHCI_TEXT_REPORT_INTERVAL);
        platform.set_xhci_pointer_report_interval(XHCI_POINTER_REPORT_INTERVAL);
        let mut desktop = Self {
            input: LiveInputController::without_file(),
            platform,
            mem,
            first_event,
            start: Instant::now(),
            now: Duration::ZERO,
            polls: [polls_keyboard, polls_pointer],
            sent: [0; 2],
            seen: Vec::new(),
        };
        desktop.post(0);
        desktop.post(1);
        desktop
    }

    fn post(&mut self, endpoint: usize) {
        let td = TRB_SIZE * self.sent[endpoint];
        match endpoint {
            _ if !self.polls[endpoint] => {}
            0 => write_dci3_normal_trb(&mut self.mem, DCI3_RING + td, DCI3_KEY_BUFFER),
            _ => write_dci5_normal_trb(&mut self.mem, DCI5_RING + td, DCI5_POINTER_BUFFER),
        }
    }

    fn read_reports(&mut self) {
        let keys = self.platform.xhci_setup_input_report_stats();
        let pointer = self.platform.xhci_pointer_input_report_stats();
        let emitted = [
            keys.emitted_key_reports + keys.emitted_release_reports,
            pointer.emitted_move_reports
                + pointer.emitted_button_reports
                + pointer.emitted_release_reports
                + pointer.emitted_wheel_reports,
        ];
        for endpoint in 0..2 {
            if emitted[endpoint] == self.sent[endpoint] {
                continue;
            }
            self.sent[endpoint] += 1;
            assert_eq!(emitted[endpoint], self.sent[endpoint], "one at a time");
            let seen = if endpoint == 0 {
                let report = read_bytes(&self.mem, DCI3_KEY_BUFFER, 8);
                Key(report[0], report[2])
            } else {
                Pointer(read_bytes(&self.mem, DCI5_POINTER_BUFFER, 6)[0])
            };
            self.seen.push((self.now, seen));
            let event = (self.first_event + self.sent[0] + self.sent[1]) % 16;
            acknowledge_event_ring_dequeue(&mut self.platform, &mut self.mem, event);
            self.post(endpoint);
        }
    }

    /// Queue `lines`, then tick every 16 ms and drain every millisecond.
    fn run(&mut self, lines: &[&str], time: Duration) {
        for line in lines {
            self.input.push_line(line);
        }
        let end = self.now + time;
        while self.now < end {
            let now = self.start + self.now;
            self.platform.set_host_now(now);
            if self.now.as_millis() % POLL_INTERVAL.as_millis() == 0 {
                self.input.apply_pending(&mut self.platform, &mut self.mem, now);
                self.read_reports();
            }
            self.platform.drain_xhci_setup_input_reports(&mut self.mem);
            self.platform.drain_xhci_pointer_input_reports(&mut self.mem);
            self.read_reports();
            self.now += Duration::from_millis(1);
        }
    }

    fn order(&self) -> Vec<Seen> {
        self.seen.iter().map(|(_, seen)| *seen).collect()
    }
}

const SECOND: Duration = Duration::from_secs(1);
const LETTER: Seen = Key(0, 0x04);
const KEYS_UP: Seen = Key(0, 0);
const TEXT: &str = "KEY text-hex:6161616161616161616161616161616161616161"; // 20 times "a"

#[test]
fn a_click_waits_for_the_whole_text_before_it() {
    let mut desktop = Desktop::new(true, true);
    // The text takes far longer than an unread endpoint is given.
    desktop.run(&[TEXT, "POINTER click:1x2"], SECOND * 2);
    let mut expected = [LETTER, KEYS_UP].repeat(20);
    expected.extend([Pointer(1), Pointer(0)]);
    assert_eq!(desktop.order(), expected);
}

#[test]
fn text_goes_faster_than_the_keys_beside_it_and_the_click_still_comes_last() {
    let mut desktop = Desktop::new(true, true);
    // The Linux viewer sends one line per character.
    let lines = [
        "KEY text-hex:6161",
        "KEY text-hex:41",
        "KEY enter",
        "KEY down:shift",
        "KEY text-hex:61",
        "KEY up:shift",
        "POINTER click:1x2",
    ];
    desktop.run(&lines, SECOND);
    let (enter, shift) = (Key(0, 0x28), Key(2, 0));
    let upper = Key(2, 0x04);
    let expected = [
        LETTER, KEYS_UP, LETTER, KEYS_UP, upper, KEYS_UP, // text
        enter, KEYS_UP, shift, upper, shift, KEYS_UP, // the held Shift is in the text's reports
        Pointer(1), Pointer(0),
    ];
    assert_eq!(desktop.order(), expected);
    let gaps: Vec<_> = desktop.seen.windows(2).map(|pair| pair[1].0 - pair[0].0).collect();
    let key = Duration::from_millis(XHCI_REPORT_INTERVAL_DEFAULT_MS);
    for (index, gap) in gaps[..11].iter().enumerate() {
        let between_text = index < 5 || index == 9;
        let least = if between_text { XHCI_TEXT_REPORT_INTERVAL } else { key };
        assert!(*gap >= least, "{index}: {gaps:?}");
        assert!(!between_text || *gap < key, "{index}: {gaps:?}");
    }
}

#[test]
fn a_modifier_surrounds_the_press_it_was_held_for() {
    let mut desktop = Desktop::new(true, true);
    let lines = [
        "KEY text-hex:61",
        "KEY down:shift",
        "POINTER press:1x2",
        "POINTER release:1x2",
        "KEY up:shift",
        "KEY enter",
        "POINTER scroll:1@1x2",
    ];
    desktop.run(&lines, SECOND);
    let expected = [
        LETTER,
        KEYS_UP,
        Key(2, 0),
        Pointer(1),
        Pointer(0),
        KEYS_UP,
        Key(0, 0x28),
        KEYS_UP,
        Pointer(0),
    ];
    assert_eq!(desktop.order(), expected);
}

#[test]
fn a_key_waits_for_the_gesture_before_it() {
    let mut desktop = Desktop::new(true, true);
    let drag = "POINTER press:1x2,move:3x4,move:5x6,move:7x8,move:9x9,release:9x9";
    desktop.run(&[drag, "KEY text-hex:61"], SECOND);
    let mut expected = vec![Pointer(1); 5];
    expected.extend([Pointer(0), LETTER, KEYS_UP]);
    assert_eq!(desktop.order(), expected);
}

/// Windows under load can take seconds to come back for its next key report.
#[test]
fn a_click_waits_for_text_a_slow_guest_is_still_reading() {
    let mut desktop = Desktop::new(true, true);
    desktop.run(&["KEY text-hex:6161", "POINTER click:1x2"], POLL_INTERVAL / 2);
    assert_eq!(desktop.order(), [LETTER]);
    // The transfer posted after that report is taken back: the guest is busy.
    let next = DCI3_RING + TRB_SIZE * desktop.sent[0];
    assert!(desktop.mem.write_bytes(next, &[0; TRB_SIZE as usize]));
    desktop.run(&[], SECOND * 3);
    assert_eq!(desktop.order(), [LETTER], "no click before the rest of the text");
    desktop.post(0);
    desktop.run(&[], SECOND);
    assert_eq!(desktop.order(), [LETTER, KEYS_UP, LETTER, KEYS_UP, Pointer(1), Pointer(0)]);

    // One that never comes back holds the click only for so long.
    desktop.run(&["KEY text-hex:61"], POLL_INTERVAL);
    desktop.polls[0] = false;
    let next = DCI3_RING + TRB_SIZE * desktop.sent[0];
    assert!(desktop.mem.write_bytes(next, &[0; TRB_SIZE as usize]));
    desktop.run(&["POINTER click:1x2"], SECOND * 6);
    assert_eq!(desktop.order()[6..], [LETTER, Pointer(1), Pointer(0)]);
}

#[test]
fn a_plain_move_does_not_wait_for_text() {
    let mut desktop = Desktop::new(true, true);
    desktop.run(&[TEXT, "POINTER move:1x2"], POLL_INTERVAL * 3);
    assert!(desktop.order().contains(&Pointer(0)), "right behind the text");

    let mut desktop = Desktop::new(true, true);
    let lines = [TEXT, "KEY text-hex:61", "POINTER move:1x2", "POINTER click:1x2"];
    desktop.run(&lines, SECOND * 2);
    let moved = desktop.seen.iter().find(|(_, seen)| *seen == Pointer(0));
    let moved = moved.expect("the move was sent").0;
    assert!(moved < Duration::from_millis(50), "{moved:?}");
    // The click still comes last, and nothing passes it.
    assert_eq!(desktop.order()[43..], [Pointer(1), Pointer(0)]);

    let mut desktop = Desktop::new(true, true);
    let drag = [TEXT, "KEY text-hex:61", "POINTER press:1x2", "POINTER move:3x4", "POINTER release:3x4"];
    desktop.run(&drag, SECOND * 2);
    assert_eq!(desktop.order()[42..], [Pointer(1), Pointer(1), Pointer(0)]);
}

#[test]
fn an_endpoint_the_guest_does_not_read_holds_the_other_only_briefly() {
    // Firmware without a keyboard driver, then the same without a pointer one.
    let limit = Duration::from_millis(600);
    let mut desktop = Desktop::new(false, true);
    desktop.run(&["KEY text-hex:61", "POINTER click:1x2"], limit);
    assert_eq!(desktop.order(), [Pointer(1), Pointer(0)]);
    desktop.run(&["POINTER click:1x2"], POLL_INTERVAL * 3);
    assert_eq!(desktop.seen.len(), 4, "the next click does not wait again");

    let mut desktop = Desktop::new(true, false);
    desktop.run(&["POINTER move:1x2", "KEY text-hex:61"], limit);
    assert_eq!(desktop.order(), [LETTER, KEYS_UP]);
    desktop.run(&["KEY text-hex:61"], POLL_INTERVAL * 4);
    assert_eq!(desktop.seen.len(), 4, "the next key does not wait again");
}

#[test]
fn a_resize_or_the_power_button_does_not_wait_for_reports() {
    let mut desktop = Desktop::new(true, true);
    desktop.run(&[TEXT], POLL_INTERVAL);
    desktop.run(&["RESIZE2 800x600", "POWERBUTTON"], POLL_INTERVAL * 2);
    assert!(desktop.input.pending.is_empty());
    assert!(desktop.platform.pending_keyboard_reports() > 30);
}

#[test]
fn a_key_waits_for_a_gesture_longer_than_the_unread_limit() {
    let mut desktop = Desktop::new(true, true);
    // 24 reports, 30 ms apart: each one shows that the guest is reading.
    desktop
        .platform
        .set_xhci_pointer_report_interval(Duration::from_millis(30));
    let clicks = format!("POINTER {}", ["click:1x2"; 12].join(","));
    desktop.run(&[&clicks, "KEY enter"], SECOND * 2);
    let mut expected = [Pointer(1), Pointer(0)].repeat(12);
    expected.extend([Key(0, 0x28), KEYS_UP]);
    assert_eq!(desktop.order(), expected);
}

#[test]
fn a_second_command_for_an_unread_endpoint_does_not_block_the_other() {
    let limit = Duration::from_millis(600);
    let mut desktop = Desktop::new(false, true);
    let keys = ["KEY text-hex:61", "KEY text-hex:62"];
    let lines = [keys[0], keys[1], "POINTER press:1x2", "POINTER release:1x2"];
    desktop.run(&lines, limit);
    assert_eq!(desktop.order(), [Pointer(1), Pointer(0)]);
    // The keys are kept, in order, for a guest that starts reading later.
    desktop.polls[0] = true;
    desktop.post(0);
    desktop.run(&[], SECOND);
    let typed = [LETTER, KEYS_UP, Key(0, 0x05), KEYS_UP];
    assert_eq!(desktop.order()[2..], typed);

    let mut desktop = Desktop::new(true, false);
    let lines = ["POINTER click:1x2", "POINTER click:3x4", keys[0], keys[1]];
    desktop.run(&lines, limit + Duration::from_millis(200));
    assert_eq!(desktop.order(), typed);
}

#[test]
fn a_resize_does_not_wait_for_keys_but_keeps_its_place_among_clicks() {
    let resizes = |input: &LiveInputController| {
        let resize = |command: &&LiveInputCommand| matches!(command, LiveInputCommand::ResizeSecond(..));
        input.pending.iter().filter(resize).count()
    };
    let keys = ["KEY text-hex:61", "KEY text-hex:62"];
    // An unread keyboard: the resize goes at once, then the click it was sent before.
    let mut desktop = Desktop::new(false, true);
    let lines = [keys[0], keys[1], "RESIZE2 800x600", "POINTER click:1x2"];
    desktop.run(&lines, POLL_INTERVAL);
    assert_eq!((resizes(&desktop.input), desktop.order()), (0, vec![]));
    desktop.run(&[], SECOND);
    assert_eq!(desktop.order(), [Pointer(1), Pointer(0)]);

    // A click before it was aimed at the old size, so it still goes first.
    let mut desktop = Desktop::new(true, true);
    let lines = [TEXT, "POINTER click:1x2", "RESIZE2 800x600"];
    desktop.run(&lines, SECOND / 2);
    assert_eq!(resizes(&desktop.input), 1);
    desktop.run(&[], SECOND);
    assert_eq!(resizes(&desktop.input), 0);
    assert_eq!(desktop.order()[40..], [Pointer(1), Pointer(0)]);

    // Unless the guest reads nothing.
    let mut desktop = Desktop::new(false, false);
    desktop.run(&lines, SECOND);
    assert_eq!(resizes(&desktop.input), 0);
}

#[test]
fn a_paused_guest_is_not_one_that_stopped_reading() {
    const CHILD: &str = "BVM_PAUSED_ORDER_FIXTURE";
    // The pause clock is shared by the whole process.
    if std::env::var_os(CHILD).is_none() {
        let test = "live_input::input_order_tests::a_paused_guest_is_not_one_that_stopped_reading";
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", test])
            .env(CHILD, "1")
            .output()
            .unwrap();
        let passed = String::from_utf8_lossy(&child.stdout).contains("1 passed");
        assert!(child.status.success() && passed, "{child:?}");
        return;
    }
    // Paused first, so a stalled test host cannot use up the limit.
    bridgevm_hvf::vm_clock::pause();
    let mut desktop = Desktop::new(false, true);
    desktop.run(&["KEY text-hex:61", "POINTER click:1x2"], POLL_INTERVAL);
    desktop.now += POLL_INTERVAL * 1000;
    desktop.run(&[], POLL_INTERVAL);
    assert_eq!(desktop.order(), [], "no guest time passed");
    // The same 16 seconds of running guest are over the limit.
    bridgevm_hvf::vm_clock::resume();
    desktop.run(&[], POLL_INTERVAL);
    assert_eq!(desktop.order(), [Pointer(1), Pointer(0)]);
}

/// How long SUSPEND waits after `lines`, and what the guest has read by then.
fn suspend_after(desktop: &mut Desktop, lines: &[&str]) -> Duration {
    let start = desktop.now;
    desktop.run(lines, Duration::ZERO);
    desktop.run(&["SUSPEND"], Duration::ZERO);
    while !desktop.input.take_host_suspend(false) {
        desktop.run(&[], POLL_INTERVAL);
        assert!(desktop.now - start < SECOND * 20, "the VM is never saved");
    }
    desktop.now - start
}

#[test]
fn a_suspend_waits_for_the_input_before_it_while_the_guest_reads() {
    let mut desktop = Desktop::new(true, true);
    suspend_after(&mut desktop, &[TEXT, "KEY enter", "POINTER click:1x2"]);
    let mut expected = [LETTER, KEYS_UP].repeat(20);
    expected.extend([Key(0, 0x28), KEYS_UP, Pointer(1), Pointer(0)]);
    assert_eq!(desktop.order(), expected);

    // Nothing to wait for, or a guest that reads nothing.
    assert!(suspend_after(&mut desktop, &[]) <= POLL_INTERVAL);
    let mut unread = Desktop::new(false, false);
    assert!(suspend_after(&mut unread, &[TEXT, "KEY enter"]) < SECOND);

    // A paused guest reads nothing until it is resumed.
    let mut paused = Desktop::new(true, true);
    paused.run(&[TEXT, "SUSPEND"], Duration::ZERO);
    assert!(paused.input.take_host_suspend(true));
}

#[test]
fn a_suspend_does_not_wait_for_input_without_a_usb_controller() {
    use bridgevm_hvf::platform_virt::{VirtPlatformConfig, VirtPlatformDeviceConfig};
    let mut desktop = Desktop::new(true, true);
    desktop.platform = VirtPlatform::new_with_config(VirtPlatformConfig {
        fdt: Default::default(),
        devices: VirtPlatformDeviceConfig {
            xhci_present: false,
            ..Default::default()
        },
    });
    desktop.sent = [0; 2];
    assert!(suspend_after(&mut desktop, &["KEY enter"]) <= POLL_INTERVAL);
}

/// xhci_suspend is what Linux does last with USB before it sleeps, xhci_resume the first when it wakes.
#[test]
fn a_key_or_click_wakes_a_sleeping_linux_and_is_not_typed_later() {
    const USBCMD: u64 = 0x40;
    const SAVE_STATE: u64 = 1 << 8;
    let (mut platform, mut mem) = new_platform_and_ram();
    platform.add_wake_button(1, false);
    program_xhci_bar0(&mut platform, &mut mem);
    // The driver armed the pin.
    let unmask = MmioOp::Write { size: 1, value: 1 };
    platform.on_mmio(bridgevm_hvf::machine::GPIO.base + 0x410, unmask, &mut mem);
    let mut input = LiveInputController::without_file();
    let start = Instant::now();
    let mut tick = |platform: &mut VirtPlatform, mem: &mut FlatGuestRam, seconds, lines: &[&str]| {
        lines.iter().for_each(|line| input.push_line(line));
        input.apply_pending(platform, mem, start + Duration::from_secs(seconds));
        (platform.take_pending_spi_levels(), input.pending.len())
    };

    write_xhci_bar0(&mut platform, &mut mem, USBCMD, 4, SAVE_STATE);
    assert!(platform.guest_asleep());
    // The end of the key press that sent it to sleep, and a passing mouse, leave it asleep.
    let passing = ["KEY up:enter", "POINTER move:1x1", "POINTER release:1x1"];
    assert_eq!(tick(&mut platform, &mut mem, 0, &passing), (vec![], 0));
    let typed = ["KEY space", "KEY text:secret", "POINTER click:1x1"];
    assert_eq!(tick(&mut platform, &mut mem, 0, &typed), (vec![(39, true)], 0));
    assert_eq!(platform.pending_keyboard_reports(), 0);

    // Awake: input is input again.
    write_xhci_bar0(&mut platform, &mut mem, USBCMD, 4, 1);
    assert!(!platform.guest_asleep());
    assert_eq!(tick(&mut platform, &mut mem, 1, &["KEY enter"]).0, []);
    assert_ne!(platform.pending_keyboard_reports(), 0);

    // Shut Down while it sleeps: it wakes, and the power button follows once it is up.
    let acknowledge = MmioOp::Write { size: 1, value: 1 };
    platform.on_mmio(bridgevm_hvf::machine::GPIO.base + 0x41c, acknowledge, &mut mem);
    platform.take_pending_spi_levels();
    write_xhci_bar0(&mut platform, &mut mem, USBCMD, 4, SAVE_STATE);
    let shut_down = ["POWERBUTTON"];
    assert_eq!(tick(&mut platform, &mut mem, 2, &shut_down).0, [(39, true)]);
    write_xhci_bar0(&mut platform, &mut mem, USBCMD, 4, 1);
    assert_eq!(tick(&mut platform, &mut mem, 3, &[]).0, []);
    assert_eq!(tick(&mut platform, &mut mem, 7, &[]).0, [(41, true)]);
}
