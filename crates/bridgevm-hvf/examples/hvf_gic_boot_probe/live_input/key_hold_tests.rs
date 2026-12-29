//! `KEY down:<key>` keeps the key in the boot keyboard's reports until `KEY up:<key>`: one report
//! per change, none in between, so Windows sees one continuous press and repeats it itself
//! (kbdhid's typematic). `KEY <key>` stays a tap, and keeps a held key down around it.

use super::*;
use crate::xhci_hid_input::test_support::{
    configure_dci3_interrupt_in_over_bar0, new_platform_and_ram, program_xhci_bar0, read_bytes,
    ring_dci3_doorbell, write_dci3_normal_trb, DCI3_KEY_BUFFER, DCI3_RING, TRB_SIZE,
};
use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::platform_virt::{FlatGuestRam, VirtPlatform};

const ARMED: [u8; 8] = [0xaa; 8];

/// A keyboard whose guest has armed `count` interrupt-IN buffers, each filled with `ARMED`.
fn keyboard(count: u64) -> (VirtPlatform, FlatGuestRam) {
    let (mut platform, mut mem) = new_platform_and_ram();
    program_xhci_bar0(&mut platform, &mut mem);
    configure_dci3_interrupt_in_over_bar0(&mut platform, &mut mem);
    for index in 0..count {
        write_dci3_normal_trb(&mut mem, DCI3_RING + TRB_SIZE * index, buffer(index));
        assert!(mem.write_bytes(buffer(index), &ARMED));
    }
    (platform, mem)
}

fn buffer(index: u64) -> u64 {
    DCI3_KEY_BUFFER + 0x20 * index
}

fn apply(input: &mut LiveInputController, platform: &mut VirtPlatform, mem: &mut FlatGuestRam, line: &str) {
    input.push_line(line);
    input.apply_pending(platform, mem, Instant::now());
    assert!(input.pending.is_empty(), "{line} was taken");
}

#[test]
fn a_controller_reset_stops_wakes_for_a_discarded_release() {
    let (mut platform, mut mem) = keyboard(2);
    let mut input = LiveInputController::without_file();
    platform.set_xhci_report_interval(Duration::from_millis(30));
    apply(&mut input, &mut platform, &mut mem, "KEY enter");
    assert!(input.followup(&platform).is_some());
    crate::xhci_hid_input::test_support::reset_xhci_host_controller_over_bar0(&mut platform, &mut mem);
    assert!(input.followup(&platform).is_none());
}

#[test]
fn a_single_append_keeps_its_wake_until_the_last_paced_release() {
    let (mut platform, mut mem) = keyboard(4);
    let mut input = LiveInputController::without_file();
    let start = Instant::now();
    platform.set_xhci_report_interval(Duration::from_millis(30));
    assert!(input.followup(&platform).is_none());
    input.push_line("KEY down:left");
    input.push_line("KEY up:left");
    input.push_line("KEY enter");
    input.apply_pending(&mut platform, &mut mem, start);
    assert!(input.followup(&platform).is_some(), "no more appends to wake the queued key-up");
    for tick in 1..=6 {
        let now = start + POLL_INTERVAL * tick;
        platform.set_host_now(now);
        platform.drain_xhci_setup_input_reports(&mut mem);
        input.apply_pending(&mut platform, &mut mem, now);
        assert_eq!(input.followup(&platform).is_some(), tick < 6, "tick {tick}");
    }
    assert_eq!(read_bytes(&mem, buffer(0), 8)[2], 0x50);
    assert_eq!(read_bytes(&mem, buffer(1), 8), [0; 8]);
    assert_eq!(read_bytes(&mem, buffer(2), 8)[2], 0x28);
    assert_eq!(read_bytes(&mem, buffer(3), 8), [0; 8]);
}

#[test]
fn a_held_key_stays_in_the_report_until_its_up_line() {
    let (mut platform, mut mem) = keyboard(6);
    let mut input = LiveInputController::without_file();
    apply(&mut input, &mut platform, &mut mem, "KEY down:left");
    assert_eq!(read_bytes(&mem, buffer(0), 8), [0, 0, 0x50, 0, 0, 0, 0, 0]);
    // The guest keeps polling: no report while the key is held (its next buffer stays armed).
    for _ in 0..3 {
        ring_dci3_doorbell(&mut platform, &mut mem);
    }
    assert_eq!(read_bytes(&mem, buffer(1), 8), ARMED, "Left is still down");
    let stats = platform.xhci_setup_input_report_stats();
    assert_eq!((stats.emitted_key_reports, stats.emitted_release_reports), (1, 0));
    // Text typed meanwhile is a tap that keeps Left down.
    apply(&mut input, &mut platform, &mut mem, "KEY text-hex:61");
    assert_eq!(read_bytes(&mem, buffer(1), 8), [0, 0, 0x50, 0x04, 0, 0, 0, 0]);
    assert_eq!(read_bytes(&mem, buffer(2), 8), [0, 0, 0x50, 0, 0, 0, 0, 0]);
    // A second press of the held key changes nothing; its release is one empty report.
    apply(&mut input, &mut platform, &mut mem, "KEY down:left");
    assert_eq!(read_bytes(&mem, buffer(3), 8), ARMED);
    apply(&mut input, &mut platform, &mut mem, "KEY up:left");
    assert_eq!(read_bytes(&mem, buffer(3), 8), [0; 8]);
    // A release of a key that is not down is ignored.
    apply(&mut input, &mut platform, &mut mem, "KEY up:left");
    apply(&mut input, &mut platform, &mut mem, "KEY up:ctrl+right");
    assert_eq!(read_bytes(&mem, buffer(4), 8), ARMED);
    // `KEY left` is still a whole tap.
    apply(&mut input, &mut platform, &mut mem, "KEY left");
    assert_eq!(read_bytes(&mem, buffer(4), 8), [0, 0, 0x50, 0, 0, 0, 0, 0]);
    assert_eq!(read_bytes(&mem, buffer(5), 8), [0; 8]);
}

#[test]
fn linux_physical_keys_reach_the_boot_keyboard() {
    // Exercise both launcher modes without changing the environment of parallel tests.
    const FLAG: &str = "BRIDGEVM_LINUX_KEYBOARD";
    if !crate::env_flag(FLAG) {
        for name in ["isograve", "rightalt", "keypadenter", "a", "w", "1", "slash"] {
            assert!(key_actions::parse_command(&format!("down:{name}")).is_err());
        }
        let child = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["--exact", "live_input::key_hold_tests::linux_physical_keys_reach_the_boot_keyboard"])
            .env(FLAG, "1").output().unwrap();
        assert!(child.status.success() && String::from_utf8_lossy(&child.stdout).contains("1 passed"), "{child:?}");
        return;
    }
    let (mut platform, mut mem) = keyboard(8);
    let mut input = LiveInputController::without_file();
    for command in [
        "KEY down:rightalt", "KEY down:shift", "KEY down:isobackslash", "KEY up:isobackslash",
        "KEY up:rightalt", "KEY up:shift", "KEY down:isograve", "KEY up:isograve",
    ] {
        apply(&mut input, &mut platform, &mut mem, command);
    }
    for (i, (modifier, usage)) in [
        (0x40, 0), (0x42, 0), (0x42, 0x64), (0x42, 0),
        (0x02, 0), (0, 0), (0, 0x35), (0, 0),
    ].into_iter().enumerate() {
        assert_eq!(read_bytes(&mem, buffer(i as u64), 8), [modifier, 0, usage, 0, 0, 0, 0, 0]);
    }

    // vmctl key down:w is a physical hold, not a text tap. Keep it down
    // across another key and release the two independently.
    let (mut platform, mut mem) = keyboard(6);
    for (index, (command, keys)) in [
        ("KEY down:w", [0x1a, 0]),
        ("KEY down:1", [0x1a, 0x1e]),
        ("KEY up:w", [0x1e, 0]),
        ("KEY up:1", [0, 0]),
        ("KEY down:slash", [0x38, 0]),
        ("KEY up:slash", [0, 0]),
    ].into_iter().enumerate() {
        apply(&mut input, &mut platform, &mut mem, command);
        assert_eq!(read_bytes(&mem, buffer(index as u64), 8), [0, 0, keys[0], keys[1], 0, 0, 0, 0], "{command}");
    }
    for invalid in ["w", "down:word", "down:text:w", "down:usage:26"] {
        assert!(key_actions::parse_command(invalid).is_err(), "{invalid}");
    }

    // One burst, with Return and keypad Enter held together. Only the first
    // transfer is ready; the second press blocks both releases.
    let (mut platform, mut mem) = keyboard(0);
    let arm = |mem: &mut FlatGuestRam, index| {
        let trb = DCI3_RING + TRB_SIZE * index;
        write_dci3_normal_trb(mem, trb, buffer(index));
        // Linux Normal TRB with IOC, ISP and cycle set.
        assert!(mem.write_bytes(trb + 12, &0x425u32.to_le_bytes()));
        assert!(mem.write_bytes(buffer(index), &ARMED));
    };
    arm(&mut mem, 0);
    let mut input = LiveInputController::without_file();
    let start = Instant::now();
    let interval = Duration::from_millis(crate::XHCI_REPORT_INTERVAL_DEFAULT_MS);
    platform.set_xhci_report_interval(interval);
    for line in ["KEY down:enter", "KEY down:keypadenter", "KEY up:enter", "KEY up:keypadenter"] {
        input.push_line(line);
    }
    input.apply_pending(&mut platform, &mut mem, start);
    input.apply_pending(&mut platform, &mut mem, start + POLL_INTERVAL);
    input.apply_pending(&mut platform, &mut mem, start + POLL_INTERVAL * 2);
    assert_eq!(input.followup(&platform), Some((0, 2, 1)));
    assert_eq!(read_bytes(&mem, buffer(0), 8), [0, 0, 0x28, 0, 0, 0, 0, 0]);

    // Automation samples the backlog before the next pre-run drain. Once the
    // TD is ready, followup must see progress, not the old stalled backlog.
    for index in 1..4 {
        arm(&mut mem, index);
    }
    let now = start + POLL_INTERVAL * 3;
    input.apply_pending(&mut platform, &mut mem, now);
    assert_eq!(input.followup(&platform), Some((0, 2, 0)));
    assert_eq!(read_bytes(&mem, buffer(1), 8), [0, 0, 0x28, 0x58, 0, 0, 0, 0]);
    ring_dci3_doorbell(&mut platform, &mut mem);
    assert_eq!(read_bytes(&mem, buffer(2), 8), ARMED, "keep pacing");
    input.apply_pending(&mut platform, &mut mem, now + interval);
    assert_eq!(read_bytes(&mem, buffer(2), 8), [0, 0, 0x58, 0, 0, 0, 0, 0]);
    input.apply_pending(&mut platform, &mut mem, now + interval * 2);
    assert_eq!(read_bytes(&mem, buffer(3), 8), [0; 8]);
    assert_eq!(input.followup(&platform), None);
}

#[test]
fn at_most_six_keys_are_held_and_a_seventh_is_rejected() {
    let (mut platform, mut mem) = keyboard(8);
    let mut input = LiveInputController::without_file();
    for key in ["f1", "f2", "f3", "f4", "f5", "ctrl+left"] {
        apply(&mut input, &mut platform, &mut mem, &format!("KEY down:{key}"));
    }
    assert_eq!(read_bytes(&mem, buffer(5), 8), [0x01, 0, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0x50]);
    apply(&mut input, &mut platform, &mut mem, "KEY down:f6");
    assert_eq!(read_bytes(&mem, buffer(6), 8), ARMED, "the seventh key is not pressed");
    apply(&mut input, &mut platform, &mut mem, "KEY up:ctrl+left");
    assert_eq!(read_bytes(&mem, buffer(6), 8), [0, 0, 0x3a, 0x3b, 0x3c, 0x3d, 0x3e, 0]);
}
