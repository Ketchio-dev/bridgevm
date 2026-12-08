use super::super::desktop_switch::tests::service_harness;
use super::*;

#[test]
fn winlist_stays_in_flight_until_terminator() {
    let title = base64_encode("Untitled - Notepad".as_bytes());
    let record = format!("WIN 42 7 50 60 700 500 {title}");
    assert!(matches!(
        handle_window_reply(&record, "WINLIST"),
        Some(ReplyProgress::Incomplete)
    ));
    assert!(matches!(
        handle_window_reply("WINEND", "WINLIST"),
        Some(ReplyProgress::Complete)
    ));
    assert!(matches!(
        handle_window_reply("WIN nope", "WINLIST"),
        Some(ReplyProgress::Incomplete)
    ));
}

/// Rows with the optional trailing tokens (and ones no reader knows yet) pass through whole; a
/// row without them reads as before.
#[test]
fn winlist_rows_keep_optional_trailing_tokens() {
    let title = base64_encode("Untitled - Notepad".as_bytes());
    let exe = base64_encode(b"notepad.exe");
    for record in [
        format!("WIN 42 7 50 60 700 500 {title}"),
        format!("WIN 42 7 50 60 700 500 {title} min=1 fg=1 exe={exe}"),
        format!("WIN 43 7 90 80 400 300 {title} fg=1 exe={exe} own=42"),
        format!("WIN 44 7 60 90 200 120 {title} exe={exe} own=42 pop=1"),
        format!("WIN 42 7 50 60 700 500 {title} later=x"),
    ] {
        assert!(valid_window_record(&record), "{record}");
    }
    assert!(!valid_window_record("WIN 42 7 50 60 700 500"));
    assert!(!valid_window_record("WIN 42 7 50 60 700 500 !!! min=1"));
}

#[test]
fn mutations_require_the_matching_reply() {
    for verb in [
        "WINBOUNDS",
        "WINFOCUS",
        "WINCLOSE",
        "WINMIN",
        "WINRESTORE",
        "SHELLBAR",
        "WINWATCH",
    ] {
        assert!(is_raw_verb(verb), "{verb}");
        assert!(matches!(
            handle_window_reply(&format!("OK {verb}"), verb),
            Some(ReplyProgress::Complete)
        ));
    }
    assert!(matches!(
        handle_window_reply("OK WINFOCUS", "WINCLOSE"),
        Some(ReplyProgress::Ignored)
    ));
    for (command, reply) in [
        ("WINMIN 42", "OK WINMIN"),
        ("WINRESTORE 42", "ERR WINRESTORE"),
        ("SHELLBAR hide", "ERR SHELLBAR"),
        ("WINWATCH on", "OK WINWATCH"),
    ] {
        assert_eq!(command_wire_line(command), format!("{command}\n"));
        assert!(matches!(
            handle_window_reply(reply, command),
            Some(ReplyProgress::Complete)
        ));
        assert!(matches!(
            handle_window_reply("OK WINRESTOREX", command),
            Some(ReplyProgress::Ignored)
        ));
    }
    // WINCHANGED is a notice, never a reply.
    assert!(matches!(
        handle_window_reply("WINCHANGED", "WINWATCH on"),
        Some(ReplyProgress::Ignored)
    ));
}

fn running() -> (AgentConsoleHarness, Instant) {
    let mut h = service_harness();
    h.state = AgentConsoleState::Service;
    let now = Instant::now();
    h.last_send = Some(now);
    (h, now)
}

fn reply(h: &mut AgentConsoleHarness, line: &str, now: Instant) {
    h.handle_service_reply_with_sender(line, now, &mut |_| panic!("a reply sent a line"));
}

fn next_wire(h: &mut AgentConsoleHarness, now: Instant) -> Option<String> {
    h.service_enqueue(now);
    let mut sent = None;
    h.service_pump_with_sender(now, &mut |bytes| {
        sent = Some(String::from_utf8_lossy(bytes).into_owned());
    });
    sent
}

/// WINCHANGED comes between replies, like OPENURL: the request on the wire keeps waiting for its
/// own reply, and the app reads `BVAGENT WINCHANGED at=<unix_ms>` from run.log, with the agent's
/// `move=` tokens after it.
#[test]
fn a_window_change_between_replies_leaves_the_request_in_flight() {
    assert_eq!(
        windows_changed_line(1_789_000_000_123, ""),
        "BVAGENT WINCHANGED at=1789000000123"
    );
    assert_eq!(
        windows_changed_line(1_789_000_000_123, " move=42,-8,20,300,200 move=43,0,0,10,10"),
        "BVAGENT WINCHANGED at=1789000000123 move=42,-8,20,300,200 move=43,0,0,10,10"
    );
    let (mut h, now) = running();
    h.queue.push_back(ServiceReq::Ctl("WINMIN 42".into()));
    assert_eq!(next_wire(&mut h, now).as_deref(), Some("WINMIN 42\n"));
    assert!(h.windows_changed("WINCHANGED"));
    assert!(h.windows_changed("WINCHANGED move=42,10,20,300,200"));
    assert!(!h.windows_changed("WINCHANGEDX"));
    reply(&mut h, "WINCHANGED", now);
    reply(&mut h, "WINCHANGED move=42,10,20,300,200", now);
    assert!(matches!(h.in_flight, Some((ServiceReq::Ctl(ref c), _)) if c == "WINMIN 42"));
    assert!(h.queue.is_empty());
    reply(&mut h, "OK WINMIN", now);
    assert!(h.in_flight.is_none());
}

/// A restarted agent (a guest tools update, a sign-in) has no window watch and shows the taskbars:
/// the harness asks again for what the app last asked, and nothing after `off` / `show`.
#[test]
fn the_app_windows_mode_is_asked_again_after_an_agent_restart() {
    let (mut h, now) = running();
    let queued = |h: &AgentConsoleHarness| -> Vec<String> {
        h.queue
            .iter()
            .filter_map(|req| match req {
                ServiceReq::Ctl(c) => Some(c.clone()),
                _ => None,
            })
            .collect()
    };
    reply(&mut h, "READY BRIDGEVM v3-share2 appwindows", now);
    assert!(
        queued(&h).is_empty(),
        "never asked: not asked after a restart"
    );
    h.queue.clear();
    for (command, ok) in [
        ("WINWATCH on", "OK WINWATCH"),
        ("SHELLBAR hide", "OK SHELLBAR"),
    ] {
        h.queue.push_back(ServiceReq::Ctl(command.into()));
        assert_eq!(next_wire(&mut h, now), Some(format!("{command}\n")));
        reply(&mut h, ok, now);
        assert!(h.in_flight.is_none());
    }
    for _ in 0..2 {
        reply(&mut h, "READY BRIDGEVM v3-share2 appwindows", now);
        let asked = queued(&h);
        assert_eq!(asked.iter().filter(|c| *c == "WINWATCH on").count(), 1);
        assert_eq!(asked.iter().filter(|c| *c == "SHELLBAR hide").count(), 1);
    }
    h.queue.clear();
    for (command, ok) in [
        ("WINWATCH off", "OK WINWATCH"),
        ("SHELLBAR show", "OK SHELLBAR"),
    ] {
        h.queue.push_back(ServiceReq::Ctl(command.into()));
        assert_eq!(next_wire(&mut h, now), Some(format!("{command}\n")));
        reply(&mut h, ok, now);
    }
    reply(&mut h, "READY BRIDGEVM v3-share2 appwindows", now);
    assert!(!queued(&h)
        .iter()
        .any(|c| c.starts_with("WINWATCH") || c.starts_with("SHELLBAR")));
}

#[test]
fn correlated_query_labels_receipts_but_preserves_guest_wire_grammar() {
    let id = "12345678-1234-1234-1234-123456789abc";
    let command = format!("WINLIST {id}");
    assert_eq!(window_request_id(&command), Some(id));
    assert_eq!(window_list_label(&command), command);
    assert_eq!(command_wire_line(&command), "WINLIST\n");
    assert_eq!(window_list_label("WINLIST"), "WINLIST");
    assert_eq!(command_wire_line("WINLIST"), "WINLIST\n");
}

#[test]
fn malformed_or_injected_query_ids_are_not_correlated() {
    for command in [
        "WINLIST short",
        "WINLIST 12345678-1234-1234-1234-123456789abg",
        "WINLIST 12345678-1234-1234-1234-123456789abc\nWINCLOSE 1",
        "WINLIST  12345678-1234-1234-1234-123456789abc",
        "WINFOCUS 12345678-1234-1234-1234-123456789abc",
    ] {
        assert_eq!(window_request_id(command), None);
    }
}
