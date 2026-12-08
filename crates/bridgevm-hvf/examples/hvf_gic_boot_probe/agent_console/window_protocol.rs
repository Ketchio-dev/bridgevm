//! Reply framing for the guest-window control verbs (the app windows mode).
//!
//! `WINLIST` rows are `WIN <hwnd> <pid> <x> <y> <w> <h> <b64 title>` in z-order, front first,
//! optionally followed by `key=value` tokens (`min=1`, `fg=1`, `exe=<b64>`, `own=<hwnd>` with
//! `pop=1` for owned windows and popups, and `outer=<x>,<y>,<w>,<h>` for a window rect around the
//! visible frame) that readers ignore when they do not know them. The mutations (`WINBOUNDS`, `WINFOCUS`, `WINCLOSE`, `WINMIN`,
//! `WINRESTORE`, `SHELLBAR`, `WINWATCH`) answer `OK <verb>` or `ERR <verb>`. While `WINWATCH on`
//! holds, the agent writes `WINCHANGED` between replies, at most one per 50 ms, with a
//! `move=<hwnd>,<x>,<y>,<w>,<h>` token per window when windows only moved or resized (and an
//! `outer=<hwnd>,<x>,<y>,<w>,<h>` after it when the window rect differs); it is printed
//! for the app as `BVAGENT WINCHANGED at=<unix_ms>` with the agent's tokens after it.

use std::time::{SystemTime, UNIX_EPOCH};

use super::*;

const WATCH_ON: &str = "WINWATCH on";
const SHELL_BAR_HIDE: &str = "SHELLBAR hide";

fn window_verb(command: &str) -> Option<&str> {
    match command.split_whitespace().next()? {
        verb @ ("WINLIST" | "WINBOUNDS" | "WINFOCUS" | "WINCLOSE" | "WINMIN" | "WINRESTORE"
        | "SHELLBAR" | "WINWATCH") => Some(verb),
        _ => None,
    }
}

fn valid_window_record(line: &str) -> bool {
    let fields: Vec<_> = line.split_whitespace().collect();
    fields.len() >= 8
        && fields[0] == "WIN"
        && fields[1].parse::<u64>().is_ok()
        && fields[2].parse::<u32>().is_ok()
        && fields[3].parse::<i32>().is_ok()
        && fields[4].parse::<i32>().is_ok()
        && fields[5].parse::<u32>().is_ok()
        && fields[6].parse::<u32>().is_ok()
        && base64_decode(fields[7]).is_ok()
}

pub(super) fn handle_window_reply(line: &str, command: &str) -> Option<ReplyProgress> {
    let verb = window_verb(command)?;
    if verb == "WINLIST" {
        let label = window_list_label(command);
        if line == "WINEND" {
            println!("BVAGENT {label} WINEND");
            return Some(ReplyProgress::Complete);
        }
        if line.starts_with("WIN ") {
            if valid_window_record(line) {
                println!("BVAGENT {label} {line}");
            } else {
                println!("BVAGENT {label} malformed={line}");
            }
            return Some(ReplyProgress::Incomplete);
        }
        if line == "ERR WINLIST" || line.starts_with("ERR WINLIST ") {
            println!("BVAGENT {command} -> {line}");
            return Some(ReplyProgress::Complete);
        }
        return Some(ReplyProgress::Ignored);
    }
    if line == format!("OK {verb}")
        || line == format!("ERR {verb}")
        || line.starts_with(&format!("ERR {verb} "))
    {
        println!("BVAGENT {command} -> {line}");
        Some(ReplyProgress::Complete)
    } else {
        Some(ReplyProgress::Ignored)
    }
}

pub(super) fn window_request_id(command: &str) -> Option<&str> {
    let id = command.strip_prefix("WINLIST ")?;
    if id.len() != 36 {
        return None;
    }
    id.bytes().enumerate().all(|(index, byte)| {
        if [8, 13, 18, 23].contains(&index) { byte == b'-' } else { byte.is_ascii_hexdigit() }
    }).then_some(id)
}

fn window_list_label(command: &str) -> String {
    window_request_id(command).map(|id| format!("WINLIST {id}"))
        .unwrap_or_else(|| "WINLIST".to_string())
}

/// The run.log line for a `WINCHANGED` notice, stamped `unix_ms`, with the agent's `tokens` (the app
/// reads the ones it knows).
pub(super) fn windows_changed_line(unix_ms: u128, tokens: &str) -> String {
    let mut line = format!("BVAGENT WINCHANGED at={unix_ms}");
    for token in tokens.split_whitespace() {
        line.push(' ');
        line.push_str(token);
    }
    line
}

impl AgentConsoleHarness {
    /// A `WINCHANGED` line between replies: printed, never matched to the request in flight.
    pub(super) fn windows_changed(&self, line: &str) -> bool {
        let Some(tokens) = line.strip_prefix("WINCHANGED") else {
            return false;
        };
        if !tokens.is_empty() && !tokens.starts_with(' ') {
            return false;
        }
        let unix_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(0, |since| since.as_millis());
        println!("{}", windows_changed_line(unix_ms, tokens));
        true
    }

    /// The app's `WINWATCH` and `SHELLBAR` as sent, so a restarted agent gets them again.
    pub(super) fn note_app_windows(&mut self, command: &str) {
        match command.split_whitespace().next() {
            Some("WINWATCH") => self.win_watch = command == WATCH_ON,
            Some("SHELLBAR") => self.shell_bar_hidden = command == SHELL_BAR_HIDE,
            _ => {}
        }
    }

    /// A new agent starts with no window watch and the taskbars shown: ask again what the app asked.
    pub(super) fn resume_app_windows(&mut self) {
        for (on, command) in [
            (self.win_watch, WATCH_ON),
            (self.shell_bar_hidden, SHELL_BAR_HIDE),
        ] {
            let queued = |req: &ServiceReq| matches!(req, ServiceReq::Ctl(c) if c == command);
            if on && !self.queue.iter().any(queued) {
                self.queue.push_back(ServiceReq::Ctl(command.to_owned()));
            }
        }
    }
}

#[cfg(test)]
#[path = "window_protocol_tests.rs"]
mod tests;
