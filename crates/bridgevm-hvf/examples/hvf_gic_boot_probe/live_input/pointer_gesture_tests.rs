//! One control line is a whole double-click or drag, spaced for libinput, and always ends released.

use super::host_prepare_tests::InputFile;
use super::*;
use crate::probe_env::XHCI_POINTER_REPORT_INTERVAL;
use crate::xhci_hid_input::test_support::{
    acknowledge_event_ring_dequeue, configure_dci3_and_dci5_interrupt_in_over_bar0,
    new_platform_and_ram, program_xhci_bar0, read_bytes, reset_xhci_host_controller_over_bar0,
    write_dci5_normal_trb, DCI5_RING, TRB_SIZE,
};
use crate::xhci_hid_input::{parse_pointer_input_actions, XhciPointerInputTrigger};

const FLAG: &str = "BRIDGEVM_LINUX_KEYBOARD";
const BUFFER: u64 = bridgevm_hvf::machine::RAM_BASE + 0xa000;
/// libinput holds back or drops a button change this soon after the previous one (evdev-debounce.c).
const DEBOUNCE: Duration = Duration::from_millis(25);

/// Run `test` in a child in Linux mode; parallel tests share this process's environment.
fn in_linux_mode(test: &str) -> bool {
    if crate::env_flag(FLAG) {
        return true;
    }
    let child = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            &format!("live_input::pointer_gesture_tests::{test}"),
        ])
        .env(FLAG, "1")
        .output()
        .unwrap();
    assert!(
        child.status.success() && String::from_utf8_lossy(&child.stdout).contains("1 passed"),
        "{child:?}"
    );
    false
}

/// The reports a guest that always has a transfer waiting reads, at the live pacing.
/// `reset_after` resets the controller once that many reports are out.
fn deliver(line: &str, reset_after: usize) -> Vec<(Duration, u8, u16, u16)> {
    let file = InputFile::new("gesture", line.as_bytes());
    let (mut platform, mut mem) = new_platform_and_ram();
    program_xhci_bar0(&mut platform, &mut mem);
    let first_event = configure_dci3_and_dci5_interrupt_in_over_bar0(&mut platform, &mut mem);
    platform.set_xhci_pointer_report_interval(XHCI_POINTER_REPORT_INTERVAL);
    let start = Instant::now();
    let mut input = file.controller(start);
    assert!(input.prepare_tick(start, false));
    let mut reports = Vec::new();
    write_dci5_normal_trb(&mut mem, DCI5_RING, BUFFER);
    for step in 0..1000 {
        let now = start + Duration::from_millis(step);
        platform.set_host_now(now);
        input.apply_pending(&mut platform, &mut mem, now);
        platform.drain_xhci_pointer_input_reports(&mut mem);
        let stats = platform.xhci_pointer_input_report_stats();
        let emitted = stats.emitted_move_reports
            + stats.emitted_button_reports
            + stats.emitted_release_reports;
        if emitted as usize == reports.len() {
            continue;
        }
        let r = read_bytes(&mem, BUFFER, 6);
        assert_eq!(r[5], 0, "no wheel");
        let axis = |at: usize| u16::from_le_bytes([r[at], r[at + 1]]);
        reports.push((now - start, r[0], axis(1), axis(3)));
        assert_eq!(
            emitted as usize,
            reports.len(),
            "one paced report at a time"
        );
        acknowledge_event_ring_dequeue(&mut platform, &mut mem, (first_event + emitted) % 16);
        if reports.len() == reset_after {
            reset_xhci_host_controller_over_bar0(&mut platform, &mut mem);
        }
        write_dci5_normal_trb(&mut mem, DCI5_RING + TRB_SIZE * emitted, BUFFER);
    }
    assert!(input.pending.is_empty());
    assert!(
        platform.xhci_pointer_report_deadline().is_none(),
        "nothing is left queued"
    );
    reports
}

/// Times at which the guest sees the button change, with its new state.
fn changes(reports: &[(Duration, u8, u16, u16)]) -> Vec<(Duration, u8)> {
    let mut held = 0;
    let mut changes = Vec::new();
    for &(at, buttons, ..) in reports {
        if buttons != held {
            changes.push((at, buttons));
            held = buttons;
        }
    }
    changes
}

#[test]
fn double_click_outlasts_debounce_and_stays_a_double_click() {
    if !in_linux_mode("double_click_outlasts_debounce_and_stays_a_double_click") {
        return;
    }
    let reports = deliver("POINTER double-click:100x200\n", usize::MAX);
    assert!(reports.iter().all(|r| (r.2, r.3) == (100, 200)));
    let changes = changes(&reports);
    assert_eq!(
        changes.iter().map(|c| c.1).collect::<Vec<_>>(),
        [1, 0, 1, 0]
    );
    for pair in changes.windows(2) {
        // One report of slack: the guest may handle an edge late.
        assert!(
            pair[1].0 - pair[0].0 > DEBOUNCE + XHCI_POINTER_REPORT_INTERVAL,
            "{changes:?}"
        );
    }
    // A 40 ms gap lost the second click on a real GNOME guest.
    assert!(
        changes[2].0 - changes[1].0 >= Duration::from_millis(100),
        "{changes:?}"
    );
    // GTK and GNOME default to 400 ms.
    assert!(
        changes[2].0 - changes[0].0 < Duration::from_millis(200),
        "{changes:?}"
    );
}

#[test]
fn drag_holds_moves_and_releases_at_the_end() {
    if !in_linux_mode("drag_holds_moves_and_releases_at_the_end") {
        return;
    }
    // Ends at the far corner and goes left: neither axis may wrap.
    let reports = deliver("POINTER drag:32767x100:7x32767\n", usize::MAX);
    let changes = changes(&reports);
    assert_eq!(changes.iter().map(|c| c.1).collect::<Vec<_>>(), [1, 0]);
    assert_eq!((reports[0].2, reports[0].3), (32767, 100));
    let last = reports.last().unwrap();
    assert_eq!((last.1, last.2, last.3), (0, 7, 32767));
    let mut points: Vec<_> = reports.iter().map(|r| (r.2, r.3)).collect();
    points.dedup();
    assert_eq!(points.len(), 9, "{points:?}");
    assert!(
        points
            .windows(2)
            .all(|p| p[1].0 < p[0].0 && p[1].1 > p[0].1),
        "{points:?}"
    );
    let at = |point: (u16, u16)| reports.iter().find(|r| (r.2, r.3) == point).unwrap().0;
    // A client must answer the press before the pointer leaves, and the target before the drop.
    assert!(at(points[1]) - at(points[0]) >= Duration::from_millis(80));
    assert!(changes[1].0 - at(points[8]) >= Duration::from_millis(80));
    assert!(changes[1].0 < Duration::from_millis(500));
}

#[test]
fn controller_reset_during_a_drag_drops_the_rest_of_it() {
    if !in_linux_mode("controller_reset_during_a_drag_drops_the_rest_of_it") {
        return;
    }
    assert_eq!(deliver("POINTER drag:1x2:300x400\n", 30).len(), 30);
}

#[test]
fn a_gesture_is_one_whole_linux_only_command() {
    for value in ["double-click:1x2", "drag:1x2:3x4"] {
        assert!(XhciPointerInputTrigger::from_env_value("pointer", value).is_err());
        assert!(crate::env_flag(FLAG) || parse_pointer_input_actions(value, true).is_err());
    }
    if !in_linux_mode("a_gesture_is_one_whole_linux_only_command") {
        return;
    }
    // Whatever survives of a cut or joined line never presses without releasing.
    let whole = "drag:11x22:33x44";
    for end in 1..whole.len() {
        if let Ok(actions) = parse_pointer_input_actions(&whole[..end], true) {
            assert!(matches!(
                actions.last(),
                Some(bridgevm_hvf::xhci::PointerInputAction::Release(_))
            ));
        }
    }
    for value in [
        "drag:1x2",
        "drag:1x2:3",
        "drag:1x2:3x4:5x6",
        "drag:1x2:32768x4",
        "double-click:32768x1",
        "double-click:1",
        "move:0x0,double-click:1x2",
        "drag:1x2:3x4,press:1x2",
        "drag:1x2:3x4POINTER click:1x2",
    ] {
        assert!(parse_pointer_input_actions(value, true).is_err(), "{value}");
    }
}

#[test]
fn a_full_queue_takes_a_whole_gesture_or_none_of_it() {
    let contents = "KEY enter\n".repeat(64) + "POINTER drag:1x2:3x4\n";
    let file = InputFile::new("gesture-full", contents.as_bytes());
    let mut input = file.controller(Instant::now());
    input.read_new_commands();
    assert!(input
        .pending
        .iter()
        .all(|c| matches!(c, LiveInputCommand::Key(_))));
    input.pending.pop_front();
    input.read_new_commands();
    assert!(
        matches!(input.pending.back(), Some(LiveInputCommand::Pointer(v)) if v == "drag:1x2:3x4")
    );
}
