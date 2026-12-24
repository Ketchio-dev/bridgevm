//! Harness-mode GETEND completes only the GET command whose path its GETBEG named.

use super::*;

fn get_command(path: &str) -> String {
    format!("GET {}", base64_encode(path.as_bytes()))
}

/// Feed GETBEG and one GETCHUNK for `path` holding `bytes`, as the agent sends them.
fn begin(h: &mut AgentConsoleHarness, path: &str, bytes: &[u8]) {
    let path_b64 = base64_encode(path.as_bytes());
    let fragments = [
        format!("GETBEG {path_b64} {} 1", bytes.len()),
        format!("GETCHUNK 0 {}", base64_encode(bytes)),
    ];
    for fragment in fragments {
        assert!(h.take_get_fragment(&fragment));
    }
}

#[test]
fn a_getend_without_its_getbeg_is_ignored_like_any_unmatched_line() {
    let mut h = harness();
    // No GETBEG at all, while a GET or another command is in flight.
    for command in [get_command("C:\\guest\\a.txt"), "whoami".to_string()] {
        let progress = h.handle_reply_line("GETEND 0", &command);
        assert!(matches!(progress, ReplyProgress::Ignored));
    }
    // A GETBEG arrived, but it names no path the command in flight asked for.
    begin(&mut h, "C:\\guest\\a.txt", b"bytes");
    for command in ["whoami".to_string(), get_command("C:\\guest\\b.txt")] {
        let progress = h.handle_reply_line("GETEND 1", &command);
        assert!(matches!(progress, ReplyProgress::Ignored));
    }
    assert!(
        h.get_accum.is_some(),
        "an ignored GETEND consumed the reassembly"
    );
    // The GET it began still completes. The agent decodes the argument with
    // .NET's FromBase64String, which skips whitespace, so a doubled space in
    // the command names the same path.
    let own = format!("GET  {}", base64_encode(b"C:\\guest\\a.txt"));
    let progress = h.handle_reply_line("GETEND 1", &own);
    assert!(matches!(progress, ReplyProgress::Complete));
}

#[test]
fn a_getbeg_does_not_outlive_the_command_it_answered() {
    let mut h = harness();
    let command = get_command("C:\\guest\\a.txt");
    // The agent began the GET, then failed it: ERR completes the command.
    begin(&mut h, "C:\\guest\\a.txt", b"partial");
    let progress = h.handle_reply_line("ERR GET read failed", &command);
    assert!(matches!(progress, ReplyProgress::Complete));
    assert!(
        h.get_accum.is_none(),
        "the failed GET's reassembly outlived its command"
    );
    // A later GET of the same file gets a stray GETEND before any GETBEG.
    let progress = h.handle_reply_line("GETEND 1", &command);
    assert!(matches!(progress, ReplyProgress::Ignored));
}

#[test]
fn a_stray_getend_keeps_a_service_command_in_flight() {
    let mut h = harness();
    h.state = AgentConsoleState::Service;
    let get = get_command("C:\\guest\\a.txt");
    for command in ["whoami".to_string(), get.clone()] {
        h.in_flight = Some((ServiceReq::Ctl(command), Instant::now()));
        h.handle_service_reply("GETEND 0", None, None, Instant::now());
        let kept = h.in_flight.is_some();
        assert!(kept, "a GETEND without its GETBEG completed the command");
    }
    let lines = [
        format!("GETBEG {} 1 1", base64_encode(b"C:\\guest\\a.txt")),
        format!("GETCHUNK 0 {}", base64_encode(b"x")),
        "GETEND 1".to_string(),
    ];
    for line in lines {
        h.handle_service_reply(&line, None, None, Instant::now());
    }
    let completed = h.in_flight.is_none();
    assert!(completed, "the GET that its GETBEG began did not complete");
}
