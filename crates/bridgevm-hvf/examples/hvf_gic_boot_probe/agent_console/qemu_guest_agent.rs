//! qemu-guest-agent in a Linux guest (QEMU's "Guest Agent Protocol Reference"):
//! one JSON object per line, answered in order, with no request IDs.
//!
//! One request is on the wire at a time, and only setting the clock is ever
//! repeated. Its reply may never come (the agent stopped, the VM was suspended),
//! so when it is late a `guest-sync-delimited` follows it: once that is answered,
//! the earlier reply is not coming. The port closing asks for a sync too.
//!
//! Requests come as lines on the VM's control file:
//! - `BVQGA exec <id> <seconds> <base64 script>` runs it with `/bin/sh -c`. The
//!   output goes to run.log as Windows' does (`BVAGENT CMD`/`END`), or
//!   `BVQGA failed <id>: <reason>`.
//! - `BVQGA put <id> <seconds> <base64 Mac file> <base64 Linux path>` and
//!   `BVQGA get <id> <seconds> <base64 Linux path> <base64 new Mac file>` copy
//!   one file to a new path (qemu_guest_copy.rs): `BVQGA done <id> bytes=<n>`
//!   or `BVQGA failed <id>: <reason>`, and `BVQGA progress <id> bytes=<n>` until then.
//! - `BVCLIPSYNC on` and `BVCLIPSYNC off` are for spice_clipboard.rs.
//! - `BVNETFORWARD <HOST:GUEST,...>` is for the NAT; Linux takes no part in it.
//! - `BVQGA shutdown` asks Linux to power off, if the agent can be asked soon.
//!
//! Linux has no other source for its clock after a suspend, a pause or a Mac
//! sleep, so this sets it then. Without the agent, `BVQGA clock behind` tells the
//! app, which tells the user.

use super::qemu_guest_copy::{close_request, GuestCopy};
use super::resident_service::net_forward_spec;
use super::service_thread::HostService;
use super::*;
use crate::guest_text::escape_guest_text;
use bridgevm_hvf::net_nat::{parse_forwards, request_forwards, PortForward};
use bridgevm_hvf::virtio_console::AGENT_PORT_CLOSED;
use serde_json::{json, Value};
use std::time::{SystemTime, UNIX_EPOCH};

/// How late a reply or a sync may be before the next sync.
const REPLY_WAIT: Duration = Duration::from_secs(5);
/// Linux must not power off long after the user asked.
const SHUTDOWN_WAIT: Duration = Duration::from_secs(10);
const EXEC_POLL: Duration = Duration::from_millis(250);
const COPY_PROGRESS: Duration = Duration::from_millis(500);
/// The agent keeps 16 MiB each of stdout and stderr, sent as base64.
const MAX_REPLY_BYTES: usize = 48 * 1024 * 1024;
const MAX_OUTPUT_BYTES: usize = 4 * 1024 * 1024;
const MAX_WAITING: usize = 16;

/// The user hears of a clock that is further behind than this.
const CLOCK_BEHIND: Duration = Duration::from_secs(60);

/// The agent has answered in this run: a held power button press need not wait longer.
pub static LINUX_ANSWERED: AtomicBool = AtomicBool::new(false);

#[derive(Clone, Copy, PartialEq, Eq)]
enum Call {
    SetTime,
    Shutdown,
    /// A file a failed copy left open.
    Close,
    Job,
}

struct Job {
    id: String,
    until: Instant,
    work: Work,
}

enum Work {
    /// `pid`: once `guest-exec` answered.
    Exec { script: String, pid: Option<i64> },
    Copy(GuestCopy),
}

pub struct QemuGuestAgent {
    ctl_path: String,
    ctl_offset: u64,
    ctl_framer: LineFramer,
    /// Hands port forwards to the NAT. Its slot is one per process, so tests pass their own.
    forward: fn(Vec<PortForward>),
    replies: LineFramer,
    lines: Vec<String>,
    /// While syncing: the first sync ID since it began, and when to send another.
    syncing: Option<(i64, Option<Instant>)>,
    first_sync: i64,
    next_sync: i64,
    /// run.log says the agent answers.
    ready: bool,
    in_flight: Option<(Call, Instant)>,
    job: Option<Job>,
    waiting: VecDeque<Job>,
    open_files: Vec<i64>,
    next_poll: Option<Instant>,
    next_progress: Option<Instant>,
    /// Asked for, until then.
    shutdown: Option<Instant>,
    clock: HostClock,
    set_clock: bool,
}

impl QemuGuestAgent {
    /// `resumed`: this boot continues a suspended VM.
    pub fn from_env(resumed: bool) -> Option<Self> {
        let path = std::env::var(CTL_ENV).ok().filter(|path| !path.is_empty())?;
        Some(Self::new(path, resumed, request_forwards))
    }

    fn new(ctl_path: String, resumed: bool, forward: fn(Vec<PortForward>)) -> Self {
        // The app has nothing to write for Linux, and vmctl.py only appends.
        use std::os::unix::fs::OpenOptionsExt;
        let _ = std::fs::OpenOptions::new().create(true).append(true).mode(0o600).open(&ctl_path);
        // Unlike any ID an earlier process sent.
        let first = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_or(1, |now| now.as_micros() as i64);
        // Lines for an earlier boot are not run again.
        let ctl_offset = std::fs::metadata(&ctl_path).map_or(0, |file| file.len());
        // Except the port forwards: the app empties the file at each start, so they are
        // newer than the launch options, which a restart of Linux uses again.
        let ctl = std::fs::read(&ctl_path).unwrap_or_default();
        if let Some(spec) = String::from_utf8_lossy(&ctl).lines().rev().find_map(net_forward_spec) {
            forward(parse_forwards(spec));
        }
        Self {
            ctl_offset,
            ctl_path,
            ctl_framer: LineFramer::new(),
            forward,
            replies: LineFramer::new(),
            lines: Vec::new(),
            syncing: Some((first, None)),
            first_sync: first,
            next_sync: first,
            ready: false,
            in_flight: None,
            job: None,
            waiting: VecDeque::new(),
            open_files: Vec::new(),
            next_poll: None,
            next_progress: None,
            shutdown: None,
            clock: HostClock::from_env(),
            set_clock: resumed,
        }
    }

    fn sync(&mut self) {
        self.syncing.get_or_insert((self.next_sync, None));
    }

    fn clock_stood_still(&mut self, gap: Duration) {
        self.set_clock = true;
        if !self.ready && gap >= CLOCK_BEHIND {
            println!("BVQGA clock behind");
        }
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
            if let Some(spec) = net_forward_spec(&line) {
                (self.forward)(parse_forwards(spec));
                continue;
            }
            let words: Vec<_> = line.split_whitespace().collect();
            match words[..] {
                ["BVCLIPSYNC", "on"] => super::spice_clipboard::switch(true),
                ["BVCLIPSYNC", "off"] => super::spice_clipboard::switch(false),
                ["BVQGA", "shutdown"] => self.shutdown = Some(now + SHUTDOWN_WAIT),
                ["BVQGA", verb, id, seconds, ref fields @ ..] => {
                    let id = escape_guest_text(id.as_bytes());
                    let queued = job_work(verb, fields).and_then(|work| {
                        let seconds: u32 = seconds.parse().map_err(|_| "the time limit is not a number")?;
                        if self.waiting.len() >= MAX_WAITING {
                            return Err("too many requests are waiting".into());
                        }
                        Ok((work, now + Duration::from_secs(seconds.into())))
                    });
                    match queued {
                        Ok((work, until)) => self.waiting.push_back(Job { id, until, work }),
                        Err(reason) => failed(&id, &format!("not run: {reason}")),
                    }
                }
                _ => {}
            }
        }
    }

    fn handle_reply(&mut self, line: &str) {
        let Ok(mut reply) = serde_json::from_str::<Value>(line) else {
            return;
        };
        // File handles are numbers too, but small ones.
        if let Some(id) = reply["return"].as_i64().filter(|id| (self.first_sync..self.next_sync).contains(id)) {
            if self.syncing.is_some_and(|(first, _)| id >= first) {
                self.syncing = None;
                if !std::mem::replace(&mut self.ready, true) {
                    println!("BVQGA ready");
                    LINUX_ANSWERED.store(true, Ordering::Relaxed);
                }
                // Replies keep the order of the requests: this one's is lost.
                match self.in_flight.take() {
                    Some((Call::Job, _)) => self.fail_job("the agent stopped answering; the request may have run"),
                    Some((Call::SetTime, _)) => self.set_clock = true,
                    _ => {}
                }
            }
            return;
        }
        // The agent's answer to the 0xff before a sync, not to a request.
        if reply["error"]["desc"].as_str().is_some_and(|desc| desc.starts_with("JSON parse error")) {
            return;
        }
        let Some((call, _)) = self.in_flight.take() else {
            return;
        };
        let reply = match &reply["error"] {
            Value::Null => Ok(reply["return"].take()),
            error => Err(escape_guest_text(error["desc"].as_str().unwrap_or("unknown error").as_bytes())),
        };
        match (call, reply) {
            (Call::SetTime, reply) => println!("{}", clock_line(reply.err())),
            (Call::Shutdown, Err(error)) => println!("BVQGA shutdown failed: {error}"),
            (Call::Shutdown, Ok(_)) | (Call::Close, _) => {}
            (Call::Job, reply) => self.job_reply(reply),
        }
    }

    fn job_reply(&mut self, reply: Result<Value, String>) {
        let Some(job) = self.job.as_mut() else {
            // Past its time limit; a file it just opened is still open.
            self.open_files.extend(reply.ok().and_then(|value| value.as_i64()));
            return;
        };
        let result = match &mut job.work {
            Work::Copy(copy) => copy.reply(reply).inspect(|done| {
                if *done {
                    println!("BVQGA done {} bytes={}", job.id, copy.bytes);
                }
            }),
            Work::Exec { pid: Some(_), .. } => reply
                .map(|status| exec_ended(&job.id, &status))
                .map_err(|error| format!("the agent lost track of the command, which may have run: {error}")),
            Work::Exec { pid, .. } => reply.map_err(|error| format!("not run: {error}")).and_then(|started| {
                *pid = started["pid"].as_i64();
                pid.map(|_| false)
                    .ok_or_else(|| "the agent sent no process ID; the command may have run".into())
            }),
        };
        match result {
            Ok(true) => self.job = None,
            Ok(false) => {}
            Err(reason) => self.fail_job(&reason),
        }
    }

    fn fail_job(&mut self, reason: &str) {
        if let Some(job) = self.job.take() {
            failed(&job.id, reason);
            if let Work::Copy(copy) = job.work {
                self.open_files.extend(copy.handle);
                copy.abandon();
            }
        }
    }

    fn drop_late_jobs(&mut self, now: Instant) {
        self.waiting.retain(|job| {
            let keep = now < job.until;
            if !keep {
                failed(&job.id, "not run: Linux's agent did not get to it in time");
            }
            keep
        });
        if self.job.as_ref().is_some_and(|job| now >= job.until) {
            self.fail_job("not finished at the time limit");
        }
    }

    /// The next request, when the wire is free.
    fn next_call(&mut self, now: Instant) -> Option<(Call, Value)> {
        if let Some(until) = self.shutdown.take() {
            if now < until {
                return Some((Call::Shutdown, json!({"execute": "guest-shutdown"})));
            }
            println!("BVQGA shutdown failed: not asked, the agent did not answer in time");
        }
        if std::mem::take(&mut self.set_clock) {
            let time = self.clock.resync_target(SystemTime::now()).duration_since(UNIX_EPOCH).ok()?;
            let time = time.as_nanos() as i64;
            return Some((Call::SetTime, json!({"execute": "guest-set-time", "arguments": {"time": time}})));
        }
        if let Some(handle) = self.open_files.pop() {
            return Some((Call::Close, close_request(Some(handle))));
        }
        if self.job.is_none() {
            self.job = Some(self.waiting.pop_front()?);
        }
        let request = match &mut self.job.as_mut()?.work {
            Work::Copy(copy) => copy.request(),
            Work::Exec { script, pid: None } => Ok(json!({"execute": "guest-exec", "arguments": {
                "path": "/bin/sh", "arg": ["-c", script], "capture-output": true}})),
            Work::Exec { pid, .. } => {
                if self.next_poll.is_some_and(|at| now < at) {
                    return None;
                }
                self.next_poll = Some(now + EXEC_POLL);
                Ok(json!({"execute": "guest-exec-status", "arguments": {"pid": pid}}))
            }
        };
        match request {
            Ok(request) => Some((Call::Job, request)),
            Err(reason) => {
                self.fail_job(&reason);
                None
            }
        }
    }
}

fn job_work(verb: &str, fields: &[&str]) -> Result<Work, String> {
    let fields: Option<Vec<String>> = fields
        .iter()
        .map(|field| String::from_utf8(base64_decode(field).ok()?).ok().filter(|text| !text.contains('\0')))
        .collect();
    match (verb, fields.as_deref()) {
        ("exec", Some([script])) => Ok(Work::Exec { script: script.clone(), pid: None }),
        ("put", Some([mac, linux])) if linux.starts_with('/') => {
            GuestCopy::put(mac.into(), linux.clone()).map(Work::Copy)
        }
        ("get", Some([linux, mac])) if linux.starts_with('/') => {
            Ok(Work::Copy(GuestCopy::get(linux.clone(), mac.into())))
        }
        _ => Err("not a request this version of BridgeVM knows".into()),
    }
}

/// Prints an ended command's result; false while it runs.
fn exec_ended(id: &str, status: &Value) -> bool {
    if status["exited"] != true {
        return false;
    }
    let signal = status["signal"].as_i64().map(|signal| signal.saturating_add(128));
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
    let code = status["exitcode"].as_i64().or(signal).and_then(|code| i32::try_from(code).ok());
    println!("{}", harness_protocol::command_output_text(&format!("BVQGA {id}"), code.unwrap_or(255), &output));
    true
}

/// The agent sets Linux's clock first and then the hardware's from it, with
/// `hwclock`, which Ubuntu Desktop does not have. The VM's hardware clock is
/// right already.
fn clock_line(error: Option<String>) -> String {
    match error.filter(|error| !error.contains("set hardware clock to system time")) {
        Some(error) => format!("BVQGA clock failed: {error}"),
        None => "BVQGA clock set".into(),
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
        if let Some(Job { id, work: Work::Copy(copy), .. }) = &self.job {
            if copy.bytes > 0 && self.next_progress.is_none_or(|at| now >= at) {
                println!("BVQGA progress {id} bytes={}", copy.bytes);
                self.next_progress = Some(now + COPY_PROGRESS);
            }
        }
        self.clock.tick(SystemTime::now(), Instant::now(), Duration::ZERO);
        let gap = std::mem::take(&mut self.clock.pending_gap_ms);
        if gap > 0 {
            self.clock_stood_still(Duration::from_millis(gap));
        }
        self.read_ctl(now);
        self.drop_late_jobs(now);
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

    fn note_vm_pause(&mut self, paused: Duration) {
        self.clock_stood_still(paused);
    }
}

#[cfg(test)]
#[path = "qemu_guest_agent_tests.rs"]
mod tests;
