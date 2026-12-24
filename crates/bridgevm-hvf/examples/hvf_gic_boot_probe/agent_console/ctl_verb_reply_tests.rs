//! A control-file request that starts with a raw protocol verb must leave the
//! lockstep wire slot on that verb's terminal reply. Control-file requests are
//! never retransmitted, so an unrecognised terminal reply wedged the relay.
#![cfg(test)]

use super::agent_console_tests::tests::harness;
use super::*;

fn service_harness_with_ctl(label: &str, ctl: &[u8]) -> AgentConsoleHarness {
    let path = std::env::temp_dir().join(format!("bvagent-ctl-{label}-{}.txt", std::process::id()));
    std::fs::write(&path, ctl).unwrap();
    let mut h = harness();
    h.state = AgentConsoleState::Service;
    h.service = true;
    h.ctl_path = Some(path.to_string_lossy().into_owned());
    h.ingest_ctl();
    let _ = std::fs::remove_file(&path);
    h
}

/// Send the next queued request exactly as `service_pump` does, without a
/// platform handle, and return its wire line.
fn send_next(h: &mut AgentConsoleHarness, now: Instant) -> String {
    assert!(h.in_flight.is_none(), "wire slot still occupied");
    let req = h.queue.pop_front().expect("queued request");
    assert!(h.write_service_req_line(&req, now));
    h.in_flight = Some((req, now));
    h.service_line_scratch.clone()
}

#[test]
fn ctl_ping_is_completed_by_pong_and_does_not_wedge_later_commands() {
    let mut h = service_harness_with_ctl("ping", b"PING 127.0.0.1\nwhoami\n");
    let now = Instant::now();
    assert_eq!(send_next(&mut h, now), "PING 127.0.0.1\n");
    h.handle_service_reply("PONG", None, None, now);
    assert!(
        h.in_flight.is_none(),
        "PONG left the control-file PING in flight"
    );
    assert!(send_next(&mut h, now).starts_with("RUN "));
}

const ID: &str = "12345678-1234-1234-1234-123456789abc";

#[test]
fn controls_only_rewrites_exact_control_file_pings() {
    let tag = format!("PING BVCONTROLS1 {ID}");
    let invalid = [
        format!(" {tag} 1 2"),
        format!("{tag} 1 2 "),
        format!("{tag}  1 2"),
        format!("{tag} 1\t2"),
        format!("{tag} 1 2 extra"),
        format!("{} 1 2", tag.to_uppercase()),
        "PING BVCONTROLS1 bad 1 2".into(),
        format!("{tag} 0 2"),
        format!("{tag} 1 0"),
        format!("{tag} +1 2"),
        format!("{tag} 1 02"),
        format!("{tag} 9223372036854775808 2"),
        format!("{tag} 1 4294967296"),
    ];
    let now = Instant::now();
    for command in invalid {
        let ctl = format!("{command}\n");
        let mut h = service_harness_with_ctl("controls-invalid", ctl.as_bytes());
        assert_eq!(send_next(&mut h, now), ctl);
        h.handle_service_reply("PONG", None, None, now);
        assert!(h.in_flight.is_none());
    }
    assert!(!is_raw_verb("BUTTONS1") && !is_raw_verb("BVCONTROLS1"));
}

#[test]
fn controls_keeps_the_host_label_and_only_accepts_its_own_result() {
    let args = format!("{ID} 9223372036854775807 4294967295");
    let label = format!("PING BVCONTROLS1 {args}");
    let ctl = format!("{label}\r\nPING\n");
    let mut h = service_harness_with_ctl("controls", ctl.as_bytes());
    let now = Instant::now();
    assert_eq!(send_next(&mut h, now), format!("BUTTONS1 {args}\n"));
    let stale = format!("BVCONTROLS1 {ID} 1 2 0 0 40 20 0");
    let stray = format!("OUT 0 {}", base64_encode(stale.as_bytes()));
    assert!(controls_result_text(&stray, &label, &args).unwrap().contains("exit=1\n"));
    for line in ["PONG", "OK", "ERR", "OUTEND 1"] {
        h.handle_service_reply(line, None, None, now);
        assert!(matches!(&h.in_flight, Some((ServiceReq::Ctl(c), _)) if c == &label));
    }
    let payload = format!("BVCONTROLS1 {args} 0 0 40 20 1\nBUTTON 2 3 8 4 T0s= -");
    let reply = format!("OUT 0 {}", base64_encode(payload.as_bytes()));
    assert_eq!(
        controls_result_text(&reply, &label, &args).unwrap(),
        format!("BVAGENT CMD {label} exit=0\n| BVCONTROLS1 {args} 0 0 40 20 1\n| BUTTON 2 3 8 4 T0s= -\nBVAGENT END {label}")
    );
    h.handle_service_reply(&reply, None, None, now);
    assert_eq!(send_next(&mut h, now), "PING\n");
}

#[test]
fn controls_bad_inventories_fail_as_a_whole_without_logging_guest_details() {
    let args = format!("{ID} 1 2");
    let label = format!("PING BVCONTROLS1 {args}");
    let result = |body: &str| {
        let payload = format!("BVCONTROLS1 {args} {body}");
        let line = format!("OUT 0 {}", base64_encode(payload.as_bytes()));
        controls_result_text(&line, &label, &args).unwrap()
    };
    assert!(result("0 0 16384 1 0").contains("exit=0\n"));
    for bad in [
        "0 0 1 1 0\n",
        "0 0 1 1 2\nBUTTON 0 0 1 1 - -",
        "0 0 1 1 1\nBUTTON 1 0 1 1 - -",
        "0 0 1 1 1\nBUTTON 0 0 1 1 YR== -",
        "0 0 1 1 1\nBUTTON 0 0 1 1 - /w==",
        "0 0 1 1 1\nprivate diagnostic",
        &format!(
            "0 0 1 1 1\nBUTTON 0 0 1 1 - {}",
            base64_encode(&[b'x'; 513])
        ),
        &"0".repeat(COMMAND_OUTPUT_CHUNK_BYTES),
        &format!("0 0 1 1 129{}", "\nBUTTON 0 0 1 1 - -".repeat(129)),
    ] {
        assert_eq!(
            result(bad),
            format!("BVAGENT CMD {label} exit=1\n| BVCONTROLS1 unavailable\nBVAGENT END {label}")
        );
    }
}

#[test]
fn controls_failures_release_the_slot_without_fallback_or_replay() {
    let ctl = format!("PING BVCONTROLS1 {ID} 1 2\nPING localhost\n");
    for terminal in [
        format!("OUT 255 {}", base64_encode(b"unknown token: BUTTONS1")),
        format!("OUT 1 {}", base64_encode(b"BVCONTROLS1 unavailable")),
        format!("OUT 1 {}", base64_encode(b"private helper failure")),
        "OUT 0 !!!!".into(),
        "READY new-agent".into(),
    ] {
        let mut h = service_harness_with_ctl("controls-failure", ctl.as_bytes());
        let now = Instant::now();
        assert_eq!(send_next(&mut h, now), format!("BUTTONS1 {ID} 1 2\n"));
        for beat in 1..=3 {
            let at = now + SERVICE_OVERDUE_INTERVAL * beat;
            h.service_pump_with_sender(at, &mut |_| panic!("replay"));
        }
        h.handle_service_reply_with_sender(&terminal, now, &mut |_| panic!("fallback"));
        assert_eq!(send_next(&mut h, now), "PING localhost\n");
        assert!(h.queue.is_empty());
    }
}

#[test]
fn ctl_del_error_reply_releases_the_wire_slot() {
    let mut h = service_harness_with_ctl("del", b"DEL C:\\x\n");
    let now = Instant::now();
    assert_eq!(send_next(&mut h, now), "DEL C:\\x\n");
    h.handle_service_reply(
        "ERR DEL Invalid length for a Base-64 char array",
        None,
        None,
        now,
    );
    assert!(h.in_flight.is_none());
}

#[test]
fn tagged_startapp_keeps_each_receipt_label_but_sends_only_the_app_id() {
    let launch = format!("STARTAPP {}", base64_encode("Fixture.편집기".as_bytes()));
    let first = format!("{launch} 12345678-1234-1234-1234-123456789abc");
    let second = format!("{launch} 12345678-1234-1234-1234-123456789abd");
    let commands = format!("{first}\n{second}\n{launch}\n");
    let mut h = service_harness_with_ctl("launch", commands.as_bytes());
    let now = Instant::now();
    for label in [&first, &second, &launch] {
        assert_eq!(send_next(&mut h, now), format!("{launch}\n"));
        assert!(matches!(&h.in_flight, Some((ServiceReq::Ctl(cmd), _)) if cmd == label));
        let reply = format!("OUT 0 {}", base64_encode(b"BVSTARTAPP ok"));
        h.handle_service_reply(&reply, None, None, now);
        assert!(h.in_flight.is_none());
    }
}

#[test]
fn malformed_startapp_tags_are_not_repaired_into_launches() {
    let id = "12345678-1234-1234-1234-123456789abc";
    for command in [
        format!("STARTAPP YQ== {id}x"),
        format!("STARTAPP YQ== extra {id}"),
        format!("STARTAPP YQ==  {id}"),
        format!("STARTAPP !!! {id}"),
        format!("STARTAPPS {id}"),
    ] {
        assert_eq!(command_wire_line(&command), format!("{command}\n"));
    }
}

#[test]
fn ctl_window_verb_unknown_to_an_older_agent_releases_the_wire_slot() {
    let mut h = service_harness_with_ctl("winfocus", b"WINFOCUS 42\n");
    let now = Instant::now();
    assert_eq!(send_next(&mut h, now), "WINFOCUS 42\n");
    let unknown = format!("OUT 255 {}", base64_encode(b"unknown token: WINFOCUS"));
    h.handle_service_reply(&unknown, None, None, now);
    assert!(
        h.in_flight.is_none(),
        "an older agent's unknown-token reply wedged WINFOCUS"
    );
}

#[test]
fn stray_pong_does_not_complete_a_shell_command() {
    let mut h = service_harness_with_ctl("stray", b"whoami\n");
    let now = Instant::now();
    assert!(send_next(&mut h, now).starts_with("RUN "));
    h.handle_service_reply("PONG", None, None, now);
    assert!(
        h.in_flight.is_some(),
        "a stray PONG must not complete a RUN request"
    );
}

#[test]
fn scripted_ping_is_completed_by_pong() {
    let mut h = harness();
    assert!(matches!(
        h.handle_reply_line("PONG", "PING 127.0.0.1"),
        ReplyProgress::Complete
    ));
}

/// Port forwards set while Windows runs go to the NAT, never to Windows.
#[test]
fn a_port_forward_change_goes_to_the_nat_not_to_windows() {
    use bridgevm_hvf::net_nat::{take_requested_forwards, PortForward};
    let _ = take_requested_forwards();
    let h = service_harness_with_ctl("netforward", b"BVNETFORWARD 8080:80, 3390:3389\nwhoami\n");
    let queued: Vec<_> = h
        .queue
        .iter()
        .map(|req| match req {
            ServiceReq::Ctl(command) => command.as_str(),
            _ => "another request",
        })
        .collect();
    assert_eq!(queued, ["whoami"]);
    assert_eq!(
        take_requested_forwards(),
        Some(vec![PortForward { host: 8080, guest: 80 }, PortForward { host: 3390, guest: 3389 }])
    );
    assert_eq!(resident_service::net_forward_spec("BVNETFORWARD"), Some(""), "none");
    assert_eq!(resident_service::net_forward_spec("BVNETFORWARDS 1:2"), None);
}
