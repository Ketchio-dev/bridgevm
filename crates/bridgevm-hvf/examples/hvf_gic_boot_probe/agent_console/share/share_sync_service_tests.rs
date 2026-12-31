//! Resident share sync against a real host directory and a modelled NTFS guest:
//! case-only renames, refused or truncating PUTs and a vanished share root must
//! not delete, overwrite or rewrite data, nor stop guest-to-host sync.

use super::*;
use crate::agent_console::agent_console_tests::tests::harness;
use std::os::unix::fs::MetadataExt;
#[path = "share_alias_tests.rs"]
mod alias_tests;
#[path = "share_get_cap_tests.rs"]
mod get_cap_tests;
#[path = "share_get_reply_identity_tests.rs"]
mod get_reply_identity;
#[path = "share_guest_names_service_tests.rs"]
mod guest_names_tests;
#[path = "share_guest_destination_identity_tests.rs"]
mod guest_destination_identity;
#[path = "share_root_identity_tests.rs"]
mod root_identity;
#[path = "share_host_snapshot_tests.rs"]
mod host_snapshot;
#[path = "share_listing_report_tests.rs"]
mod listing_report_tests;
#[path = "share_put_unconfirmed_tests.rs"]
mod put_unconfirmed_tests;
#[path = "share_unseen_tests.rs"]
mod unseen_tests;
#[path = "share_excluded_tests.rs"]
mod excluded_tests;
#[path = "share_write_refusal_tests.rs"]
mod write_refusal_tests;
#[path = "share_adopt_tests.rs"]
mod adopt_tests;
#[path = "share_host_watch_service_tests.rs"]
mod host_watch_tests;
#[path = "share_listing_pause_tests.rs"]
mod listing_pause_tests;
#[path = "share_listing_scale_tests.rs"]
mod listing_scale_tests;
#[path = "share_listing_same_tests.rs"]
mod listing_same_tests;
#[path = "share_idle_tests.rs"]
mod idle_tests;
#[path = "copy_folders_tests.rs"]
mod copy_folders_tests;

const ROOT: &str = "C:\\share";

/// Win32/NTFS as `bvagent.ps1` sees it under PowerShell 5.1: lookups ignore
/// case but keep the stored spelling, the last component loses trailing dots
/// and spaces, `<>:"|?*` and a bare device name such as `nul` are rejected,
/// code points are kept as given (no normalization), and a PUT lands whole or
/// not at all, keeping a file that is not the version it names as "(Windows copy)".
#[derive(Default)]
struct NtfsGuest {
    files: Vec<(String, Vec<u8>, u64)>,
    clock: u64,
    puts: Vec<String>,
    gets: Vec<String>,
    /// Names whose writes fail part-way (disk full, or a Windows app holds the file).
    failing: HashSet<String>,
    /// Names a Windows app holds without read sharing: GETRANGE fails.
    unreadable: HashSet<String>,
    /// An agent from before 2026-11-12: a PUT truncates the file and writes into it, and the
    /// version it names is ignored.
    old_agent: bool,
    stream: Option<(String, usize, Vec<u8>)>,
    stream_seen: Option<(usize, String)>,
    /// PUTDATA chunks received.
    data_chunks: usize,
    /// Modification times the host sent (ms), as the agent sets them; listed in .NET's form.
    stamps: std::collections::HashMap<String, u128>,
    stream_time: Option<u128>,
    /// LSR fails, as for a folder the agent cannot read.
    ls_error: bool,
    /// The share folder is not there yet (a fresh guest): LSR fails until a RUN or PUT makes it.
    root_missing: bool,
    /// Runs as a GET is served (its name): a Mac edit made while the guest's copy is fetched.
    on_get: Option<Box<dyn FnMut(&str)>>,
    /// Rows listed after the files: the other entries of a large folder, written out once.
    bulk: String,
    /// As an agent with LSSAME (asked with a gen): its last listing and that listing's gen, the
    /// gens made, and the LSSAME replies sent.
    last_listing: Option<(String, String)>,
    gens: u64,
    same_replies: usize,
}

impl NtfsGuest {
    fn rel(path: &str) -> String {
        let rel = path.strip_prefix(ROOT).unwrap_or(path).trim_start_matches('\\');
        rel.trim_end_matches(['.', ' ']).to_string()
    }
    fn find(&self, rel: &str) -> Option<usize> {
        let key = rel.trim_end_matches(['.', ' ']).to_uppercase();
        self.files.iter().position(|(name, _, _)| name.to_uppercase() == key)
    }
    fn write(&mut self, rel: &str, bytes: &[u8]) {
        self.clock += 1;
        self.stamps.remove(&rel.to_uppercase());
        match self.find(rel) {
            Some(i) => (self.files[i].1, self.files[i].2) = (bytes.to_vec(), self.clock),
            None => self.files.push((rel.to_string(), bytes.to_vec(), self.clock)),
        }
    }
    fn append(&mut self, rel: &str, bytes: &[u8]) {
        let mut data = self.content(rel).unwrap_or_default().to_vec();
        data.extend_from_slice(bytes);
        self.write(rel, &data);
    }
    /// The time LSR lists: the one the host sent, else the write counter.
    fn listed_time(&self, name: &str, clock: u64) -> String {
        match self.stamps.get(&name.to_uppercase()) {
            Some(&ms) => dotnet_time(ms),
            None => format!("m{clock}"),
        }
    }
    fn content(&self, rel: &str) -> Option<&[u8]> {
        self.find(rel).map(|i| self.files[i].1.as_slice())
    }
    fn landed(&self, rel: &str, bytes: &[u8]) -> usize {
        if self.failing.contains(rel) { bytes.len() / 2 } else { bytes.len() }
    }
    /// The size and listed time a PUT names: the guest copy the host last synced.
    fn seen<'a>(mut parts: impl Iterator<Item = &'a str>) -> Option<(usize, String)> {
        Some((parts.next()?.parse().ok()?, parts.next()?.to_string()))
    }
    /// As the agent before it replaces `rel`: a file there that is not `seen` keeps its bytes
    /// and time as "<stem> (Windows copy)<ext>", or the next free number.
    fn keep_unseen(&mut self, rel: &str, seen: Option<(usize, String)>) {
        let (Some(i), Some((size, stamp))) = (self.find(rel), seen) else { return };
        let (name, bytes, clock) = self.files[i].clone();
        if self.old_agent || (bytes.len() == size && self.listed_time(&name, clock) == stamp) {
            return;
        }
        let (stem, ext) = name.rsplit_once('.').map_or((name.as_str(), String::new()), |(s, e)| (s, format!(".{e}")));
        let label = |n: u32| if n == 1 { "Windows copy".to_string() } else { format!("Windows copy {n}") };
        let copy = (1..).map(|n| format!("{stem} ({}){ext}", label(n))).find(|c| self.find(c).is_none()).unwrap();
        if let Some(ms) = self.stamps.remove(&name.to_uppercase()) {
            self.stamps.insert(copy.to_uppercase(), ms);
        }
        self.files[i].0 = copy;
    }
    fn reply(&mut self, line: &str) -> Vec<String> {
        let line = line.trim_end();
        let (verb, arg) = line.split_once(' ').unwrap_or((line, ""));
        let text = |b64: &str| String::from_utf8(base64_decode(b64).unwrap()).unwrap();
        let b64 = |bytes: &[u8]| {
            let mut out = String::new();
            base64_encode_into(bytes, &mut out);
            out
        };
        match verb {
            "PING" => vec!["PONG".into()],
            "LSR" if self.ls_error => vec!["ERR LSR Access to the path is denied.".into()],
            "LSR" if self.root_missing => {
                vec!["ERR LSR Cannot find path 'C:\\share\\' because it does not exist.".into()]
            }
            // The folder create after a failed first listing (share_listing_reply.rs).
            "RUN" => {
                self.root_missing = false;
                vec!["OUT 0 ".into()]
            }
            "LSR" => {
                let keep = !self.old_agent && arg.ends_with(" keepcopy");
                let arg = arg.strip_suffix(" keepcopy").or_else(|| arg.strip_suffix(" notify")).unwrap_or(arg);
                let mut listing: String =
                    self.files.iter().map(|(n, b, m)| format!("{n}|{}|0|{}\n", b.len(), self.listed_time(n, *m))).collect();
                // As the agent: each folder is listed too.
                let mut folders = std::collections::BTreeSet::new();
                for (name, _, _) in &self.files {
                    for (i, _) in name.match_indices('\\') {
                        folders.insert(name[..i].to_string());
                    }
                }
                for folder in folders {
                    listing.push_str(&format!("{folder}|0|1|m0\n"));
                }
                listing.push_str(&self.bulk);
                let Some((_, gen)) = arg.split_once(' ') else {
                    return vec![format!("LSOK {}", b64(listing.as_bytes()))];
                };
                // As the agent: LSSAME while its last listing still holds, else that listing
                // with its gen.
                match self.last_listing.as_ref() {
                    Some((last, last_gen)) if *last == listing && last_gen == gen => {
                        self.same_replies += 1;
                        return vec![format!("LSSAME {gen}")];
                    }
                    Some((last, _)) if *last == listing => {}
                    _ => {
                        self.gens += 1;
                        self.last_listing = Some((listing, format!("{:032x}", self.gens)));
                    }
                }
                let (listing, gen) = self.last_listing.as_ref().unwrap();
                let support = if keep { " keepcopy" } else { "" };
                vec![format!("LSOK {} {gen}{support}", b64(listing.as_bytes()))]
            }
            "GETRANGE" => {
                let mut parts = arg.split(' ');
                let path = parts.next().unwrap();
                let (offset, want): (usize, usize) = (parts.next().unwrap().parse().unwrap(), parts.next().unwrap().parse().unwrap());
                let rel = Self::rel(&text(path));
                self.gets.push(rel.clone());
                if let Some(hook) = self.on_get.as_mut() {
                    hook(&rel);
                }
                if self.unreadable.contains(&rel) {
                    return vec!["ERR GETRANGE The process cannot access the file.".into()];
                }
                let Some(i) = self.find(&rel) else { return vec!["ERR GETRANGE Could not find file".into()] };
                let (name, bytes, clock) = &self.files[i];
                let part = &bytes[offset..bytes.len().min(offset + want)];
                let time = self.listed_time(name, *clock);
                if part.is_empty() {
                    return vec![format!("GETBEG {path} 0 0 {offset} {} {time}", bytes.len()), "GETEND 0".into()];
                }
                vec![
                    format!("GETBEG {path} {} 1 {offset} {} {time}", part.len(), bytes.len()),
                    format!("GETCHUNK 0 {}", b64(part)),
                    "GETEND 1".into(),
                ]
            }
            "PUT" => {
                // As the agent: by position, the Mac time and the version seen after the data.
                let mut parts = arg.split(' ');
                let (path, data) = (parts.next().unwrap(), parts.next().unwrap_or(""));
                let rel = Self::rel(&text(path));
                self.puts.push(rel.clone());
                self.root_missing = false;
                if rel.contains(['<', '>', ':', '"', '|', '?', '*']) {
                    return vec!["ERR PUT Illegal characters in path.".into()];
                }
                if ["CON", "PRN", "AUX", "NUL"].contains(&rel.rsplit('\\').next().unwrap().to_uppercase().as_str()) {
                    return vec!["ERR PUT FileStream was asked to open a device that was not a file.".into()];
                }
                let bytes = base64_decode(data).unwrap();
                let ms = parts.next().and_then(|t| t.parse().ok());
                if self.failing.contains(&rel) {
                    if self.old_agent {
                        self.write(&rel, &bytes[..self.landed(&rel, &bytes)]);
                    }
                    return vec!["ERR PUT There is not enough space on the disk.".into()];
                }
                self.keep_unseen(&rel, Self::seen(parts));
                self.write(&rel, &bytes);
                if let Some(ms) = ms {
                    self.stamps.insert(rel.to_uppercase(), ms);
                }
                vec![format!("PUTOK {path} {}", bytes.len())]
            }
            "PUTBEG" => {
                let mut parts = arg.split(' ');
                let rel = Self::rel(&text(parts.next().unwrap()));
                self.puts.push(rel.clone());
                self.root_missing = false;
                if self.old_agent {
                    self.write(&rel, &[]);
                }
                self.stream = Some((rel, parts.next().unwrap().parse().unwrap(), Vec::new()));
                self.stream_time = parts.nth(1).and_then(|t| t.parse().ok());
                self.stream_seen = Self::seen(parts);
                vec!["OK PUTBEG".into()]
            }
            // As the agent: the header names the payload length, the payload is its own line.
            "PUTDATA" => {
                let (header, payload) = arg.split_once('\n').unwrap();
                let (seq, chars) = header.split_once(' ').unwrap();
                assert_eq!(payload.len(), chars.parse::<usize>().unwrap(), "PUTDATA {header}");
                self.data_chunks += 1;
                self.reply(&format!("PUTCHUNK {seq} {payload}"))
            }
            "PUTCHUNK" => {
                let (seq, data) = arg.split_once(' ').unwrap();
                let (rel, total, mut staged) = self.stream.take().unwrap();
                let bytes = base64_decode(data).unwrap();
                let landed = &bytes[..self.landed(&rel, &bytes)];
                if self.old_agent {
                    self.append(&rel, landed);
                }
                staged.extend_from_slice(landed);
                self.stream = Some((rel, total, staged));
                vec![format!("OK PUTCHUNK {seq}")]
            }
            "PUTEND" => match self.stream.take().unwrap() {
                (_, total, staged) if staged.len() != total => vec!["ERR PUTEND short".into()],
                (rel, _, staged) => {
                    if !self.old_agent {
                        let seen = self.stream_seen.take();
                        self.keep_unseen(&rel, seen);
                        self.write(&rel, &staged);
                    }
                    if let Some(ms) = self.stream_time.take() {
                        self.stamps.insert(rel.to_uppercase(), ms);
                    }
                    vec![format!("PUTOK {} {}", b64(format!("{ROOT}\\{rel}").as_bytes()), staged.len())]
                }
            },
            "DEL" => {
                let mut parts = arg.split(' ');
                let rel = Self::rel(&text(parts.next().unwrap()));
                let Some(i) = self.find(&rel) else { return vec!["OK DEL absent".into()] };
                if let Some((size, stamp)) = Self::seen(parts) {
                    let (name, bytes, clock) = &self.files[i];
                    if bytes.len() != size || self.listed_time(name, *clock) != stamp {
                        return vec!["OK DEL changed".into()];
                    }
                }
                self.files.remove(i);
                vec!["OK DEL".into()]
            }
            other => panic!("unexpected guest request {other}"),
        }
    }
}

fn dotnet_time(ms: u128) -> String {
    share_sync::share_mtime::put_mtime(ms).unwrap()
}

struct Rig {
    h: AgentConsoleHarness,
    guest: NtfsGuest,
    now: Instant,
    dir: PathBuf,
}

impl Rig {
    fn new(label: &str) -> Self {
        let dir = std::env::temp_dir().join(format!("bvagent-winname-{label}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let mut h = harness();
        h.state = AgentConsoleState::Service;
        h.share = Some(ShareState::new(
            ShareSync::new(512),
            dir.clone(),
            ROOT.into(),
            Duration::from_millis(500),
        ));
        Self { h, guest: NtfsGuest::default(), now: Instant::now(), dir }
    }
    /// Service ticks with each request answered at once. Chunked PUT steps
    /// are written by the reply handler and forwarded like `service_pump`.
    fn run(&mut self, ticks: usize) {
        for _ in 0..ticks {
            // The state thread's mark writes land between ticks (unless a test holds them).
            if let Some(file) = self.h.share.as_ref().and_then(|share| share.sync_file.as_ref()) {
                file.wait_marks();
            }
            self.now += Duration::from_secs(1);
            self.h.service_enqueue(self.now);
            let Some(req) = self.h.queue.pop_front() else { continue };
            let Some(mut line) = self.h.service_req_line(&req, self.now).map(str::to_owned) else {
                continue;
            };
            self.h.last_send = Some(self.now);
            self.h.in_flight = Some((req, self.now));
            loop {
                self.h.service_line_scratch.clear();
                for reply in self.guest.reply(&line) {
                    self.h.handle_service_reply(&reply, None, None, self.now);
                }
                if self.h.in_flight.is_none() || self.h.service_line_scratch.is_empty() {
                    break;
                }
                line = self.h.service_line_scratch.clone();
            }
            assert!(self.h.in_flight.is_none(), "unanswered {line}");
        }
    }
    fn host(&self, name: &str) -> Option<Vec<u8>> {
        std::fs::read(self.dir.join(name)).ok()
    }
    fn host_names(&self) -> Vec<String> {
        let entries = std::fs::read_dir(&self.dir).unwrap();
        let mut names: Vec<String> =
            entries.map(|e| e.unwrap().file_name().to_string_lossy().into_owned()).collect();
        names.sort();
        names
    }
    fn inode(&self, name: &str) -> u64 {
        std::fs::metadata(self.dir.join(name)).unwrap().ino()
    }
    /// No further PUT, GET, delete or host change once both sides agree.
    fn assert_settled(&mut self) {
        let (puts, gets) = (self.guest.puts.len(), self.guest.gets.len());
        let (files, host) = (self.guest.files.len(), self.host_names());
        self.run(12);
        assert_eq!(self.guest.puts.len(), puts, "{:?}", self.guest.puts);
        assert_eq!(self.guest.gets.len(), gets, "{:?}", self.guest.gets);
        assert_eq!(self.guest.files.len(), files);
        assert_eq!(self.host_names(), host);
    }
    fn synced(label: &str, name: &str, bytes: &[u8]) -> Self {
        let mut rig = Self::new(label);
        std::fs::write(rig.dir.join(name), bytes).unwrap();
        rig.run(12);
        assert_eq!(rig.guest.content(name), Some(bytes));
        rig
    }
}

impl Drop for Rig {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

#[test]
fn copying_to_windows_leaves_mac_files_alone_and_keeps_both_edits_in_windows() {
    let mut rig = Rig::new("mac-to-windows");
    rig.h.share.as_mut().unwrap().engine = ShareSync::to_windows(512, false).into();
    let old = ".bridgevm-sync-2147483647-1";
    for name in ["doc.txt", "removed.txt", "keep.txt", old] {
        std::fs::write(rig.dir.join(name), b"original").unwrap();
    }
    rig.guest.write("only.txt", b"private");
    rig.run(12);
    assert_eq!(rig.host("only.txt"), None);
    assert_eq!(rig.host(old).as_deref(), Some(&b"original"[..]));
    assert_eq!(rig.guest.content("doc.txt"), Some(&b"original"[..]));
    rig.guest.write("doc.txt", b"Windows edit");
    rig.guest.files.retain(|(name, _, _)| name != "removed.txt");
    std::fs::remove_file(rig.dir.join("keep.txt")).unwrap();
    rig.run(10);
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"original"[..]));
    assert_eq!(rig.host("removed.txt").as_deref(), Some(&b"original"[..]));
    assert_eq!(rig.guest.content("keep.txt"), Some(&b"original"[..]));
    std::fs::write(rig.dir.join("doc.txt"), b"Mac edit two").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("doc.txt"), Some(&b"Mac edit two"[..]));
    assert_eq!(rig.guest.content("doc (Windows copy).txt"), Some(&b"Windows edit"[..]));
    assert!(rig.guest.gets.is_empty());
    rig.assert_settled();
}

#[test]
fn copying_to_windows_waits_for_tools_that_can_save_a_conflicting_file() {
    let mut rig = Rig::new("mac-to-windows-upgrade");
    rig.h.share.as_mut().unwrap().engine = ShareSync::to_windows(512, false).into();
    rig.guest.old_agent = true;
    rig.guest.write("a.txt", b"unsent");
    std::fs::write(rig.dir.join("a.txt"), b"Mac original").unwrap();
    rig.run(8);
    assert!(rig.guest.puts.is_empty());
    assert!(rig.guest.gets.is_empty());
    rig.guest.old_agent = false;
    rig.h.resync_after_agent_restart("Windows", rig.now);
    rig.run(8);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"Mac original"[..]));
    assert_eq!(rig.guest.content("a (Windows copy).txt"), Some(&b"unsent"[..]));
    rig.assert_settled();
}

#[test]
fn same_size_guest_edit_before_first_post_put_listing_is_fetched() {
    let mut rig = edited_before_post_put_listing("post-put-edit");
    rig.run(24);
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"edit"[..]));
    rig.assert_settled();
}

/// The guest saves before the first listing after PUTOK. A second Mac save or
/// a deletion can go out before that listing, too.
fn edited_before_post_put_listing(label: &str) -> Rig {
    let mut rig = Rig::new(label);
    // The host scan gets the next turn (the listing is not overdue).
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(3);
    std::fs::write(rig.dir.join("a.txt"), b"host").unwrap();
    for _ in 0..24 {
        rig.run(1);
        if !rig.guest.puts.is_empty() { break; }
    }
    assert_eq!(rig.guest.content("a.txt"), Some(&b"host"[..]));
    rig.guest.write("a.txt", b"edit");
    rig
}

#[test]
fn second_mac_save_before_post_put_listing_keeps_the_windows_edit() {
    let mut rig = edited_before_post_put_listing("post-put-save");
    std::fs::write(rig.dir.join("a.txt"), b"second save").unwrap();
    rig.run(16);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"second save"[..]));
    assert_eq!(rig.host("a (Windows copy).txt").as_deref(), Some(&b"edit"[..]));
    rig.assert_settled();
}

#[test]
fn mac_delete_before_post_put_listing_keeps_the_windows_edit() {
    let mut rig = edited_before_post_put_listing("post-put-delete");
    std::fs::remove_file(rig.dir.join("a.txt")).unwrap();
    rig.run(16);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"edit"[..]));
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"edit"[..]));
    rig.assert_settled();
}

#[test]
fn dropped_fetch_guards_are_pruned_after_error_skip_and_restart() {
    let mut rig = Rig::new("fetch-guard-lifetime");
    let name = "doc.txt".to_string();
    rig.h.share.as_mut().unwrap().fetch_mac.insert(name.clone(), None);
    rig.h.queue.push_back(ServiceReq::ShareGet { name: name.clone() });
    rig.h.prune_fetch_guards();
    assert_eq!(rig.h.share.as_ref().unwrap().fetch_mac.len(), 1);
    rig.h.queue.clear(); // a skipped/dropped queued request
    rig.h.prune_fetch_guards();
    assert!(rig.h.share.as_ref().unwrap().fetch_mac.is_empty());
    rig.h.share.as_mut().unwrap().fetch_mac.insert(name.clone(), None);
    rig.h.in_flight = Some((ServiceReq::ShareGet { name: name.clone() }, rig.now));
    rig.h.handle_service_reply("ERR GET missing", None, None, rig.now);
    assert!(rig.h.share.as_ref().unwrap().fetch_mac.is_empty());
    rig.h.share.as_mut().unwrap().fetch_mac.insert(name.clone(), None);
    rig.h.in_flight = Some((ServiceReq::ShareGet { name }, rig.now));
    rig.h.resync_after_agent_restart("GUEST v3-share2", rig.now);
    assert!(rig.h.share.as_ref().unwrap().fetch_mac.is_empty());
    rig.h.share = None; // session end owns and drops the entire map
}

#[test]
fn refused_stale_guest_delete_fetches_the_edit_instead_of_retrying_delete() {
    let mut rig = Rig::synced("delete-guest-save", "doc.txt", b"original");
    rig.h.note_agent_ready("GUEST v3-share2 delcheck", rig.now);
    std::fs::remove_file(rig.dir.join("doc.txt")).unwrap();
    rig.guest.write("doc.txt", b"new guest save");
    let req = ServiceReq::ShareDel { name: "doc.txt".into(), direction: ShareDelDirection::HostToGuest };
    let wire = rig.h.service_req_line(&req, rig.now).unwrap().to_string();
    assert!(wire.contains(" 8 "), "expected size/time were not carried: {wire}");
    rig.h.in_flight = Some((req, rig.now));
    rig.h.handle_service_reply("OK DEL changed", None, None, rig.now);
    rig.run(16);
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"new guest save"[..]));
    assert_eq!(rig.guest.content("doc.txt"), Some(&b"new guest save"[..]));
    assert_eq!(rig.host_names(), ["doc.txt"]);
    assert_eq!(rig.guest.files.len(), 1);
    rig.assert_settled();
}

#[test]
fn mac_recreation_during_a_refused_guest_delete_keeps_both_saves() {
    let mut rig = Rig::synced("delete-recreate", "doc.txt", b"original");
    rig.h.note_agent_ready("GUEST v3-share2 delcheck", rig.now);
    // Leave time for the next host scan before the guest listing is overdue.
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(2);
    let path = rig.dir.join("doc.txt");
    std::fs::remove_file(&path).unwrap();
    rig.now += Duration::from_secs(2);
    rig.h.service_enqueue(rig.now);
    let req = rig.h.queue.pop_front().unwrap();
    let wire = rig.h.service_req_line(&req, rig.now).unwrap().to_owned();
    assert!(wire.starts_with("DEL "), "{wire}");
    rig.h.last_send = Some(rig.now);
    rig.h.in_flight = Some((req, rig.now));
    rig.guest.write("doc.txt", b"Windows edit");
    let replies = rig.guest.reply(&wire);
    assert_eq!(replies, ["OK DEL changed"]);
    std::fs::write(&path, b"Mac recreation").unwrap();
    rig.h.handle_service_reply(&replies[0], None, None, rig.now);

    let check = |rig: &mut Rig, mac: &[u8]| {
        rig.run(24);
        for (name, bytes) in [("doc.txt", mac), ("doc (Windows copy).txt", b"Windows edit")] {
            assert_eq!(rig.guest.content(name), Some(bytes), "{name} in Windows");
            assert_eq!(rig.host(name).as_deref(), Some(bytes), "{name} on the Mac");
        }
        assert_eq!(rig.guest.files.len(), 2);
        assert_eq!(rig.host_names().len(), 2);
        rig.assert_settled();
    };
    check(&mut rig, b"Mac recreation");
    std::fs::write(&path, b"next Mac save").unwrap();
    check(&mut rig, b"next Mac save");
}

#[test]
fn unstamped_host_record_keeps_legacy_delete_behavior() {
    let mut rig = Rig::new("delete-unstamped-host");
    std::fs::write(rig.dir.join("doc.txt"), b"original").unwrap();
    let engine = &mut rig.h.share.as_mut().unwrap().engine;
    engine.on_guest_file("doc.txt".into(), b"original".to_vec(), None);
    // Successful publication without a readable destination mtime is valid.
    engine.on_host_write_succeeded("doc.txt", None);
    assert!(engine.synced_host_version("doc.txt").is_none());
    assert!(engine.on_guest_listing_normalized(Vec::new()).iter().any(|a| matches!(a, SyncAction::DeleteHost { .. })));
    rig.h.handle_share_delete("doc.txt", ShareDelDirection::GuestToHost, rig.now);
    assert!(rig.host("doc.txt").is_none(), "unknown stamp must not silently suppress a planned delete");
}

#[test]
fn unstamped_guest_record_sends_legacy_delete_even_with_delcheck() {
    let mut rig = Rig::new("delete-unstamped-guest");
    rig.h.note_agent_ready("GUEST v3-share2 delcheck", rig.now);
    let engine = &mut rig.h.share.as_mut().unwrap().engine;
    // An acknowledged push has no guest stamp until its first matching listing.
    engine.on_put_ok("doc.txt".into(), 8, share_sync::fnv1a64(b"original"));
    assert!(engine.synced_guest_stat("doc.txt").is_none());
    assert!(engine.on_host_scan_normalized(Vec::new()).iter().any(|a| matches!(a, SyncAction::DeleteGuest { .. })));
    let req = ServiceReq::ShareDel { name: "doc.txt".into(), direction: ShareDelDirection::HostToGuest };
    let wire = rig.h.service_req_line(&req, rig.now).expect("unknown stamp must still send a delete").to_owned();
    assert_eq!(wire.split_whitespace().count(), 2, "fallback must be the legacy DEL path");
    rig.guest.write("doc.txt", b"original");
    assert_eq!(rig.guest.reply(&wire), ["OK DEL"]);
    rig.h.in_flight = Some((req, rig.now));
    rig.h.handle_service_reply("OK DEL", None, None, rig.now);
    assert!(rig.guest.content("doc.txt").is_none());
    assert!(!rig.h.share.as_ref().unwrap().engine.has_synced());
}

#[test]
fn queued_guest_delete_preserves_a_newer_mac_save() {
    let mut rig = Rig::synced("delete-mac-save", "doc.txt", b"original");
    // Guest disappearance was planned while the Mac still held the synced version.
    rig.guest.files.clear();
    let share = rig.h.share.as_mut().unwrap();
    assert!(share.engine.synced_host_version("doc.txt").is_some());
    assert!(share.engine.on_guest_listing_normalized(Vec::new()).iter().any(|a| matches!(a, SyncAction::DeleteHost { .. })));
    save_with_same_stamp(&rig.dir.join("doc.txt"));
    rig.h.handle_share_delete("doc.txt", ShareDelDirection::GuestToHost, rig.now);
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"Mac edit"[..]));
    rig.run(16);
    assert_eq!(rig.guest.content("doc.txt"), Some(&b"Mac edit"[..]));
}

#[test]
fn unchanged_mac_contents_allow_windows_replacement_and_deletion() {
    // Exercise the last partial buffer as well as a full one.
    let mut rig = Rig::synced("unchanged-mac", "doc.txt", &vec![b'a'; 32 * 1024 + 1]);
    rig.guest.write("doc.txt", b"Windows edit");
    rig.run(16);
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"Windows edit"[..]));
    assert_eq!(rig.host_names(), ["doc.txt"]);
    rig.guest.files.clear();
    rig.run(16);
    assert!(rig.host_names().is_empty());
    rig.assert_settled();
}

#[test]
fn ordinary_fetch_preserves_mac_save_and_guest_conflict() {
    let mut rig = Rig::synced("fetch-mac-save", "doc.txt", b"original");
    std::fs::write(rig.dir.join("doc (Windows copy).txt"), b"existing copy").unwrap();
    rig.guest.write("doc.txt", b"guest edit");
    let path = rig.dir.join("doc.txt");
    rig.guest.on_get = Some(Box::new(move |_| { std::fs::write(&path, b"newer Mac save").unwrap(); }));
    rig.run(12);
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"newer Mac save"[..]));
    assert_eq!(rig.host("doc (Windows copy).txt").as_deref(), Some(&b"existing copy"[..]));
    assert_eq!(rig.host("doc (Windows copy 2).txt").as_deref(), Some(&b"guest edit"[..]));
    rig.guest.on_get = None;
    rig.run(16);
    assert_eq!(rig.guest.content("doc (Windows copy 2).txt"), Some(&b"guest edit"[..]));
    assert!(!rig.guest.gets.iter().any(|n| n.contains("Windows copy")), "our pushed conflict must not be fetched back");
    rig.assert_settled();
    assert!(rig.h.share.as_ref().unwrap().fetch_mac.is_empty());
}

// Reproduce two same-length saves in one filesystem clock tick without relying on test timing.
fn save_with_same_stamp(path: &std::path::Path) {
    let before = std::fs::metadata(path).unwrap();
    std::fs::write(path, b"Mac edit").unwrap();
    let file = std::fs::File::options().write(true).open(path).unwrap();
    file.set_modified(before.modified().unwrap()).unwrap();
    let after = file.metadata().unwrap();
    assert_eq!(after.len(), before.len());
    assert_eq!(after.modified().unwrap(), before.modified().unwrap());
}

#[test]
fn a_new_mac_copy_does_not_replace_a_windows_save_at_its_name() {
    // A GET conflicted with a Mac save, so the first Windows edit is now
    // beside the Mac original. The guest also uses that name before its PUT.
    let mut rig = Rig::synced("copy-collision", "doc.txt", b"original");
    let path = rig.dir.join("doc.txt");
    rig.guest.write("doc.txt", b"first Windows edit");
    rig.guest.on_get = Some(Box::new(move |_| save_with_same_stamp(&path)));
    let copy = "doc (Windows copy).txt";
    for _ in 0..8 {
        rig.run(1);
        if rig.host(copy).is_some() { break; }
    }
    rig.guest.on_get = None;
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"Mac edit"[..]));
    assert_eq!(rig.host(copy).as_deref(), Some(&b"first Windows edit"[..]));
    rig.guest.write(copy, b"unlisted Windows save");
    // A Windows app holds it through another listing; the retry must still be guarded.
    rig.guest.failing.insert(copy.into());
    rig.run(8);
    assert!(rig.guest.puts.iter().any(|name| name == copy));
    rig.guest.failing.clear();
    rig.run(24);
    assert_eq!(rig.guest.content("doc.txt"), Some(&b"Mac edit"[..]));
    assert_eq!(rig.guest.content(copy), Some(&b"first Windows edit"[..]));
    let saved = "doc (Windows copy) (Windows copy).txt";
    assert_eq!(rig.host(saved).as_deref(), Some(&b"unlisted Windows save"[..]));
    assert_eq!(rig.guest.content(saved), Some(&b"unlisted Windows save"[..]));
    rig.assert_settled();
}

#[test]
fn retry_after_a_full_drive_preserves_a_mac_save_during_an_ordinary_fetch() {
    use crate::agent_console::share::host_destination::{CONFLICT_COPY_FAULT, LINK_FAULT, TEMPORARY_FAULT};
    for stage_failed in [false, true] {
        let mut rig = Rig::synced("fetch-mac-retry", "doc.txt", b"original");
        rig.guest.write("doc.txt", b"Windows edit");
        let path = rig.dir.join("doc.txt");
        rig.guest.on_get = Some(Box::new(move |_| save_with_same_stamp(&path)));
        if stage_failed {
            TEMPORARY_FAULT.with(|fault| fault.set(Some(libc::ENOSPC)));
        } else {
            LINK_FAULT.with(|fault| fault.set(Some(libc::ENOTSUP)));
            CONFLICT_COPY_FAULT.with(|fault| fault.set(Some(libc::ENOSPC)));
        }
        rig.run(8);
        TEMPORARY_FAULT.with(|fault| fault.set(None));
        LINK_FAULT.with(|fault| fault.set(None));
        CONFLICT_COPY_FAULT.with(|fault| fault.set(None));
        rig.guest.on_get = None;
        assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"Mac edit"[..]));
        assert_eq!(rig.guest.content("doc.txt"), Some(&b"Windows edit"[..]));
        assert_eq!(rig.host_names(), ["doc.txt"]);
        rig.run(24);
        assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"Mac edit"[..]));
        assert_eq!(rig.guest.content("doc.txt"), Some(&b"Mac edit"[..]));
        assert_eq!(rig.host("doc (Windows copy).txt").as_deref(), Some(&b"Windows edit"[..]));
        assert_eq!(rig.guest.content("doc (Windows copy).txt"), Some(&b"Windows edit"[..]));
        assert!(rig.h.share.as_ref().unwrap().fetch_mac.is_empty());
        rig.assert_settled();
    }
}

#[test]
fn host_case_only_rename_keeps_both_copies_and_never_rewrites_the_host() {
    let mut rig = Rig::synced("host-case", "report.txt", b"DATA");
    let gets = rig.guest.gets.len();
    std::fs::rename(rig.dir.join("report.txt"), rig.dir.join("Report.txt")).unwrap();
    rig.run(24);
    assert_eq!(rig.host_names(), ["Report.txt"]);
    assert_eq!(rig.host("Report.txt").as_deref(), Some(&b"DATA"[..]));
    assert_eq!(rig.guest.files[0].0, "report.txt");
    assert_eq!(rig.guest.content("report.txt"), Some(&b"DATA"[..]));
    // A later host edit reaches the guest's stored spelling without a GET
    // back, so the host file is never replaced (same inode).
    std::fs::write(rig.dir.join("Report.txt"), b"host edit").unwrap();
    let inode = rig.inode("Report.txt");
    rig.run(24);
    assert_eq!(rig.guest.content("report.txt"), Some(&b"host edit"[..]));
    assert_eq!(rig.guest.gets.len(), gets, "{:?}", rig.guest.gets);
    assert_eq!(rig.inode("Report.txt"), inode);
    assert_eq!(rig.host_names(), ["Report.txt"]);
    rig.guest.write("report.txt", b"guest edit");
    rig.run(24);
    assert_eq!(rig.host("Report.txt").as_deref(), Some(&b"guest edit"[..]));
    assert_eq!(rig.host_names(), ["Report.txt"]);
    rig.assert_settled();
}

#[test]
fn guest_case_only_rename_keeps_both_copies_and_never_rewrites_the_host() {
    let mut rig = Rig::synced("guest-case", "report.txt", b"DATA");
    let gets = rig.guest.gets.len();
    rig.guest.files[0].0 = "Report.txt".into(); // NTFS rename keeps LastWriteTime
    rig.run(24);
    assert_eq!(rig.guest.gets.len(), gets, "{:?}", rig.guest.gets);
    assert_eq!(rig.host_names(), ["report.txt"]);
    assert_eq!(rig.host("report.txt").as_deref(), Some(&b"DATA"[..]));
    assert_eq!(rig.guest.content("Report.txt"), Some(&b"DATA"[..]));
    std::fs::write(rig.dir.join("report.txt"), b"host edit").unwrap();
    let inode = rig.inode("report.txt");
    rig.run(24);
    assert_eq!(rig.guest.content("Report.txt"), Some(&b"host edit"[..]));
    assert_eq!(rig.guest.gets.len(), gets, "{:?}", rig.guest.gets);
    assert_eq!(rig.inode("report.txt"), inode);
    rig.guest.write("Report.txt", b"guest edit");
    rig.run(24);
    assert_eq!(rig.host("report.txt").as_deref(), Some(&b"guest edit"[..]));
    assert_eq!(rig.host_names(), ["report.txt"]);
    rig.assert_settled();
}

#[test]
fn lone_trailing_dot_name_is_never_deleted_or_duplicated() {
    let mut rig = Rig::synced("lone-dot", "foo.", b"BB");
    rig.run(24);
    assert_eq!(rig.host_names(), ["foo."]);
    assert_eq!(rig.guest.files[0].0, "foo");
    std::fs::write(rig.dir.join("foo."), b"host").unwrap();
    rig.run(24);
    assert_eq!(rig.guest.content("foo"), Some(&b"host"[..]));
    rig.guest.write("foo", b"guest");
    rig.run(24);
    assert_eq!(rig.host("foo.").as_deref(), Some(&b"guest"[..]));
    assert_eq!(rig.host_names(), ["foo."]);
    rig.assert_settled();
    // Deleting the guest's file is deleting this one file.
    rig.guest.files.clear();
    rig.run(24);
    assert!(rig.host_names().is_empty());
}

#[test]
fn a_mac_file_that_keeps_changing_does_not_stop_windows_files_arriving() {
    let mut rig = Rig::synced("busy-mac", "log.txt", b"line 0\n");
    rig.guest.write("from-windows.txt", b"saved in Windows");
    // A Mac program appending to its log every second, as long as the test runs.
    for i in 1..=30 {
        std::fs::write(rig.dir.join("log.txt"), format!("line {i}\n").repeat(i)).unwrap();
        rig.run(1);
    }
    assert_eq!(rig.host("from-windows.txt").as_deref(), Some(&b"saved in Windows"[..]));
}

#[test]
fn rejected_put_is_retried_ever_less_often_and_guest_listing_continues() {
    // The agent's message does not say whether a refusal lasts: even a name Windows never
    // takes is retried, each wait twice the last, up to five minutes.
    let mut rig = Rig::new("rejected");
    std::fs::write(rig.dir.join("nul"), b"q1").unwrap();
    rig.run(12);
    rig.guest.write("new.txt", b"from guest");
    rig.run(12);
    assert_eq!(rig.host("new.txt").as_deref(), Some(&b"from guest"[..]));
    let rejected = |rig: &Rig| rig.guest.puts.iter().filter(|p| p.as_str() == "nul").count();
    let first = rejected(&rig);
    assert!((2..=4).contains(&first), "retried, not every tick: {:?}", rig.guest.puts);
    // A Mac change is sent at once.
    std::fs::write(rig.dir.join("nul"), b"q2 changed").unwrap();
    rig.run(2);
    assert_eq!(rejected(&rig), first + 1, "{:?}", rig.guest.puts);
    // Waits of 5, 10, 20, 40, 80 and 160 s (the next one 300 s): six retries in ten minutes.
    rig.run(600);
    assert_eq!(rejected(&rig), first + 7, "{:?}", rig.guest.puts);
    assert!(rig.guest.gets.iter().all(|name| name != "nul"), "{:?}", rig.guest.gets);
}

#[test]
fn refused_put_is_sent_again_after_its_wait_and_syncs_both_ways_again() {
    // A Windows app held the file, or the guest disk was full; the Mac file does not change.
    let mut rig = Rig::synced("refused-retry", "doc.txt", b"old");
    std::fs::write(rig.dir.join("doc.txt"), b"new from the mac").unwrap();
    rig.guest.failing.insert("doc.txt".into());
    for _ in 0..24 {
        if rig.guest.puts.len() == 2 {
            break;
        }
        rig.run(1);
    }
    assert_eq!(rig.guest.puts.len(), 2, "{:?}", rig.guest.puts);
    rig.guest.failing.clear();
    rig.run(3);
    assert_eq!(rig.guest.puts.len(), 2, "not before its wait: {:?}", rig.guest.puts);
    rig.run(6);
    assert_eq!(rig.guest.content("doc.txt"), Some(&b"new from the mac"[..]));
    assert_eq!(rig.guest.puts.len(), 3, "{:?}", rig.guest.puts);
    rig.assert_settled();
    // Confirmed, the file is no longer held: a Windows edit reaches the Mac.
    rig.guest.write("doc.txt", b"edited in windows");
    rig.run(12);
    assert_eq!(rig.host("doc.txt").as_deref(), Some(&b"edited in windows"[..]));
    assert_eq!(rig.guest.gets, ["doc.txt"]);
    rig.assert_settled();
}

#[test]
fn a_windows_save_the_mac_has_not_seen_is_kept_as_a_windows_copy() {
    // Word holds report.docx, so the Mac save is refused; Word saves again, then closes it.
    let mut rig = Rig::synced("unseen-save", "report.docx", b"synced");
    std::fs::write(rig.dir.join("report.docx"), b"mac save").unwrap();
    rig.guest.failing.insert("report.docx".into());
    for _ in 0..24 {
        if rig.guest.puts.len() == 2 {
            break;
        }
        rig.run(1);
    }
    assert_eq!(rig.guest.puts.len(), 2, "{:?}", rig.guest.puts);
    rig.guest.write("report.docx", b"windows save");
    rig.guest.failing.clear();
    rig.run(24);
    assert_eq!(rig.guest.content("report.docx"), Some(&b"mac save"[..]));
    assert_eq!(rig.host("report.docx").as_deref(), Some(&b"mac save"[..]));
    assert_eq!(rig.host("report (Windows copy).docx").as_deref(), Some(&b"windows save"[..]));
    rig.assert_settled();
}

#[test]
fn a_windows_file_that_could_not_be_copied_is_kept_beside_a_mac_file_at_its_name() {
    // Made before the first listing, or later.
    for first_listing in [true, false] {
        let mut rig = Rig::new(&format!("unfetched-{first_listing}"));
        if !first_listing {
            rig.run(8);
        }
        rig.guest.write("deck.txt", b"only in Windows");
        rig.guest.unreadable.insert("deck.txt".into());
        rig.guest.failing.insert("deck.txt".into());
        for _ in 0..8 {
            rig.run(1);
            if !rig.guest.gets.is_empty() { break; }
        }
        assert_eq!(rig.guest.gets, ["deck.txt"]);
        assert!(rig.host_names().is_empty());
        std::fs::write(rig.dir.join("deck.txt"), b"from mail").unwrap();
        // The app holds it through the first PUT, then closes it.
        rig.run(3);
        assert_eq!(rig.guest.puts, ["deck.txt"]);
        rig.guest.unreadable.clear();
        rig.guest.failing.clear();
        rig.run(24);
        for (name, bytes) in [("deck.txt", &b"from mail"[..]), ("deck (Windows copy).txt", b"only in Windows")] {
            assert_eq!(rig.guest.content(name), Some(bytes), "{name} in Windows, first_listing={first_listing}");
            assert_eq!(rig.host(name).as_deref(), Some(bytes), "{name} on the Mac, first_listing={first_listing}");
        }
        rig.assert_settled();
    }
}

#[test]
fn a_windows_file_over_the_size_cap_is_kept_beside_a_mac_file_at_its_name() {
    for first_listing in [true, false] {
        let mut rig = Rig::new(&format!("over-cap-{first_listing}"));
        let large = vec![b'w'; 600 * 1024];
        rig.guest.write("deck.txt", &large);
        while !rig.h.share.as_ref().unwrap().engine.applied_listing() {
            rig.run(1);
        }
        if !first_listing {
            rig.run(8);
        }
        assert!(rig.guest.gets.is_empty());
        std::fs::write(rig.dir.join("deck.txt"), b"from mail").unwrap();
        rig.run(12);
        assert_eq!(rig.guest.content("deck.txt"), Some(&b"from mail"[..]));
        assert!(rig.guest.content("deck (Windows copy).txt") == Some(&large[..]), "overwritten, first_listing={first_listing}");
        rig.assert_settled();
    }
}

#[test]
fn put_failing_after_truncating_the_guest_copy_never_overwrites_the_host() {
    // 100 B uses legacy PUT (ERR PUT); 30000 B uses PUTBEG..PUTEND (ERR PUTEND short).
    for (size, label) in [(100usize, "trunc-put"), (30_000, "trunc-putend")] {
        let mut rig = Rig::synced(label, "doc.bin", &vec![b'o'; size]);
        rig.guest.old_agent = true;
        let newer = vec![b'n'; size + 7];
        std::fs::write(rig.dir.join("doc.bin"), &newer).unwrap();
        rig.guest.failing.insert("doc.bin".into());
        rig.run(24);
        let partial = rig.guest.content("doc.bin").unwrap().to_vec();
        assert!(partial.len() < newer.len() && partial.iter().all(|b| *b == b'n'), "{label}");
        assert_eq!(rig.host("doc.bin"), Some(newer.clone()), "{label}");
        assert!(rig.guest.gets.is_empty(), "{label}: {:?}", rig.guest.gets);
        let puts = rig.guest.puts.len();
        assert!((3..=4).contains(&puts), "{label}: retried after its wait, not every tick: {puts}");
        rig.guest.write("other.txt", b"guest->host still flows");
        rig.run(12);
        assert!(rig.host("other.txt").is_some(), "{label}");
        // The next host change retries and repairs the guest copy.
        rig.guest.failing.clear();
        let repaired = vec![b'r'; size + 9];
        std::fs::write(rig.dir.join("doc.bin"), &repaired).unwrap();
        rig.run(24);
        assert_eq!(rig.guest.content("doc.bin"), Some(&repaired[..]), "{label}");
        assert_eq!(rig.host("doc.bin"), Some(repaired), "{label}");
        rig.assert_settled();
    }
}

#[test]
fn refused_put_for_a_recordless_name_stored_in_another_case_never_overwrites_the_host() {
    // After a restart no records exist; the guest keeps an older spelling.
    let mut rig = Rig::new("refused-case");
    std::fs::write(rig.dir.join("Report.txt"), b"HOST ORIGINAL").unwrap();
    rig.guest.write("report.txt", b"older guest copy");
    rig.guest.failing.insert("Report.txt".into());
    rig.run(24);
    assert_eq!(rig.host("Report.txt").as_deref(), Some(&b"HOST ORIGINAL"[..]));
    assert!(rig.guest.gets.is_empty(), "{:?}", rig.guest.gets);
    assert_eq!(rig.host_names(), ["Report.txt"]);
}

#[test]
fn vanished_share_root_never_deletes_guest_copies() {
    let mut rig = Rig::synced("root-gone", "a.txt", b"A");
    let moved = rig.dir.with_extension("moved");
    let _ = std::fs::remove_dir_all(&moved);
    std::fs::rename(&rig.dir, &moved).unwrap();
    rig.run(12);
    std::fs::rename(&moved, &rig.dir).unwrap();
    assert_eq!(rig.guest.content("a.txt"), Some(&b"A"[..]));
    rig.run(12);
    assert_eq!(rig.guest.content("a.txt"), Some(&b"A"[..]));
    assert_eq!(rig.host("a.txt").as_deref(), Some(&b"A"[..]));
}

#[test]
fn a_file_past_one_line_goes_in_mib_chunks() {
    let mut rig = Rig::new("putdata");
    rig.h.share = Some(ShareState::new(ShareSync::new(4096), rig.dir.clone(), ROOT.into(), Duration::from_millis(500)));
    let bytes: Vec<u8> = (0..2 * SHARE_PUT_DATA_CHUNK_BYTES + 7).map(|i| (i * 31 % 251) as u8).collect();
    std::fs::write(rig.dir.join("big.bin"), &bytes).unwrap();
    std::fs::write(rig.dir.join("small.txt"), b"one line").unwrap();
    rig.run(8);
    assert_eq!(rig.guest.content("big.bin"), Some(&bytes[..]));
    assert_eq!(rig.guest.content("small.txt"), Some(&b"one line"[..]));
    assert_eq!(rig.guest.data_chunks, 3);
}

#[test]
fn one_host_scan_serves_a_run_of_puts_and_a_mac_edit_still_lands() {
    let mut rig = Rig::new("scan-once");
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(30);
    for i in 0..60 {
        std::fs::write(rig.dir.join(format!("f{i:02}.txt")), format!("file {i}")).unwrap();
    }
    // The first scan waits for the first guest listing (share_adopt.rs); the next one, a poll
    // interval later, sends all 60.
    rig.run(100);
    for i in 0..60 {
        assert_eq!(rig.guest.content(&format!("f{i:02}.txt")), Some(format!("file {i}").as_bytes()));
    }
    let scans = rig.h.share.as_ref().unwrap().host_scans;
    // One scan per poll interval (30 ticks here), not one per PUT (62 before).
    assert!(scans <= 6, "{scans} host scans for 60 PUTs");
    // An edit made during a run waits at most one poll interval.
    std::fs::write(rig.dir.join("f00.txt"), b"edited").unwrap();
    rig.run(40);
    assert_eq!(rig.guest.content("f00.txt"), Some(&b"edited"[..]));
}

#[test]
fn a_mac_file_restored_during_a_run_of_deletes_keeps_its_guest_copy() {
    let mut rig = Rig::new("scan-once-restore");
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(30);
    for name in ["a.txt", "b.txt", "c.txt"] {
        std::fs::write(rig.dir.join(name), name).unwrap();
    }
    rig.run(70);
    assert_eq!(rig.guest.files.len(), 3);
    let aside = rig.dir.with_extension("aside");
    std::fs::create_dir_all(&aside).unwrap();
    for name in ["a.txt", "b.txt", "c.txt"] {
        std::fs::rename(rig.dir.join(name), aside.join(name)).unwrap();
    }
    // The next scan, a poll interval on, queues the three deletions; one goes out per step.
    for _ in 0..40 {
        rig.run(1);
        if rig.guest.files.len() < 3 {
            break;
        }
    }
    assert_eq!(rig.guest.files.len(), 2);
    // Undo for a file whose deletion has not gone out yet, which Windows edited meanwhile.
    let kept = rig.guest.files.last().unwrap().0.clone();
    rig.guest.write(&kept, b"windows edit");
    std::fs::rename(aside.join(&kept), rig.dir.join(&kept)).unwrap();
    rig.run(70);
    assert_eq!(rig.guest.content(&kept), Some(&b"windows edit"[..]), "the restored file's guest copy was deleted");
    assert_eq!(rig.host(&kept).as_deref(), Some(&b"windows edit"[..]));
    let _ = std::fs::remove_dir_all(&aside);
}

#[test]
fn a_windows_twin_made_during_a_run_holds_a_cached_put() {
    let mut rig = Rig::new("scan-once-twin");
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(30);
    let names: Vec<String> = (0..6).map(|i| format!("f{i}")).collect();
    for name in &names {
        std::fs::write(rig.dir.join(name), b"ORIGINAL").unwrap();
    }
    rig.run(100);
    assert_eq!(rig.guest.files.len(), 6);
    rig.run(40); // past a poll interval: the next scan plans the run below
    let puts = rig.guest.puts.len();
    for name in &names {
        std::fs::write(rig.dir.join(name), b"MAC EDIT").unwrap();
    }
    for _ in 0..40 {
        rig.run(1);
        if rig.guest.puts.len() > puts {
            break;
        }
    }
    // A name whose PUT is still waiting gets a twin that is the same Windows name: both are held.
    let waiting = names.iter().find(|n| !rig.guest.puts[puts..].contains(n)).unwrap().clone();
    std::fs::write(rig.dir.join(format!("{waiting}.")), b"TWIN").unwrap();
    rig.run(40);
    assert!(!rig.guest.puts[puts..].contains(&waiting), "{waiting}: {:?}", rig.guest.puts);
    assert_eq!(rig.guest.content(&waiting), Some(&b"ORIGINAL"[..]));
}

#[test]
fn a_mac_folder_restored_during_a_run_of_deletes_keeps_its_guest_copies() {
    let mut rig = Rig::new("scan-once-folder");
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(30);
    std::fs::create_dir_all(rig.dir.join("x")).unwrap();
    for name in ["a", "b", "c", "d"] {
        std::fs::write(rig.dir.join("x").join(name), name).unwrap();
    }
    rig.run(70);
    assert_eq!(rig.guest.files.len(), 4);
    let aside = rig.dir.with_extension("aside-folder");
    std::fs::rename(rig.dir.join("x"), &aside).unwrap();
    for _ in 0..40 {
        rig.run(1);
        if rig.guest.files.len() < 4 {
            break;
        }
    }
    assert_eq!(rig.guest.files.len(), 3);
    // Undo: the folder comes back, and Windows had edited a file still waiting for its deletion.
    let kept = rig.guest.files.last().unwrap().0.clone();
    rig.guest.write(&kept, b"windows edit");
    std::fs::rename(&aside, rig.dir.join("x")).unwrap();
    rig.run(70);
    assert_eq!(rig.guest.files.len(), 4, "{:?}", rig.guest.files.iter().map(|f| &f.0).collect::<Vec<_>>());
    assert_eq!(rig.guest.content(&kept), Some(&b"windows edit"[..]), "a restored file's guest copy was deleted");
}

#[test]
fn a_new_folder_beside_a_cached_puts_folder_replans_the_run() {
    let mut rig = Rig::new("scan-once-ancestor");
    rig.h.share.as_mut().unwrap().interval = Duration::from_secs(30);
    std::fs::create_dir_all(rig.dir.join("x")).unwrap();
    let names: Vec<String> = (0..6).map(|i| format!("x/f{i}")).collect();
    for name in &names {
        std::fs::write(rig.dir.join(name), b"ORIGINAL").unwrap();
    }
    rig.run(100);
    rig.run(40);
    let scans = rig.h.share.as_ref().unwrap().host_scans;
    for name in &names {
        std::fs::write(rig.dir.join(name), b"MAC EDIT").unwrap();
    }
    for _ in 0..40 {
        rig.run(1);
        if rig.h.share.as_ref().unwrap().host_scans > scans {
            break;
        }
    }
    rig.run(1);
    // A folder made at the root, a level above the cached PUTs' folder, also replans.
    let before = rig.h.share.as_ref().unwrap().host_scans;
    std::fs::create_dir_all(rig.dir.join("y")).unwrap();
    rig.run(1);
    assert_eq!(rig.h.share.as_ref().unwrap().host_scans, before + 1);
}

#[test]
fn a_folder_renamed_in_windows_leaves_no_empty_copy_on_the_mac() {
    let mut rig = Rig::new("empty-folders");
    rig.guest.write("old\\deep\\a.txt", b"a");
    rig.guest.write("old\\b.txt", b"b");
    rig.guest.write("keep\\c.txt", b"c");
    rig.run(24);
    assert_eq!(rig.host("old/deep/a.txt").as_deref(), Some(&b"a"[..]));
    // Finder's own file, never synced, in the folders the user opened on the Mac.
    std::fs::write(rig.dir.join("old/.DS_Store"), b"finder").unwrap();
    std::fs::write(rig.dir.join("keep/.DS_Store"), b"finder").unwrap();
    // In Windows, old is renamed to new and keep's only file is deleted.
    for file in &mut rig.guest.files {
        file.0 = file.0.replacen("old\\", "new\\", 1);
    }
    rig.guest.files.retain(|file| file.0 != "keep\\c.txt");
    rig.run(40);
    assert_eq!(rig.host("new/deep/a.txt").as_deref(), Some(&b"a"[..]));
    assert_eq!(rig.host_names(), ["new"], "the folders Windows emptied stayed behind on the Mac");
    rig.assert_settled();
}
