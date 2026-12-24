//! qemu-guest-agent in a Linux guest (QEMU's "Guest Agent Protocol Reference"):
//! one JSON object per line, answered in order, with no request IDs.
//!
//! One request is on the wire at a time and none is sent twice. Its reply may
//! never come (the agent stopped, the VM was suspended), so when it is late a
//! `guest-sync-delimited` follows it: once that is answered, the earlier reply
//! is not coming. The port closing asks for a sync too.
//!
//! Requests come as lines on the VM's control file:
//! - `BVQGA exec <id> <seconds> <base64 script>` runs it with `/bin/sh -c`. The
//!   output goes to run.log as Windows' does (`BVAGENT CMD`/`END`), or
//!   `BVQGA failed <id>: <reason>`.
//! - `BVQGA shutdown` asks Linux to power off.
//!
//! Linux has no other source for its clock after a suspend, a pause or a Mac
//! sleep, so this sets it then.

use super::service_thread::HostService;
use super::*;
use crate::guest_text::escape_guest_text;
use bridgevm_hvf::virtio_console::AGENT_PORT_CLOSED;
use serde_json::{json, Value};
use std::time::{SystemTime, UNIX_EPOCH};

/// How late a reply or a sync may be before the next sync.
const REPLY_WAIT: Duration = Duration::from_secs(5);
const EXEC_POLL: Duration = Duration::from_millis(250);
/// The agent keeps 16 MiB each of stdout and stderr, sent as base64.
const MAX_REPLY_BYTES: usize = 48 * 1024 * 1024;
const MAX_OUTPUT_BYTES: usize = 4 * 1024 * 1024;
const MAX_WAITING: usize = 16;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Call {
    SetTime,
    Exec,
    ExecStatus,
    Shutdown,
}

struct Exec {
    id: String,
    script: String,
    until: Instant,
    /// Once `guest-exec` answered.
    pid: Option<i64>,
}

pub struct QemuGuestAgent {
    ctl_path: String,
    ctl_offset: u64,
    ctl_framer: LineFramer,
    replies: LineFramer,
    lines: Vec<String>,
    /// While syncing: the first sync ID since it began, and when to send another.
    syncing: Option<(i64, Option<Instant>)>,
    next_sync: i64,
    /// run.log says the agent answers.
    ready: bool,
    in_flight: Option<(Call, Instant)>,
    exec: Option<Exec>,
    waiting: VecDeque<Exec>,
    next_poll: Option<Instant>,
    shutdown: bool,
    clock: HostClock,
    set_clock: bool,
}

impl QemuGuestAgent {
    pub fn from_env() -> Option<Self> {
        let path = std::env::var(CTL_ENV).ok().filter(|path| !path.is_empty());
        env_flag("BRIDGEVM_QEMU_GUEST_AGENT")
            .then_some(path)
            .flatten()
            .map(|path| Self::new(path, crate::suspend::resuming()))
    }

    fn new(ctl_path: String, resumed: bool) -> Self {
        // The app has nothing to write for Linux, and vmctl.py only appends.
        use std::os::unix::fs::OpenOptionsExt;
        let _ = std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(&ctl_path);
        // Unlike any ID an earlier process sent.
        let first = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(1, |now| now.as_micros() as i64);
        Self {
            // Lines for an earlier boot are not run again.
            ctl_offset: std::fs::metadata(&ctl_path).map_or(0, |file| file.len()),
            ctl_path,
            ctl_framer: LineFramer::new(),
            replies: LineFramer::new(),
            lines: Vec::new(),
            syncing: Some((first, None)),
            next_sync: first,
            ready: false,
            in_flight: None,
            exec: None,
            waiting: VecDeque::new(),
            next_poll: None,
            shutdown: false,
            clock: HostClock::from_env(),
            set_clock: resumed,
        }
    }

    fn sync(&mut self) {
        self.syncing.get_or_insert((self.next_sync, None));
    }

    fn read_ctl(&mut self, now: Instant) {
        let len = std::fs::metadata(&self.ctl_path).map_or(0, |file| file.len());
        if len < self.ctl_offset {
            self.ctl_offset = 0;
            self.ctl_framer = LineFramer::new();
        }
        let (mut bytes, mut lines) = (Vec::new(), Vec::new());
        if len == self.ctl_offset || !read_ctl_appended_into(&self.ctl_path, self.ctl_offset, &mut bytes) {
            return;
        }
        self.ctl_offset += bytes.len() as u64;
        self.ctl_framer.push_bounded_into(&bytes, &mut lines, MAX_CTL_COMMAND_BYTES);
        for line in lines {
            let words: Vec<_> = line.split_whitespace().collect();
            match words[..] {
                ["BVQGA", "shutdown"] => self.shutdown = true,
                ["BVQGA", "exec", id, seconds, script] => self.queue_exec(id, seconds, script, now),
                _ => {}
            }
        }
    }

    fn queue_exec(&mut self, id: &str, seconds: &str, script: &str, now: Instant) {
        let id = escape_guest_text(id.as_bytes());
        let script = base64_decode(script).ok().and_then(|script| String::from_utf8(script).ok());
        let seconds = seconds.parse::<u32>().ok();
        let (Some(script), Some(seconds)) = (script.filter(|script| !script.contains('\0')), seconds) else {
            return failed(&id, "not a script this version can run");
        };
        if self.waiting.len() >= MAX_WAITING {
            return failed(&id, "not run: too many commands are waiting");
        }
        let until = now + Duration::from_secs(seconds.into());
        self.waiting.push_back(Exec { id, script, until, pid: None });
    }

    fn handle_reply(&mut self, line: &str) {
        let Ok(mut reply) = serde_json::from_str::<Value>(line) else {
            return;
        };
        if let Some(id) = reply["return"].as_i64() {
            if self.syncing.is_some_and(|(first, _)| (first..self.next_sync).contains(&id)) {
                self.syncing = None;
                if !std::mem::replace(&mut self.ready, true) {
                    println!("BVQGA ready");
                }
                // Replies keep the order of the requests: this one's is lost.
                if let Some((Call::Exec | Call::ExecStatus, _)) = self.in_flight.take() {
                    self.end_exec("the agent stopped answering; the command may have run");
                }
            }
            return;
        }
        let Some((call, _)) = self.in_flight.take() else {
            return;
        };
        let error = reply["error"]["desc"].as_str().map(|text| escape_guest_text(text.as_bytes()));
        match (call, error) {
            (Call::SetTime, None) => println!("BVQGA clock set"),
            (Call::SetTime, Some(error)) => println!("BVQGA clock failed: {error}"),
            (Call::Shutdown, error) => println!("BVQGA shutdown failed: {}", error.unwrap_or_default()),
            (Call::Exec, Some(error)) => self.end_exec(&format!("not run: {error}")),
            (Call::ExecStatus, Some(error)) => {
                self.end_exec(&format!("the agent lost track of the command, which may have run: {error}"));
            }
            (Call::Exec, None) => match (reply["return"]["pid"].as_i64(), self.exec.as_mut()) {
                (Some(pid), Some(exec)) => exec.pid = Some(pid),
                _ => self.end_exec("the agent sent no process ID; the command may have run"),
            },
            (Call::ExecStatus, None) => self.exec_status(reply["return"].take()),
        }
    }

    fn exec_status(&mut self, status: Value) {
        if status["exited"].as_bool() != Some(true) {
            return;
        }
        let Some(exec) = self.exec.take() else { return };
        let code = status["exitcode"].as_i64().or(status["signal"].as_i64().map(|signal| 128 + signal));
        let mut output = Vec::new();
        for stream in ["out-data", "err-data"] {
            output.extend(status[stream].as_str().and_then(|data| base64_decode(data).ok()).unwrap_or_default());
        }
        let cut = output.len() > MAX_OUTPUT_BYTES;
        output.truncate(MAX_OUTPUT_BYTES);
        let mut output = String::from_utf8_lossy(&output).into_owned();
        if cut || status["out-truncated"] == true || status["err-truncated"] == true {
            output.push_str("\n[BridgeVM cut the rest of the output]");
        }
        let code = code.and_then(|code| i32::try_from(code).ok()).unwrap_or(255);
        println!("{}", harness_protocol::command_output_text(&format!("BVQGA {}", exec.id), code, &output));
    }

    fn end_exec(&mut self, reason: &str) {
        if let Some(exec) = self.exec.take() {
            failed(&exec.id, reason);
        }
    }

    fn drop_late_execs(&mut self, now: Instant) {
        self.waiting.retain(|exec| {
            let keep = now < exec.until;
            if !keep {
                failed(&exec.id, "not run: Linux's agent did not get to it in time");
            }
            keep
        });
        if self.exec.as_ref().is_some_and(|exec| now >= exec.until) {
            self.end_exec("still running at the time limit; its output is lost");
        }
    }

    /// The next request, when the wire is free.
    fn next_call(&mut self, now: Instant) -> Option<(Call, Value)> {
        if std::mem::take(&mut self.shutdown) {
            return Some((Call::Shutdown, json!({"execute": "guest-shutdown"})));
        }
        if std::mem::take(&mut self.set_clock) {
            let time = self.clock.resync_target(SystemTime::now()).duration_since(UNIX_EPOCH).ok()?;
            let time = time.as_nanos() as i64;
            return Some((Call::SetTime, json!({"execute": "guest-set-time", "arguments": {"time": time}})));
        }
        if self.exec.is_none() {
            let exec = self.exec.insert(self.waiting.pop_front()?);
            return Some((Call::Exec, json!({"execute": "guest-exec", "arguments": {
                "path": "/bin/sh", "arg": ["-c", exec.script], "capture-output": true}})));
        }
        if self.next_poll.is_some_and(|at| now < at) {
            return None;
        }
        self.next_poll = Some(now + EXEC_POLL);
        let pid = self.exec.as_ref()?.pid?;
        Some((Call::ExecStatus, json!({"execute": "guest-exec-status", "arguments": {"pid": pid}})))
    }
}

fn failed(id: &str, reason: &str) {
    println!("BVQGA failed {id}: {reason}");
}

impl HostService for QemuGuestAgent {
    fn take_inbound(&mut self, rx: &mut Vec<u8>) -> usize {
        // The device puts this byte where the port closed, and the agent before
        // a sync's reply. Either way what came before is not part of a line.
        for (index, bytes) in rx.split(|byte| *byte == AGENT_PORT_CLOSED).enumerate() {
            if index > 0 {
                self.replies = LineFramer::new();
                self.sync();
            }
            self.replies.push_bounded_into(bytes, &mut self.lines, MAX_REPLY_BYTES);
        }
        let taken = rx.len();
        rx.clear();
        taken
    }

    fn advance(&mut self, now: Instant, send: &mut dyn FnMut(&[u8])) {
        for line in std::mem::take(&mut self.lines) {
            self.handle_reply(&line);
        }
        self.clock.tick(SystemTime::now(), Instant::now(), Duration::ZERO);
        self.set_clock |= std::mem::take(&mut self.clock.pending_gap_ms) > 0;
        self.read_ctl(now);
        self.drop_late_execs(now);
        if self.in_flight.is_some_and(|(_, sent)| now.duration_since(sent) >= REPLY_WAIT) {
            self.sync();
        }
        if let Some((_, due)) = &mut self.syncing {
            if due.is_some_and(|due| now < due) {
                return;
            }
            if due.replace(now + REPLY_WAIT).is_some() && std::mem::take(&mut self.ready) {
                println!("BVQGA lost");
            }
            let id = self.next_sync;
            self.next_sync += 1;
            // 0xff makes the agent drop a request an earlier process left half sent.
            send(&[0xff]);
            send(format!("{}\n", json!({"execute": "guest-sync-delimited", "arguments": {"id": id}})).as_bytes());
        } else if self.in_flight.is_none() {
            if let Some((call, request)) = self.next_call(now) {
                self.in_flight = Some((call, now));
                send(format!("{request}\n").as_bytes());
            }
        }
    }

    fn note_vm_pause(&mut self, _paused: Duration) {
        self.set_clock = true;
    }
}

#[cfg(test)]
#[path = "qemu_guest_agent_tests.rs"]
mod tests;
