//! Terminal replies that only a raw protocol verb produces.

use super::*;

/// Classify a reply to a raw-verb request before the generic reply rules.
/// Control-file requests are never retransmitted, so a terminal reply this
/// misses would hold the lockstep wire slot until the guest agent restarts.
pub(super) fn handle_verb_reply(line: &str, command: &str) -> Option<ReplyProgress> {
    if let Some(args) = controls_args(command) {
        let Some(result) = controls_result_text(line, command, args) else {
            return Some(ReplyProgress::Ignored);
        };
        println!("{result}");
        return Some(ReplyProgress::Complete);
    }
    // PONG answers only PING; a stray one must not complete a shell command.
    if line == "PONG" && command.split_whitespace().next() == Some("PING") {
        println!("BVAGENT {command} -> PONG");
        return Some(ReplyProgress::Complete);
    }
    // An agent that lacks a verb answers `OUT 255 unknown token: ...`; the
    // generic OUT rule reports it as a command result and completes it.
    if parse_out_line(line).is_some_and(|(exit, _)| exit == 255) {
        return None;
    }
    handle_window_reply(line, command)
}

/// BUTTONS1 has one OUT, never PONG or chunked output. Keep the original
/// control-file label and never log a guest error or retry as a shell line.
pub(super) fn controls_result_text(line: &str, command: &str, args: &str) -> Option<String> {
    const UNAVAILABLE: &str = "BVCONTROLS1 unavailable";
    let (exit, encoded) = parse_out_line(line)?;
    let failure = |code| harness_protocol::command_output_text(command, code, UNAVAILABLE);
    // Any OUT is terminal on this lockstep wire. Fail the query rather
    // than blocking unrelated commands behind an unusable reply.
    if exit != 0 || encoded.len() > COMMAND_OUTPUT_CHUNK_B64_BYTES {
        return Some(failure(if exit == 255 { 255 } else { 1 }));
    }
    let payload = base64_decode(encoded)
        .ok()
        .and_then(|b| String::from_utf8(b).ok());
    if let Some(text) = payload {
        let rows = text
            .strip_prefix("BVCONTROLS1 ")
            .and_then(|s| s.strip_prefix(args))
            .and_then(|s| s.strip_prefix(' '));
        if rows.and_then(valid_controls).is_some() {
            return Some(harness_protocol::command_output_text(command, 0, &text));
        }
    }
    Some(failure(1))
}

/// Check the entire inventory before passing any guest-supplied rows to run.log.
fn valid_controls(result: &str) -> Option<()> {
    let mut lines = result.split('\n');
    let (window, count) = lines.next()?.rsplit_once(' ')?;
    let bounds = rect(window, [0, 0, 16384, 16384])?;
    let count = count.parse::<u8>().ok()?;
    if count > 128 || lines.clone().count() != usize::from(count) {
        return None;
    }
    for row in lines {
        let (button, aid) = row.strip_prefix("BUTTON ")?.rsplit_once(' ')?;
        let (button, name) = button.rsplit_once(' ')?;
        rect(button, bounds)?;
        for field in [name, aid].into_iter().filter(|s| *s != "-") {
            let bytes = base64_decode(field).ok()?;
            if bytes.is_empty() || bytes.len() > 512 || base64_encode(&bytes) != field {
                return None;
            }
            std::str::from_utf8(&bytes).ok()?;
        }
    }
    Some(())
}

fn rect(s: &str, [left, top, right, bottom]: [u32; 4]) -> Option<[u32; 4]> {
    let mut fields = s.split(' ');
    let mut next = || fields.next()?.parse::<u16>().ok().map(u32::from);
    let (x, y, w, h) = (next()?, next()?, next()?, next()?);
    if fields.next().is_some() || w == 0 || h == 0 || x < left || y < top {
        return None;
    }
    (x + w <= right && y + h <= bottom).then_some([x, y, x + w, y + h])
}
