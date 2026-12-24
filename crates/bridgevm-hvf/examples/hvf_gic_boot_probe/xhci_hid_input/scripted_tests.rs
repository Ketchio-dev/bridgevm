use std::time::{Duration, Instant};

use bridgevm_hvf::fwcfg::GuestMemoryMut;
use bridgevm_hvf::platform_virt::{FlatGuestRam, VirtPlatform};
use bridgevm_hvf::xhci::PointerInputAction;

use super::test_support::*;
use super::{parse_pointer_input_actions, ScriptedInput};

const MARKER: &str = "READY";
const MS: Duration = Duration::from_millis(1);

fn script(name: &'static str, actions: &str, delay_ms: &str, captures_ms: &str) -> ScriptedInput {
    let captures = Some(captures_ms);
    ScriptedInput::parse(name, actions, Some(MARKER), Some(delay_ms), captures).unwrap()
}

/// A guest whose driver polls the keyboard and the pointer, 30 ms apart.
fn guest() -> (VirtPlatform, FlatGuestRam) {
    let (mut platform, mut mem) = new_platform_and_ram();
    program_xhci_bar0(&mut platform, &mut mem);
    configure_dci3_and_dci5_interrupt_in_over_bar0(&mut platform, &mut mem);
    platform.set_xhci_report_interval(MS * 30);
    (platform, mem)
}

fn key_buffer(index: u64) -> u64 {
    DCI3_KEY_BUFFER + 0x20 * index
}

fn post_key_transfers(mem: &mut FlatGuestRam, count: u64) {
    for index in 0..count {
        write_dci3_normal_trb(mem, DCI3_RING + TRB_SIZE * index, key_buffer(index));
        assert!(mem.write_bytes(key_buffer(index), &[0xaa; 8]));
    }
}

#[test]
fn a_bad_script_is_refused() {
    let parse = |actions, delay, captures| {
        ScriptedInput::parse("setup-input", actions, None, delay, captures).err()
    };
    assert_eq!(parse("enter", None, None), None);
    assert_eq!(parse("hello", None, None), Some("arbitrary_text"));
    assert_eq!(parse("enter", Some("soon"), None), Some("delay_invalid"));
    assert_eq!(parse("enter", None, Some("5,,7")), Some("delay_invalid"));
}

#[test]
fn keys_wait_for_the_marker_and_the_delay_then_go_once() {
    let (mut platform, mut mem) = guest();
    post_key_transfers(&mut mem, 2);
    let mut keys = script("setup-input", "enter", "50", "5,15");
    let mut labels = Vec::new();
    let start = Instant::now();
    let mut tick = |platform: &mut VirtPlatform, mem: &mut FlatGuestRam, ms: u32| {
        labels.clear();
        let wake = keys.tick(platform, mem, start + MS * ms, &mut labels);
        (wake.map(|at| at - start), labels.join(" "))
    };
    assert_eq!(tick(&mut platform, &mut mem, 0), (None, "".into()));
    emit_uart(&mut platform, MARKER.as_bytes());
    assert_eq!(tick(&mut platform, &mut mem, 1), (Some(MS * 51), "".into()));
    assert_eq!(platform.xhci_setup_input_report_stats().queued_actions, 0);
    // The first report is paced from this pass, not from the last vCPU exit.
    platform.set_host_now(start);
    let sent = tick(&mut platform, &mut mem, 51);
    assert_eq!(sent, (Some(MS * 56), "setup-input-before".into()));
    assert_eq!(read_bytes(&mem, key_buffer(0), 8), [0, 0, 0x28, 0, 0, 0, 0, 0]);
    platform.set_host_now(start + MS * 80);
    assert!(!platform.drain_xhci_setup_input_reports(&mut mem));
    platform.set_host_now(start + MS * 81);
    assert!(platform.drain_xhci_setup_input_reports(&mut mem));
    assert_eq!(read_bytes(&mem, key_buffer(1), 8), [0; 8]);
    let late = "setup-input-delay-5ms setup-input-delay-15ms";
    assert_eq!(tick(&mut platform, &mut mem, 90), (None, late.into()));
    // A controller reset does not type it again.
    reset_xhci_host_controller_over_bar0(&mut platform, &mut mem);
    assert_eq!(tick(&mut platform, &mut mem, 100), (None, "".into()));
    assert_eq!(platform.xhci_setup_input_report_stats().queued_actions, 1);
}

#[test]
fn keys_a_reset_dropped_unsent_go_again() {
    let (mut platform, mut mem) = guest();
    let mut keys = script("setup-input", "enter", "0", "5");
    let mut labels = Vec::new();
    emit_uart(&mut platform, MARKER.as_bytes());
    let now = Instant::now();
    // The guest has no transfer ready: queued, not sent, and not queued twice.
    for _ in 0..2 {
        assert_eq!(keys.tick(&mut platform, &mut mem, now, &mut labels), None);
        assert_eq!(platform.xhci_setup_input_report_stats().queued_actions, 1);
    }
    reset_xhci_host_controller_over_bar0(&mut platform, &mut mem);
    configure_dci3_interrupt_in_over_bar0(&mut platform, &mut mem);
    post_key_transfers(&mut mem, 1);
    assert!(keys.tick(&mut platform, &mut mem, now, &mut labels).is_some());
    assert_eq!(read_bytes(&mem, key_buffer(0), 8), [0, 0, 0x28, 0, 0, 0, 0, 0]);
}

#[test]
fn scripts_on_one_marker_type_one_after_another() {
    let (mut platform, mut mem) = guest();
    let mut scripts = [
        script("setup-input", "text:cmd", "0", "5"),
        script("setup-input-2", "enter", "10", "5"),
        script("setup-input-3", "text:ip,enter", "20", "5"),
    ];
    emit_uart(&mut platform, MARKER.as_bytes());
    let expected = [0x06, 0x10, 0x07, 0x28, 0x0c, 0x13, 0x28];
    post_key_transfers(&mut mem, expected.len() as u64 * 2);
    let base = Instant::now();
    for tick in 0..60 {
        let now = base + MS * 10 * tick;
        platform.set_host_now(now);
        for script in &mut scripts {
            script.tick(&mut platform, &mut mem, now, &mut Vec::new());
        }
        platform.drain_xhci_setup_input_reports(&mut mem);
    }
    for (index, usage) in (0..).zip(expected) {
        let press = read_bytes(&mem, key_buffer(index * 2), 8);
        assert_eq!(press, [0, 0, usage, 0, 0, 0, 0, 0], "key {index}");
        assert_eq!(read_bytes(&mem, key_buffer(index * 2 + 1), 8), [0; 8]);
    }
}

#[test]
fn a_pointer_script_moves_the_guest_pointer() {
    let (mut platform, mut mem) = guest();
    write_dci5_normal_trb(&mut mem, DCI5_RING, DCI5_POINTER_BUFFER);
    let mut pointer = script("pointer-input", "move:16384x8192", "0", "5");
    emit_uart(&mut platform, MARKER.as_bytes());
    let (now, mut labels) = (Instant::now(), Vec::new());
    let wake = pointer.tick(&mut platform, &mut mem, now, &mut labels);
    assert_eq!((wake, labels), (Some(now + MS * 5), vec!["pointer-input-before".to_string()]));
    let report = read_bytes(&mem, DCI5_POINTER_BUFFER, 6);
    assert_eq!(report, [0, 0, 0x40, 0, 0x20, 0]);
}

#[test]
fn pointer_actions_parse() {
    use PointerInputAction::{Click, Move, Press, Release, Scroll};
    let at = |x, y| bridgevm_hvf::xhci::PointerPosition::new(x, y).unwrap();
    let center = at(16383, 16383);
    assert_eq!(
        parse_pointer_input_actions(
            "press:1x2 move:3x4,release:3x4 right-click:center scroll:-3@3x4 click:5x6",
            false
        )
        .unwrap(),
        [
            Press { position: at(1, 2), buttons: 1 },
            Move(at(3, 4)),
            Release(at(3, 4)),
            Press { position: center, buttons: 2 },
            Release(center),
            Scroll { position: at(3, 4), delta: -3 },
            Click(at(5, 6)),
        ]
    );
    for (value, error) in [
        ("", "empty"),
        ("scroll:0@center", "unsupported_token"),
        ("jump:1x2", "unsupported_token"),
        ("move:left", "invalid_coordinate"),
        ("click:32768x1", "coordinate_out_of_range"),
        ("click:65537x1", "coordinate_out_of_range"),
    ] {
        assert_eq!(parse_pointer_input_actions(value, false), Err(error), "{value}");
    }
    let many = "click:1x1,".repeat(17);
    assert_eq!(parse_pointer_input_actions(&many, false), Err("too_long"));
    let many = "move:1x1,".repeat(14);
    assert!(parse_pointer_input_actions(&many, false).is_ok());
}
