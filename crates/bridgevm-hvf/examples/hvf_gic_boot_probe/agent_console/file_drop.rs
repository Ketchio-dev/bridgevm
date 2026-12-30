//! Finder drops. The app stages the dropped files (regular files and folders only, names already
//! cleaned for Windows) and appends `BVDROP <id> <b64(staging folder)>` to the control file; this
//! streams that tree into the guest user's Desktop. Jobs run one at a time in arrival order.
//! `BVDROP <id> <b64> open` (Finder's Open With, a drop on the Dock icon) then opens each
//! top-level item in Windows, once all are copied.
//! `BVDROP <id> <b64> at=<x>,<y>` (a drop on the display, guest pixels) then drops the top-level
//! items on the window at that point (DROPAT), as a drag from Explorer would: a folder window
//! moves them in, an app opens them. Whatever the window does not take stays on the Desktop.
//! `BVDROP <id> <b64> name` (vmctl put-file) ends its done line with the first item's final name.
//!
//! Every wire step is its own lockstep request, so control and clipboard traffic still go out
//! between chunks, and a file is read one chunk at a time. The guest's reply wakes the service at
//! once (`AGENT_INBOUND_HOOK`, ctl_wake.rs), and the next step leaves in that same tick.

use super::*;
use std::collections::HashMap;
use std::io::Read as _;
use std::sync::mpsc;

/// Raw payload per DROPCHUNK line; base64 makes the line a third longer.
pub(super) const DROP_CHUNK_BYTES: usize = 1024 * 1024;
const DROP_PROGRESS_INTERVAL: Duration = Duration::from_millis(500);

/// One host->guest drop step. Each has a one-line reply; an agent without these verbs answers
/// `OUT 255` (unknown token) and writes nothing.
#[derive(Clone, Debug, PartialEq, Eq)]
pub(super) enum DropReq {
    /// `DROPCAPS` -> `BVDROP_CAPS 1`, the capability marker.
    Caps,
    /// `DROPDIR <b64(rel)>` -> `OK DROPDIR <b64(final name)>`.
    Dir { rel: String },
    /// `DROPBEG <b64(rel)> <size>` -> `OK DROPBEG <b64(final name)>`.
    Beg { rel: String, size: u64 },
    /// `DROPCHUNK <seq> <chars>`, then the payload as its own line of `<chars>` base64
    /// characters (the guest reads it with a compiled reader) -> `OK DROPCHUNK <seq>`.
    Chunk { seq: u64, bytes: Vec<u8> },
    /// `DROPEND <chunks>` -> `OK DROPEND <bytes>`, plus ` <b64(final name)>` when a file made at
    /// the name since DROPBEG moved the copy to another one.
    End { chunks: u64 },
    /// `DROPABORT` -> `OK DROPABORT`: the guest deletes its half-written file.
    Abort,
    /// `OPENFILE <b64(name)>` -> `OK OPENFILE` | `ERR OPENFILE <why>`: the guest opens a top-level
    /// item by the final name it gave it, with its default Windows app.
    Open { name: String },
    /// `DROPAT <x> <y> <b64(name)>...` -> `OK DROPAT <copy|move|link|none|desktop>` |
    /// `ERR DROPAT <why>`: the guest drops the top-level items on the window at the point.
    Place { x: u32, y: u32, names: Vec<String> },
}

/// The most top-level items one DROPAT names (bvagent.ps1 Invoke-BvDropAt): more stay on the Desktop.
const DROP_PLACE_MAX_ITEMS: usize = 1024;
/// Guest pixels past this are no screen point (as the agent checks).
const DROP_PLACE_MAX_COORD: u32 = 16384;

pub(super) fn is_drop_req(req: &ServiceReq) -> bool {
    matches!(req, ServiceReq::Drop(_))
}

struct DropEntry {
    /// Path below the staging folder, '/'-separated.
    host_rel: String,
    /// None for a folder.
    size: Option<u64>,
}

struct DropFile {
    file: std::fs::File,
    size: u64,
    read: u64,
    chunks: u64,
}

struct ActiveDrop {
    id: String,
    root: PathBuf,
    entries: Vec<DropEntry>,
    next: usize,
    files: u64,
    bytes: u64,
    done_files: u64,
    done_bytes: u64,
    /// Host folder -> the guest folder it became (the guest renames on a name collision).
    folders: HashMap<String, String>,
    file: Option<DropFile>,
    scan: Option<DropScan>,
    started: Instant,
    last_progress: Option<Instant>,
    /// Chunk round trips (send to reply) for the done line's per-chunk timing.
    chunks: u64,
    chunk_wire: Duration,
    /// `BVDROP ... open`.
    open: bool,
    /// `BVDROP ... at=<x>,<y>`: drop the items there once all are copied, and how that went.
    at: Option<(u32, u32)>,
    placed: Option<String>,
    /// `BVDROP ... name`: the done line gives the first item's final name, in base64.
    name: bool,
    /// The top-level items' final guest names, opened or dropped in this order once all are copied.
    top: Vec<String>,
    open_next: usize,
    opened: usize,
}

/// A `BVDROP` request waiting for the drop before it to end.
struct DropJob {
    id: String,
    staging: PathBuf,
    /// Open each item after copying.
    open: bool,
    /// Drop the items on the window at this guest point after copying.
    at: Option<(u32, u32)>,
    /// Report the first item's final name.
    name: bool,
}

#[derive(Default)]
pub(super) struct FileDrops {
    waiting: VecDeque<DropJob>,
    active: Option<ActiveDrop>,
}

impl FileDrops {
    /// `<id> <b64(staging folder)> [open] [at=<x>,<y>] [name]` from a `BVDROP` control line. Unknown
    /// fields, and a point that is not one, are ignored.
    pub(super) fn submit(&mut self, request: &str) {
        let parsed = request.split_once(' ').and_then(|(id, rest)| {
            let id_ok = !id.is_empty()
                && id.len() <= 64
                && id.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-');
            let mut fields = rest.split_whitespace();
            let path = String::from_utf8(base64_decode(fields.next()?).ok()?).ok()?;
            let (mut open, mut at, mut name) = (false, None, false);
            for field in fields {
                open |= field == "open";
                name |= field == "name";
                if let Some(point) = field.strip_prefix("at=").and_then(drop_point) {
                    at = Some(point);
                }
            }
            (id_ok && path.starts_with('/')).then(|| DropJob {
                id: id.to_string(),
                staging: PathBuf::from(path),
                open,
                at,
                name,
            })
        });
        match parsed {
            Some(job) => self.waiting.push_back(job),
            None => println!("BVAGENT DROP failed - bad-request"),
        }
    }

    /// A drop is running. One that waits starts after a guest tools update.
    pub(super) fn is_running(&self) -> bool {
        self.active.is_some()
    }

    pub(super) fn waiting_to_open(&self) -> bool {
        self.waiting.front().is_some_and(|job| job.open)
    }
}

/// `<x>,<y>` in guest pixels.
fn drop_point(text: &str) -> Option<(u32, u32)> {
    let coord = |n: &str| {
        let digits = !n.is_empty() && n.len() <= 5 && n.bytes().all(|b| b.is_ascii_digit());
        digits.then(|| n.parse::<u32>().ok()).flatten().filter(|&v| v <= DROP_PLACE_MAX_COORD)
    };
    let (x, y) = text.split_once(',')?;
    Some((coord(x)?, coord(y)?))
}

type DropScan = mpsc::Receiver<std::io::Result<Vec<DropEntry>>>;

/// Opening even the first directory can block on a Mac volume. Keep the guest's
/// control channel (including shutdown) free. The reader owns only a path and
/// its result. Stopping the VM or abandoning a copy never has to join it.
fn scan_staged(root: PathBuf) -> std::io::Result<DropScan> {
    let (tx, rx) = mpsc::channel();
    let service = std::thread::current();
    std::thread::Builder::new().name("bv-drop-scan".into()).spawn(move || {
        let mut entries = Vec::new();
        let result = walk_staged(&root, "", &mut entries).map(|()| entries);
        if tx.send(result).is_ok() {
            service.unpark();
        }
    })?;
    Ok(rx)
}

/// Folders before their contents, names sorted. Only regular files and folders count: a symlink,
/// a device or a name Windows would split at a backslash is skipped.
fn walk_staged(root: &Path, rel: &str, out: &mut Vec<DropEntry>) -> std::io::Result<()> {
    let mut names = Vec::new();
    for entry in std::fs::read_dir(root.join(rel))? {
        if let Ok(name) = entry?.file_name().into_string() {
            if !name.contains('\\') {
                names.push(name);
            }
        }
    }
    names.sort();
    for name in names {
        let host_rel = if rel.is_empty() {
            name
        } else {
            format!("{rel}/{name}")
        };
        let meta = std::fs::symlink_metadata(root.join(&host_rel))?;
        if meta.is_dir() {
            out.push(DropEntry {
                host_rel: host_rel.clone(),
                size: None,
            });
            walk_staged(root, &host_rel, out)?;
        } else if meta.is_file() {
            out.push(DropEntry {
                host_rel,
                size: Some(meta.len()),
            });
        }
    }
    Ok(())
}

/// The guest path (below the Desktop) for a host entry, inside its parent's final guest name.
fn guest_rel(folders: &HashMap<String, String>, host_rel: &str) -> String {
    match host_rel.rsplit_once('/') {
        Some((parent, leaf)) => {
            debug_assert!(folders.contains_key(parent), "folders precede their contents");
            let parent = folders.get(parent).map_or(parent, String::as_str);
            format!("{parent}\\{leaf}")
        }
        None => host_rel.to_string(),
    }
}

impl ActiveDrop {
    fn next_req(&mut self) -> Result<Option<DropReq>, &'static str> {
        if let Some(file) = self.file.as_mut() {
            if file.read < file.size {
                let len = (file.size - file.read).min(DROP_CHUNK_BYTES as u64) as usize;
                let mut bytes = vec![0; len];
                file.file.read_exact(&mut bytes).map_err(|_| "read-error")?;
                file.read += len as u64;
                file.chunks += 1;
                return Ok(Some(DropReq::Chunk {
                    seq: file.chunks - 1,
                    bytes,
                }));
            }
            return Ok(Some(DropReq::End {
                chunks: file.chunks,
            }));
        }
        let Some(entry) = self.entries.get(self.next) else {
            if self.open {
                let name = self.top.get(self.open_next).cloned();
                self.open_next += 1;
                return Ok(name.map(|name| DropReq::Open { name }));
            }
            // One DROPAT for all the items, once; its answer ends the drop.
            return Ok(match self.at {
                Some((x, y)) if self.placed.is_none() && !self.top.is_empty() => {
                    if self.top.len() > DROP_PLACE_MAX_ITEMS {
                        self.placed = Some("too-many".into());
                        None
                    } else {
                        self.placed = Some("asked".into());
                        Some(DropReq::Place { x, y, names: self.top.clone() })
                    }
                }
                _ => None,
            });
        };
        let rel = guest_rel(&self.folders, &entry.host_rel);
        Ok(Some(match entry.size {
            None => DropReq::Dir { rel },
            Some(size) => {
                let file = std::fs::File::open(self.root.join(&entry.host_rel))
                    .map_err(|_| "read-error")?;
                self.file = Some(DropFile {
                    file,
                    size,
                    read: 0,
                    chunks: 0,
                });
                DropReq::Beg { rel, size }
            }
        }))
    }
}

/// The done line's ` opened=<ok>/<asked>`;
/// ` placed=<what the window did>` for a drop at a point; ` name=<b64(final name)>` for a named one;
/// nothing for a plain drop.
fn opened_field(active: &ActiveDrop) -> String {
    if let Some(placed) = &active.placed {
        return format!(" placed={placed}");
    }
    if let Some(name) = active.top.first().filter(|_| active.name) {
        return format!(" name={}", base64_encode(name.as_bytes()));
    }
    if active.open { format!(" opened={}/{}", active.opened, active.top.len()) } else { String::new() }
}

enum DropReply {
    Ignored,
    Failed(String),
    Caps,
    Named(String),
    Chunk(u64),
    /// Bytes written, and the name the copy got when it is not DROPBEG's.
    End(u64, Option<String>),
    Aborted,
    /// OPENFILE's answer; a failed open never fails the copy.
    Opened(bool),
    /// DROPAT's answer, one word; a failed drop never fails the copy either.
    Placed(String),
}

/// A guest name (one path component) the next requests may build on.
fn guest_name(b64: &str) -> Option<String> {
    let name = String::from_utf8(base64_decode(b64).ok()?).ok()?;
    let ok = !name.is_empty() && name != "." && name != ".." && !name.contains(['\\', '/']);
    ok.then_some(name)
}

fn classify_drop_reply(req: &DropReq, line: &str) -> DropReply {
    let unknown_verb = parse_out_line(line).is_some_and(|(exit, _)| exit == 255);
    if let DropReq::Open { .. } = req {
        return match line {
            "OK OPENFILE" => DropReply::Opened(true),
            _ if unknown_verb || line.starts_with("ERR OPENFILE") => DropReply::Opened(false),
            _ => DropReply::Ignored,
        };
    }
    if let DropReq::Place { .. } = req {
        let word = |w: &str| matches!(w, "copy" | "move" | "link" | "none" | "desktop");
        return match line.strip_prefix("OK DROPAT ") {
            Some(effect) if word(effect) => DropReply::Placed(effect.into()),
            Some(_) => DropReply::Placed("none".into()),
            None if unknown_verb => DropReply::Placed("old-agent".into()),
            None if answers(line, "ERR DROPAT") => DropReply::Placed("failed".into()),
            None => DropReply::Ignored,
        };
    }
    if unknown_verb {
        return DropReply::Failed("agent-too-old".into());
    }
    let err = match req {
        DropReq::Caps => "ERR DROPCAPS",
        DropReq::Dir { .. } => "ERR DROPDIR",
        DropReq::Beg { .. } => "ERR DROPBEG",
        DropReq::Chunk { .. } => "ERR DROPCHUNK",
        DropReq::End { .. } => "ERR DROPEND",
        DropReq::Abort => "ERR DROPABORT",
        DropReq::Open { .. } | DropReq::Place { .. } => unreachable!("answered above"),
    };
    if let Some(rest) = line.strip_prefix(err) {
        if rest.is_empty() || rest.starts_with(' ') {
            let detail: String = rest.trim().chars().take(120).collect();
            return DropReply::Failed(format!("guest-error {detail}").trim_end().into());
        }
    }
    match req {
        DropReq::Caps if line.starts_with("BVDROP_CAPS ") => DropReply::Caps,
        DropReq::Dir { .. } | DropReq::Beg { .. } => {
            let ok = if matches!(req, DropReq::Dir { .. }) {
                "OK DROPDIR "
            } else {
                "OK DROPBEG "
            };
            match line.strip_prefix(ok) {
                Some(b64) => guest_name(b64).map_or_else(
                    || DropReply::Failed("guest-error bad-name".into()),
                    DropReply::Named,
                ),
                None => DropReply::Ignored,
            }
        }
        DropReq::Chunk { seq, bytes } if line == format!("OK DROPCHUNK {seq}") => {
            DropReply::Chunk(bytes.len() as u64)
        }
        DropReq::End { .. } => match line.strip_prefix("OK DROPEND ") {
            Some(rest) => {
                let (n, renamed) = match rest.split_once(' ') {
                    Some((n, b64)) => match guest_name(b64) {
                        Some(name) => (n, Some(name)),
                        None => return DropReply::Failed("guest-error bad-name".into()),
                    },
                    None => (rest, None),
                };
                n.parse().map_or(DropReply::Failed("guest-error".into()), |n| {
                    DropReply::End(n, renamed)
                })
            }
            None => DropReply::Ignored,
        },
        DropReq::Abort if line == "OK DROPABORT" => DropReply::Aborted,
        _ => DropReply::Ignored,
    }
}

impl AgentConsoleHarness {
    /// Queue the active drop's next wire step once the previous one has its reply.
    pub(super) fn enqueue_file_drop(&mut self, now: Instant) {
        if self.any_pending(is_drop_req) {
            return;
        }
        // A guest tools update restarts the agent: the next drop waits for it.
        let Some(active) = self.drops.active.as_mut() else {
            let Some(job) = self.drops.waiting.front() else { return };
            if !self.agent_update_holds_drop(job.open) {
                self.start_next_drop(now);
            }
            return;
        };
        if let Some(scan) = &active.scan {
            active.entries = match scan.try_recv() {
                Ok(Ok(entries)) => entries,
                // Allow the same three overdue beats as a drop on the wire.
                Err(mpsc::TryRecvError::Empty)
                    if now.duration_since(active.started) < SERVICE_OVERDUE_INTERVAL * 3 => return,
                _ => return self.fail_drop("staging-unreadable", now),
            };
            active.scan = None;
            active.files = active.entries.iter().filter(|e| e.size.is_some()).count() as u64;
            active.bytes = active.entries.iter().filter_map(|e| e.size).sum();
            println!(
                "BVAGENT DROP start {} files={} bytes={} t={}",
                active.id, active.files, active.bytes, now.duration_since(self.start).as_millis()
            );
        }
        match active.next_req() {
            Ok(Some(req)) => self.queue.push_back(ServiceReq::Drop(req)),
            Ok(None) => {
                self.finish_drop(now);
                self.enqueue_file_drop(now);
            }
            Err(reason) => self.fail_drop(reason, now),
        }
    }

    fn start_next_drop(&mut self, now: Instant) {
        if let Some(DropJob { id, staging: root, open, at, name }) = self.drops.waiting.pop_front() {
            self.queue.push_back(ServiceReq::Drop(DropReq::Caps));
            self.drops.active = Some(ActiveDrop {
                id,
                root,
                entries: Vec::new(),
                next: 0,
                files: 0,
                bytes: 0,
                done_files: 0,
                done_bytes: 0,
                folders: HashMap::new(),
                file: None,
                scan: None,
                started: now,
                last_progress: None,
                chunks: 0,
                chunk_wire: Duration::ZERO,
                open,
                at,
                placed: None,
                name,
                top: Vec::new(),
                open_next: 0,
                opened: 0,
            });
        }
    }

    fn finish_drop(&mut self, now: Instant) {
        let t = self.t_ms(now);
        let Some(active) = self.drops.active.take() else {
            return;
        };
        let chunk_us = active
            .chunk_wire
            .as_micros()
            .checked_div(u128::from(active.chunks))
            .unwrap_or(0);
        let opened = opened_field(&active);
        println!(
            "BVAGENT DROP done {} files={} bytes={} ms={} chunks={} chunk_avg_us={chunk_us}{opened} t={t}",
            active.id,
            active.done_files,
            active.done_bytes,
            now.duration_since(active.started).as_millis(),
            active.chunks
        );
    }

    /// End the active drop; none of its queued steps go out. A host-side failure once the file's
    /// DROPBEG has left also asks the guest to delete the file: an unanswered DROPBEG may still
    /// have created and opened it, and DROPABORT is harmless when it did not.
    pub(super) fn fail_drop(&mut self, reason: &str, now: Instant) {
        let t = self.t_ms(now);
        let Some(active) = self.drops.active.take() else {
            return;
        };
        println!(
            "BVAGENT DROP failed {} {reason} files={}/{} bytes={}/{} t={t}",
            active.id, active.done_files, active.files, active.done_bytes, active.bytes
        );
        // After an agent restart, a step queued behind another request would reach the new agent.
        self.queue.retain(|req| !is_drop_req(req));
        let host_side = matches!(reason, "read-error" | "stalled");
        if host_side && active.file.is_some() {
            self.queue.push_back(ServiceReq::Drop(DropReq::Abort));
        }
    }

    pub(super) fn handle_drop_reply(&mut self, line: &str, now: Instant) {
        let (reply, sent_at) = match self.in_flight.as_ref() {
            Some((ServiceReq::Drop(req), sent_at)) => (classify_drop_reply(req, line), *sent_at),
            _ => return,
        };
        if matches!(reply, DropReply::Ignored) {
            return;
        }
        self.complete_in_flight();
        let Some(active) = self.drops.active.as_mut() else {
            return;
        };
        match reply {
            DropReply::Ignored | DropReply::Aborted => {}
            DropReply::Failed(reason) => return self.fail_drop(&reason, now),
            DropReply::Caps => {
                let Ok(scan) = scan_staged(active.root.clone()) else {
                    return self.fail_drop("staging-unreadable", now);
                };
                active.started = now;
                active.scan = Some(scan);
                return;
            }
            DropReply::Opened(ok) => active.opened += usize::from(ok),
            DropReply::Placed(effect) => active.placed = Some(effect),
            DropReply::Named(name) => {
                let host_rel = active.entries[active.next].host_rel.clone();
                if (active.open || active.name || active.at.is_some()) && !host_rel.contains('/') {
                    active.top.push(name.clone());
                }
                // The file's chunks follow; only a folder's final name matters to later requests.
                if active.file.is_none() {
                    let guest = match host_rel.rsplit_once('/') {
                        Some((parent, _)) => {
                            let parent = active.folders.get(parent).map_or(parent, String::as_str);
                            format!("{parent}\\{name}")
                        }
                        None => name,
                    };
                    active.folders.insert(host_rel, guest);
                    active.next += 1;
                }
            }
            DropReply::Chunk(len) => {
                active.done_bytes += len;
                active.chunks += 1;
                active.chunk_wire += now.saturating_duration_since(sent_at);
            }
            DropReply::End(written, renamed) => {
                if active.file.as_ref().map(|file| file.size) != Some(written) {
                    return self.fail_drop("guest-error short", now);
                }
                // A top-level file's name went on `top` at its DROPBEG: the copy opens by the name it has.
                if let Some(name) = renamed {
                    let top_level = !active.entries[active.next].host_rel.contains('/');
                    if (active.open || active.name || active.at.is_some()) && top_level {
                        if let Some(last) = active.top.last_mut() {
                            *last = name;
                        }
                    }
                }
                active.file = None;
                active.done_files += 1;
                active.next += 1;
            }
        }
        let due = active
            .last_progress
            .is_none_or(|last| now.duration_since(last) >= DROP_PROGRESS_INTERVAL);
        if due {
            active.last_progress = Some(now);
            println!(
                "BVAGENT DROP progress {} files={}/{} bytes={}/{} t={}",
                active.id,
                active.done_files,
                active.files,
                active.done_bytes,
                active.bytes,
                now.duration_since(self.start).as_millis()
            );
        }
    }
}

pub(super) fn write_drop_wire_line(req: &DropReq, out: &mut String) {
    match req {
        DropReq::Caps => out.push_str("DROPCAPS"),
        DropReq::Dir { rel } => {
            out.push_str("DROPDIR ");
            base64_encode_into(rel.as_bytes(), out);
        }
        DropReq::Beg { rel, size } => {
            out.push_str("DROPBEG ");
            base64_encode_into(rel.as_bytes(), out);
            let _ = write!(out, " {size}");
        }
        DropReq::Chunk { seq, bytes } => {
            let _ = writeln!(out, "DROPCHUNK {seq} {}", bytes.len().div_ceil(3) * 4);
            base64_encode_into(bytes, out);
        }
        DropReq::End { chunks } => {
            let _ = write!(out, "DROPEND {chunks}");
        }
        DropReq::Abort => out.push_str("DROPABORT"),
        DropReq::Open { name } => {
            out.push_str("OPENFILE ");
            base64_encode_into(name.as_bytes(), out);
        }
        DropReq::Place { x, y, names } => {
            let _ = write!(out, "DROPAT {x} {y}");
            for name in names {
                out.push(' ');
                base64_encode_into(name.as_bytes(), out);
            }
        }
    }
    out.push('\n');
}

#[cfg(test)]
#[path = "file_drop_tests.rs"]
mod tests;
